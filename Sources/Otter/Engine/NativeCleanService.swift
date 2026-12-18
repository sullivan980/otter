import Foundation

/// 清理服务错误。
enum CleanServiceError: LocalizedError {
    case busy
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .busy: return L("已有清理任务在运行，请等待完成或先取消", "A clean task is already running; wait or cancel it first")
        case .cancelled: return L("已取消清理", "Cleaning cancelled")
        case .failed(let message): return message
        }
    }
}

/// 原生清理服务（阶段 2）：只处理用户级安全目录，支持按勾选项执行。
/// 不调用 mole；系统级缓存暂不包含（后续阶段补 sudo helper）。
final class NativeCleanService: CleanServicing {
    var callbackQueue: DispatchQueue = .main

    /// 自测/验收用：把 home 指向 /tmp fixture，绝不扫描真实 ~/Library（与卸载分区同性质）。
    static var testHome: String?
    /// 自测/验收用：显式指定磁盘趋势文件；生产读 OTTER_TREND_PATH 或默认位置。
    static var testTrendFileURL: URL?
    private static let identityLock = NSLock()
    private static var identityCache: AppIdentities?
    private static var identityCachedAt: Date?
    private static let identityTTL: TimeInterval = 60
    /// 扫描耗时对比基准：关掉证据链采集（只保留「列表 + 大小」旧行为）。
    /// 生产默认开；OTTER_CLEAN_EVIDENCE=off 仅供同口径耗时对照。
    var evidenceEnabled = true

    init() {
        evidenceEnabled = testOption("OTTER_CLEAN_EVIDENCE") != "off"
    }

    private var homeDirectory: String { Self.testHome ?? NSHomeDirectory() }

    private let lock = NSLock()
    private var cancelled = false
    private var running = false
    private var aiFiles = AITemporaryFiles()

    private struct Spec {
        let id: String
        let title: String
        let roots: [URL]
        let children: Bool   // true: 清理 root 下每一项；false: 清理 root 本身
        var requiresRoot: Bool = false
        /// 条目名是否可能对应「已卸载应用的残留」（只对 ~/Library 约定目录判定孤儿）。
        var orphanEligible: Bool = false
    }

    private func specs() -> [Spec] {
        let home = homeDirectory
        func u(_ p: String) -> URL { URL(fileURLWithPath: p.replacingOccurrences(of: "~", with: home)) }
        var list: [Spec] = [
            Spec(id: "user_caches", title: L("用户缓存", "User Caches"), roots: [u("~/Library/Caches")],
                 children: true, orphanEligible: true),
            Spec(id: "user_logs", title: L("用户日志", "User Logs"), roots: [u("~/Library/Logs")],
                 children: true, orphanEligible: true),
            Spec(id: "trash", title: L("废纸篓", "Trash"), roots: [u("~/.Trash")], children: true),
            Spec(id: "xcode", title: L("Xcode 缓存", "Xcode Caches"), roots: [
                u("~/Library/Developer/Xcode/DerivedData"),
                u("~/Library/Developer/CoreSimulator/Caches"),
            ], children: false),
            Spec(id: "dev_caches", title: L("开发缓存", "Dev Caches"), roots: [
                u("~/.npm/_cacache"),
                u("~/.gradle/caches"),
            ], children: false),
        ]
        // fixture 模式不碰真实 /Library（系统缓存需要提权，自测也不该弹授权框）。
        if Self.testHome == nil {
            list.append(Spec(id: "system_caches", title: L("系统缓存（需授权）", "System Caches (Admin)"),
                             roots: [URL(fileURLWithPath: "/Library/Caches")], children: true,
                             requiresRoot: true))
        }
        return list
    }

    // MARK: - 预览

    func preview(onLine: @escaping (String) -> Void, completion: @escaping (Result<CleanPlan, Error>) -> Void) {
        guard begin() else { deliver { completion(.failure(CleanServiceError.busy)) }; return }
        cancelled = false
        let fm = FileManager.default
        let specs = self.specs()
        let evidenceEnabled = self.evidenceEnabled

        // 证据链的一次性准备（已装应用清单 + 趋势文件）与逐项体积扫描**并行**：
        // 两者都只做一次，且体积扫描通常更贵，重叠后总耗时增幅主要只剩内存里的判定成本。
        final class EvidencePrep {
            var identities: AppIdentities?
            var activity = CleanActivityIndex(snapshots: [], now: Date())
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let startedAt = Date()
            let now = Date()
            let prep = EvidencePrep()
            let prepGroup = DispatchGroup()
            if evidenceEnabled {
                prepGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    prep.identities = self.loadInstalledIdentities()
                    prep.activity = CleanActivityIndex.load(fileURL: self.trendFileURL, now: now)
                    prepGroup.leave()
                }
            }

            // 第一遍：只做体积 + prefetch 元数据（contentsOfDirectory 一次性取回 mtime/creationDate）。
            // 批量 prefetch 的意义就在这一遍：后面 evidence 只读缓存值，不再单独 stat。
            struct Pending {
                let url: URL
                let bytes: Int64
                let modified: Date?
                let created: Date?
            }
            struct Bucket {
                let spec: Spec
                var items: [Pending] = []
            }
            var buckets: [Bucket] = []
            let whitelist = WhitelistStore.shared
            let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey,
                                          .isDirectoryKey, .isRegularFileKey]
            for spec in specs {
                if self.isCancelled() { break }
                self.deliver { onLine(L("扫描 \(spec.title)…", "Scanning \(spec.title)…")) }
                var bucket = Bucket(spec: spec)
                for root in spec.roots {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { continue }
                    let targets: [URL]
                    if spec.children {
                        targets = ((try? fm.contentsOfDirectory(at: root,
                                                                 includingPropertiesForKeys: keys,
                                                                 options: [.skipsHiddenFiles])) ?? [])
                    } else {
                        targets = [root]
                    }
                    for url in targets.prefix(120) {
                        if self.isCancelled() { break }
                        if whitelist.contains(url.path) { continue }
                        let bytes = FileTrash.allocatedSize(of: url)
                        guard bytes > 0 else { continue }
                        let values = try? url.resourceValues(forKeys: Set(keys))
                        bucket.items.append(Pending(url: url, bytes: bytes,
                                                    modified: values?.contentModificationDate,
                                                    created: values?.creationDate))
                    }
                }
                buckets.append(bucket)
            }

            self.deliver { onLine(L("扫描 AI 临时文件…", "Scanning AI temporary files…")) }
            let aiCategory = self.aiFiles.scan(testHome: Self.testHome, now: now, cancelled: self.isCancelled)
            prepGroup.wait()

            // 第二遍：内存里算证据（每项 O(1) 字符串/指数运算），再按安全度排序。
            var categories: [CleanCategory] = []
            for bucket in buckets {
                var items: [CleanItem] = []
                for pending in bucket.items {
                    var item = CleanItem(id: pending.url.path,
                                         label: pending.url.lastPathComponent,
                                         bytes: pending.bytes)
                    if evidenceEnabled {
                        // 只读 contentModificationDate / creationDate；**不用 atime**（APFS 不可靠）。
                        let evidence = CleanEvidenceEngine.evaluate(CleanEvidenceEngine.Input(
                            categoryID: bucket.spec.id,
                            name: item.label,
                            path: pending.url.path,
                            bytes: pending.bytes,
                            contentModified: pending.modified,
                            created: pending.created,
                            now: now,
                            installed: bucket.spec.orphanEligible ? prep.identities : nil,
                            isActive: prep.activity.isGrowing(pending.url.path)))
                        item.confidence = evidence.confidence
                        item.score = evidence.score
                        item.coldBytes = evidence.coldBytes
                        item.ageDays = evidence.ageDays
                        item.isOrphan = evidence.isOrphan
                        item.isActive = evidence.isActive
                        item.evidence = evidence.text
                    }
                    items.append(item)
                }
                // 默认排序：安全度 × 可回收字节（纯体积排序由 UI 切换）。
                items = evidenceEnabled ? CleanEvidenceEngine.sortedBySafety(items)
                                        : CleanEvidenceEngine.sortedBySize(items)
                let total = items.reduce(Int64(0)) { $0 + $1.bytes }
                categories.append(CleanCategory(id: bucket.spec.id, title: bucket.spec.title,
                                                bytes: total, items: items))
            }
            categories.insert(aiCategory, at: 0)
            self.end()
            let raw = categories.map { "➤ \($0.title) \($0.bytes)" }.joined(separator: "\n")
            let plan = CleanPlan(categories: categories,
                                 potentialBytes: categories.reduce(0) { $0 + $1.bytes },
                                 summaryItems: categories.reduce(0) { $0 + $1.items.count },
                                 rawText: raw)
            OtterLog.shared.add("清理预览完成：\(plan.summaryItems ?? 0) 项，\(Int(Date().timeIntervalSince(startedAt) * 1000))ms")
            self.deliver { completion(.success(plan)) }
        }
    }

    /// 已装应用身份集合（复用卸载分区的枚举 + AppIdentities 匹配）。
    /// 用私有队列 + 信号量把异步枚举变成一次性同步等待；超时/失败返回 nil，
    /// 证据链降级为「不判孤儿」，绝不因为拿不到应用清单而误伤。
    private func loadInstalledIdentities() -> AppIdentities? {
        // 60s 缓存：连续「重新扫描」不重复枚举 /Applications。
        // 保守方向：应用在窗口内卸载时，残留会短暂按「已装」处理（少报孤儿，不会多删）。
        Self.identityLock.lock()
        if let cached = Self.identityCache, let at = Self.identityCachedAt,
           Date().timeIntervalSince(at) < Self.identityTTL {
            Self.identityLock.unlock()
            return cached
        }
        Self.identityLock.unlock()

        let service = UninstallService()
        service.callbackQueue = DispatchQueue(label: "com.ottermac.clean.identities", qos: .userInitiated)
        let semaphore = DispatchSemaphore(value: 0)
        var identities: AppIdentities?
        service.listApps { result in
            if case .success(let apps) = result {
                identities = AppIdentities(apps: apps)
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 8)
        if let identities = identities {
            Self.identityLock.lock()
            Self.identityCache = identities
            Self.identityCachedAt = Date()
            Self.identityLock.unlock()
        }
        return identities
    }

    /// 自测/验收用：清空已装应用缓存（fixture 切换 home 时避免串味）。
    static func resetIdentityCache() {
        identityLock.lock()
        identityCache = nil
        identityCachedAt = nil
        identityLock.unlock()
    }

    /// 磁盘趋势文件：fixture 显式注入 > 验收环境变量 > 默认位置。
    private var trendFileURL: URL? {
        if let url = Self.testTrendFileURL { return url }
        if let raw = testOption("OTTER_TREND_PATH"), !raw.isEmpty {
            return URL(fileURLWithPath: raw)
        }
        return DiskTrendStore.defaultFileURL()
    }

    // MARK: - 执行

    func run(onProgress: @escaping (CleanProgress) -> Void, completion: @escaping (Result<CleanResult, Error>) -> Void) {
        run(selected: [], onProgress: onProgress, completion: completion)
    }

    func run(selected: Set<String>, onProgress: @escaping (CleanProgress) -> Void, completion: @escaping (Result<CleanResult, Error>) -> Void) {
        guard begin() else { deliver { completion(.failure(CleanServiceError.busy)) }; return }
        cancelled = false
        let aiPrefix = AITemporaryFiles.id + "|"
        let paths = selected.compactMap { key -> String? in
            guard !key.hasPrefix(aiPrefix) else { return nil }
            guard let idx = key.firstIndex(of: "|") else { return nil }
            return String(key[key.index(after: idx)...])
        }
        let allowedRoots = specs().flatMap { $0.roots.map { $0.standardizedFileURL.path } }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var freed: Int64 = 0
            var removed = 0
            var errors: [String] = []
            var lines: [String] = []

            let targets = paths.filter { p in
                let std = URL(fileURLWithPath: p).standardizedFileURL.path
                let inRoot = allowedRoots.contains { std == $0 || std.hasPrefix($0 + "/") }
                return inRoot && !WhitelistStore.shared.contains(std)
            }
            let systemPrefix = "/Library/Caches"
            let systemPaths = targets.filter { $0 == systemPrefix || $0.hasPrefix(systemPrefix + "/") }
            let normalPaths = targets.filter { !systemPaths.contains($0) }

            var trashed: Int64 = 0
            for key in selected where key.hasPrefix(aiPrefix) {
                if self.isCancelled() { break }
                let path = String(key.dropFirst(aiPrefix.count))
                guard self.aiFiles.canTrash(path) else {
                    errors.append(L("文件已变化或受保护，已跳过 \(path)", "Changed or protected, skipped \(path)"))
                    continue
                }
                let move = FileTrash.moveToTrash([path])
                removed += move.moved
                trashed += move.bytes
                errors.append(contentsOf: move.errors)
            }
            if removed > 0 {
                lines.append(L("AI 临时文件已移入废纸篓 \(removed) 项", "Moved \(removed) AI temporary files to Trash"))
            }
            if !normalPaths.isEmpty && !self.isCancelled() {
                // 普通项移入系统废纸篓（Finder 可恢复）；系统缓存仍走提权直删（见下）。
                let move = FileTrash.moveToTrash(normalPaths)
                removed += move.moved
                trashed += move.bytes
                errors.append(contentsOf: move.errors)
                lines.append(L("移入系统废纸篓 \(move.moved) 项（\(Fmt.bytes(Double(move.bytes)))）",
                              "Moved \(move.moved) items to Trash (\(Fmt.bytes(Double(move.bytes))))"))
            }

            if !systemPaths.isEmpty && !self.isCancelled() {
                self.deliver { onProgress(CleanProgress(phase: L("请求管理员权限…", "Requesting admin rights…"), line: "")) }
                let privileged = PrivilegedCleaner.remove(paths: systemPaths)
                freed += privileged.bytes
                removed += privileged.removed
                errors.append(contentsOf: privileged.errors)
                lines.append(L("系统缓存：删除 \(privileged.removed) 项（\(Fmt.bytes(Double(privileged.bytes)))）",
                              "System caches: deleted \(privileged.removed) items (\(Fmt.bytes(Double(privileged.bytes))))"))
            }

            self.end()
            let success = errors.isEmpty
            let output = (lines + errors.map { L("失败：", "Failed: ") + $0 }).joined(separator: "\n")
            self.deliver {
                completion(.success(CleanResult(success: success, freedBytes: freed, output: output, trashedBytes: trashed)))
            }
            if !success {
                self.deliver { onProgress(CleanProgress(phase: L("完成（\(errors.count) 项失败）", "Finished (\(errors.count) failed)"), line: "")) }
            }
        }
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    // MARK: - 状态

    private func begin() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if running { return false }
        running = true
        return true
    }

    private func end() {
        lock.lock(); running = false; lock.unlock()
    }

    private func isCancelled() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    private func deliver(_ block: @escaping () -> Void) {
        callbackQueue.async(execute: block)
    }
}
