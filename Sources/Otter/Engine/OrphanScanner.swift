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
// - 只在用户显式点「扫描」时执行：无常驻 timer、无后台轮询；
// - 复用 UninstallService 的应用枚举与 allocatedSize（体积口径与卸载一致）；
// - 体积按条目递归统计，可取消；结果只读；
// - 删除复用 UninstallService.trashDetailed（FileManager.trashItem 系统废纸篓 +
//   isSafeTrashPath 护栏 + 逐项失败可见），不新增任何删除路径。

/// 疑似孤儿残留的置信度。
enum OrphanConfidence: String, Hashable {
    /// 名称/bundleId 明确匹配不到任何已装应用，且非系统前缀（默认勾选）。
    case high
    /// 疑似系统 / 守护进程留下的目录（单独分组 + 警示，默认不勾选）。
    case low
}

/// 一条疑似孤儿残留（只读扫描结果）。
struct OrphanItem: Identifiable, Hashable {
    let id: String
    let path: String
    /// cache / prefs / data / logs / state / agent（与卸载残留分类共用文案）
    let kind: String
    let bytes: Int64
    let confidence: OrphanConfidence
    /// 分级依据：给用户看「为什么判定为孤儿」，不做黑箱建议。
    let evidence: String
}

/// 一次反向扫描的完整结果。
struct OrphanScan {
    let items: [OrphanItem]
    let installedApps: Int
    let scannedDirs: Int
    let usedSystemPrefixRule: Bool

    var high: [OrphanItem] { items.filter { $0.confidence == .high } }
    var low: [OrphanItem] { items.filter { $0.confidence == .low } }
    var totalBytes: Int64 { items.reduce(Int64(0)) { $0 + $1.bytes } }
    var highBytes: Int64 { high.reduce(Int64(0)) { $0 + $1.bytes } }
    var lowBytes: Int64 { low.reduce(Int64(0)) { $0 + $1.bytes } }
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

    /// 显式触发一次反向扫描。`onProgress` 按「已处理条目数 + 当前条目名」回调（节流交给调用方）。
    func scan(onProgress: @escaping (Int, String) -> Void = { _, _ in },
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
                    let scan = self.build(apps: apps, generation: generation) { count, name in
                        self.deliver { onProgress(count, name) }
                    }
                    guard self.isCurrent(generation) else { return }
                    self.deliver { completion(.success(scan)) }
                }
            }
        }
    }

    /// 取消在途扫描：generation 失效后，后台条目循环在下个检查点退出且不投递结果。
    func cancel() {
        _ = nextGeneration()
    }

    // MARK: - 扫描实现（后台队列）

    private func build(apps: [AppItem],
                       generation: Int,
                       progress: (Int, String) -> Void) -> OrphanScan {
        let fm = FileManager.default
        let identities = AppIdentities(apps: apps)
        let library = homeDirectory + "/Library"
        var items: [OrphanItem] = []
        var scannedDirs = 0
        var processed = 0

        for target in Self.targets {
            if isCancelled(generation) { break }
            let dir = library + "/" + target.relative
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
            scannedDirs += 1
            guard let children = try? fm.contentsOfDirectory(atPath: dir) else { continue }

            for name in children.sorted() {
                if isCancelled(generation) { break }
                if name.hasPrefix(".") { continue }
                let path = dir + "/" + name
                // 符号链接不跟随：既避免重复统计，也避免把链接目标算成孤儿。
                if (try? fm.destinationOfSymbolicLink(atPath: path)) != nil { continue }

                let keys = Self.candidateKeys(name)
                if keys.contains(where: { identities.matches($0) }) { continue }

                let systemish = Self.isSystemish(name: name, keys: keys, kind: target.kind)
                let bytes = UninstallService.allocatedSize(at: path, isCancelled: { [weak self] in
                    self?.isCancelled(generation) != false
                })
                if isCancelled(generation) { break }

                processed += 1
                items.append(OrphanItem(
                    id: path,
                    path: path,
                    kind: target.kind,
                    bytes: bytes,
                    confidence: systemish ? .low : .high,
                    evidence: systemish
                        ? L("疑似系统或守护进程占用（系统前缀）", "Looks like a system or daemon folder (system prefix)")
                        : L("匹配不到任何已装应用", "No installed app matches this folder")
                ))
                progress(processed, name)
            }
        }

        items.sort { $0.bytes > $1.bytes }
        return OrphanScan(items: items,
                          installedApps: apps.count,
                          scannedDirs: scannedDirs,
                          usedSystemPrefixRule: true)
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

    // MARK: - 名称 / bundleId 匹配

    /// 从条目名推导可比较的键：去后缀、去 group. 前缀、去 TeamID 前缀。
    static func candidateKeys(_ rawName: String) -> [String] {
        var keys: [String] = []
        var bases = [rawName]
        for suffix in [".plist", ".savedState", ".binarycookies", ".lockfile"] where rawName.hasSuffix(suffix) {
            bases.append(String(rawName.dropLast(suffix.count)))
        }
        for base in bases {
            var variants = [base]
            if base.hasPrefix("group.") { variants.append(String(base.dropFirst("group.".count))) }
            for variant in variants {
                if let stripped = stripTeamPrefix(variant) { variants.append(stripped) }
            }
            for variant in variants where !variant.isEmpty {
                if !keys.contains(variant) { keys.append(variant) }
            }
        }
        return keys
    }

    /// Group Containers 常见 `TEAMID.group.<bundleId>` / `TEAMID.<bundleId>`：去掉 8–10 位全大写 TeamID 前缀。
    private static func stripTeamPrefix(_ value: String) -> String? {
        guard let dot = value.firstIndex(of: ".") else { return nil }
        let head = String(value[value.startIndex..<dot])
        guard (8...10).contains(head.count), head == head.uppercased() else { return nil }
        guard head.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789").union(.uppercaseLetters)) != nil else { return nil }
        guard head.rangeOfCharacter(from: CharacterSet.uppercaseLetters) != nil else { return nil }
        return String(value[value.index(after: dot)...])
    }

    /// 系统/守护进程特征：系统前缀、已知系统目录名、系统守护进程命名。
    static func isSystemish(name: String, keys: [String], kind: String) -> Bool {
        let lowered = keys.map { $0.lowercased() }
        for key in lowered {
            if key.hasPrefix("com.apple.") || key == "com.apple" { return true }
            if key.hasPrefix("group.com.apple.") { return true }
            if key.hasPrefix("system.") || key.hasPrefix("org.swift.") { return true }
            for prefix in systemDaemonPrefixes where key.hasPrefix(prefix) { return true }
        }
        let normalizedName = AppIdentities.normalize(name)
        if systemDirectoryNames.contains(normalizedName) { return true }
        // ByHost 这类带主机 UUID 的系统目录
        if normalizedName.hasPrefix("byhost") { return true }
        if kind == "agent", lowered.contains(where: { $0.hasPrefix("com.apple.") }) { return true }
        return false
    }

    private static let systemDaemonPrefixes = [
        "org.cups.", "com.openssh.", "com.vix.", "org.postfix.", "org.apache.",
        "com.apple.", "ws.agile.", "com.oracle.java", "org.pqrs.", "com.google.keystone.system",
    ]

    private static let systemDirectoryNames: Set<String> = [
        "apple", "cloudkit", "knowledged", "knowledge", "mobiledevice", "systempolicy",
        "caches", "diagnosticreports", "crashreporter", "comapple", "getkit",
        "livetext", "sirikit", "shortcuts", "trial", "rapportd",
    ]

    // MARK: - 投递

    private func deliver(_ block: @escaping () -> Void) {
        callbackQueue.async(execute: block)
    }
}

// MARK: - 已装应用身份集合

/// 已装应用的 bundleId / 名称索引（双向匹配：条目→应用、应用→条目）。
struct AppIdentities {
    private(set) var bundleIds: Set<String> = []
    private(set) var names: Set<String> = []

    init(apps: [AppItem]) {
        for app in apps {
            if let bundleId = app.bundleId, !bundleId.isEmpty {
                bundleIds.insert(bundleId.lowercased())
            }
            let normalized = Self.normalize(app.name)
            if normalized.count >= 3 { names.insert(normalized) }
        }
        // 自身永远算「已装」：避免把 Otter 自己的缓存/偏好列为孤儿残留。
        if let own = Bundle.main.bundleIdentifier, !own.isEmpty {
            bundleIds.insert(own.lowercased())
        }
        bundleIds.insert("com.ottermac.app")
        names.insert("otter")
    }

    /// 条目键是否映射到某个已装应用。
    func matches(_ rawKey: String) -> Bool {
        let key = rawKey.lowercased()
        guard !key.isEmpty else { return false }
        if bundleIds.contains(key) { return true }
        for bundleId in bundleIds where bundleId.count >= 4 {
            if key == bundleId { return true }
            if key.hasSuffix("." + bundleId) { return true }
            if key.contains("." + bundleId + ".") { return true }
        }
        let normalized = Self.normalize(key)
        guard normalized.count >= 3 else { return false }
        if names.contains(normalized) { return true }
        for name in names where name.count >= 4 {
            if normalized.hasSuffix(name) || normalized.hasPrefix(name) || normalized.contains(name) { return true }
        }
        return false
    }

    static func normalize(_ value: String) -> String {
        let dropped = value.lowercased().filter { $0.isLetter || $0.isNumber }
        return dropped
    }
}