import Foundation

// MARK: - 孤儿残留反向扫描
//
// 卸载分区只做「按应用找残留」；这里反过来：遍历 ~/Library 约定目录，找出
// **映射不到任何已装应用**的条目。系统级进程/守护进程也会留下目录，因此结果按
// 置信度分两档：
//   · 高（high）：名称与 bundleId 都匹配不到任何已装应用，且不是系统前缀 → 默认勾选；
//   · 低（low）：带 com.apple.* 等系统前缀 / 已知系统守护进程命名 → 单独分组 + 警示，默认不勾选。
//
// 轻量化与信任模型（与卸载分区一致）：
// - 只在用户显式点「扫描」或首次进入「疑似残留」子页时执行：无常驻 timer、无后台轮询；
// - 复用 UninstallService 的应用枚举与 allocatedSize（体积口径与卸载一致）；
// - 两段式扫描：先快速列出候选（不递归统计体积，列表尽快可见），再逐个补体积；
//   两段都可取消，已找到的候选会通过 onUpdate 保留在界面上；
// - 删除复用 UninstallService.trashDetailed（FileManager.trashItem 系统废纸篓 +
//   isSafeTrashPath 护栏 + 逐项失败可见），不新增任何删除路径。

/// 疑似孤儿残留的置信度。
enum OrphanConfidence: String, Hashable {
    /// 名称/bundleId 明确匹配不到任何已装应用，且非系统前缀（默认勾选）。
    case high
    /// 疑似系统 / 守护进程留下的目录（单独分组 + 警示，默认不勾选）。
    case low
}

/// 渐进扫描阶段：先找候选，再补体积，最后完成。
enum OrphanScanPhase: String {
    case finding
    case sizing
    case done
}

/// 一条疑似孤儿残留（只读扫描结果）。
struct OrphanItem: Identifiable, Hashable {
    let id: String
    let path: String
    /// cache / prefs / data / logs / state / agent（与卸载残留分类共用文案）
    let kind: String
    /// 体积；`sized == false` 时还在后台统计中（显示为 0，不代表空目录）。
    var bytes: Int64
    let confidence: OrphanConfidence
    /// 分级依据：给用户看「为什么判定为孤儿」，不做黑箱建议。
    let evidence: String
    /// 体积是否已统计完成。
    var sized: Bool = true
}

/// 一次反向扫描的完整结果。
struct OrphanScan {
    let items: [OrphanItem]
    let installedApps: Int
    let scannedDirs: Int
    let usedSystemPrefixRule: Bool
    /// 渐进扫描阶段：finding → sizing → done。
    var phase: OrphanScanPhase = .done

    var high: [OrphanItem] { items.filter { $0.confidence == .high } }
    var low: [OrphanItem] { items.filter { $0.confidence == .low } }
    var totalBytes: Int64 { items.reduce(Int64(0)) { $0 + $1.bytes } }
    var highBytes: Int64 { high.reduce(Int64(0)) { $0 + $1.bytes } }
    var lowBytes: Int64 { low.reduce(Int64(0)) { $0 + $1.bytes } }

    /// 已统计体积的条目数（扫描中用于展示进度）。
    var sizedCount: Int { items.reduce(0) { $0 + ($1.sized ? 1 : 0) } }
    var unsizedCount: Int { items.count - sizedCount }
    var isFullySized: Bool { phase == .done || unsizedCount == 0 }
}

final class OrphanScanner {
    /// 回调投递队列（UI 场景保持主队列）。
    var callbackQueue: DispatchQueue = .main

    private let uninstall = UninstallService()
    private let ioQueue = DispatchQueue(label: "com.ottermac.orphans.io", qos: .userInitiated)
    private let lock = NSLock()
    private var generationValue = 0

    /// 自测/验收用：fixture home（与卸载分区共用同一组静态注入点）。
    private var homeDirectory: String { UninstallService.testHome ?? NSHomeDirectory() }

    /// 约定扫描的 ~/Library 子目录（只枚举顶层，不递归整个 Library）。
    private struct Target {
        let relative: String
        let kind: String
    }

    private static let targets: [Target] = [
        Target(relative: "Caches", kind: "cache"),
        Target(relative: "Preferences", kind: "prefs"),
        Target(relative: "Application Support", kind: "data"),
        Target(relative: "Logs", kind: "logs"),
        Target(relative: "Saved Application State", kind: "state"),
        Target(relative: "WebKit", kind: "data"),
        Target(relative: "HTTPStorages", kind: "data"),
        Target(relative: "Containers", kind: "data"),
        Target(relative: "Group Containers", kind: "data"),
        Target(relative: "LaunchAgents", kind: "agent"),
    ]

    // MARK: - 扫描

    /// 显式触发一次反向扫描。
    /// - `onProgress`：按「已处理条目数 + 当前条目名」回调（节流交给调用方）。
    /// - `onUpdate`：渐进结果快照（约 120ms 一次），用于先出列表、再逐行补体积。
    /// - `completion`：全部完成后投递最终结果（已按体积降序排序）。
    func scan(onProgress: @escaping (Int, String) -> Void = { _, _ in },
              onUpdate: ((OrphanScan) -> Void)? = nil,
              completion: @escaping (Result<OrphanScan, Error>) -> Void) {
        let generation = nextGeneration()
        // 应用枚举的回调也走本服务的投递队列：自测里用私有队列等待时不会卡住主线程。
        uninstall.callbackQueue = callbackQueue
        uninstall.listApps { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                self.deliver { completion(.failure(error)) }
            case .success(let apps):
                self.ioQueue.async { [weak self] in
                    guard let self = self else { return }
                    guard let scan = self.build(apps: apps, generation: generation,
                                                progress: { count, name in
                                                    self.deliver { onProgress(count, name) }
                                                },
                                                update: onUpdate.map { callback in
                                                    { partial in self.deliver { callback(partial) } }
                                                }) else { return }
                    guard self.isCurrent(generation) else { return }
                    self.deliver { completion(.success(scan)) }
                }
            }
        }
    }

    /// 取消在途扫描：generation 失效后，后台条目循环在下个检查点退出且不投递结果。
    /// 已经通过 `onUpdate` 投递出去的候选仍保留在界面上（调用方自行决定是否展示）。
    func cancel() {
        _ = nextGeneration()
    }

    // MARK: - 扫描实现（后台队列）

    private func build(apps: [AppItem],
                       generation: Int,
                       progress: (Int, String) -> Void,
                       update: ((OrphanScan) -> Void)?) -> OrphanScan? {
        let fm = FileManager.default
        let identities = AppIdentities(apps: apps)
        let library = homeDirectory + "/Library"
        var items: [OrphanItem] = []
        var scannedDirs = 0
        var phase: OrphanScanPhase = .finding
        var lastEmit = Date.distantPast

        func emit(force: Bool = false) {
            guard let update = update else { return }
            let now = Date()
            if !force, now.timeIntervalSince(lastEmit) < 0.12 { return }
            lastEmit = now
            update(OrphanScan(items: items,
                              installedApps: apps.count,
                              scannedDirs: scannedDirs,
                              usedSystemPrefixRule: true,
                              phase: phase))
        }

        // 第一段：只枚举候选，不递归统计体积（列表尽快可见）。
        for target in Self.targets {
            if isCancelled(generation) { return nil }
            let dir = library + "/" + target.relative
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
            scannedDirs += 1
            guard let children = try? fm.contentsOfDirectory(atPath: dir) else { continue }

            for name in children.sorted() {
                if isCancelled(generation) { return nil }
                if name.hasPrefix(".") { continue }
                let path = dir + "/" + name
                // 符号链接不跟随：既避免重复统计，也避免把链接目标算成孤儿。
                if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil { continue }

                let keys = ResidueMatching.candidateKeys(name)
                if keys.contains(where: { identities.matches($0) }) { continue }

                let systemish = ResidueMatching.isSystemish(name: name, keys: keys, kind: target.kind)
                items.append(OrphanItem(
                    id: path,
                    path: path,
                    kind: target.kind,
                    bytes: 0,
                    confidence: systemish ? .low : .high,
                    evidence: systemish
                        ? L("疑似系统或守护进程占用（系统前缀）", "Looks like a system or daemon folder (system prefix)")
                        : L("匹配不到任何已装应用", "No installed app matches this folder"),
                    sized: false
                ))
                progress(items.count, name)
                emit()
            }
        }

        // 第二段：逐个补体积；列表已在界面上，体积随计算逐行填上。
        phase = .sizing
        emit(force: true)

        var sized = 0
        for index in items.indices {
            if isCancelled(generation) { return nil }
            let item = items[index]
            let bytes = UninstallService.allocatedSize(at: item.path, isCancelled: { [weak self] in
                self?.isCancelled(generation) != false
            })
            if isCancelled(generation) { return nil }
            items[index].bytes = bytes
            items[index].sized = true
            sized += 1
            progress(sized, (item.path as NSString).lastPathComponent)
            emit(force: sized == items.count)
        }

        // 体积回填后不重排：行不能围着用户跳；按体积排序只能是界面的显式切换。
        phase = .done
        emit(force: true)
        return OrphanScan(items: items,
                          installedApps: apps.count,
                          scannedDirs: scannedDirs,
                          usedSystemPrefixRule: true,
                          phase: .done)
    }

    private func nextGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generationValue += 1
        return generationValue
    }

    private func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generationValue == generation
    }

    private func isCancelled(_ generation: Int) -> Bool { !isCurrent(generation) }

    // MARK: - 移入废纸篓（复用卸载分区同一套护栏）

    /// 任何一项都走 UninstallService.trashDetailed：isSafeTrashPath 校验 → trashItem →
    /// 逐项失败原因带回（≥1 项成功即 success，UI 展示部分失败）。
    func trashDetailed(_ items: [OrphanItem],
                       completion: @escaping (Result<TrashReport, Error>) -> Void) {
        let leftovers = items.map { item in
            LeftoverItem(id: item.id, path: item.path, kind: item.kind, bytes: item.bytes)
        }
        uninstall.trashDetailed(leftovers, completion: completion)
    }

    // MARK: - 投递

    private func deliver(_ block: @escaping () -> Void) {
        callbackQueue.async(execute: block)
    }
}
