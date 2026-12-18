import SwiftUI
import AppKit
import Foundation

// MARK: - 磁盘分区（只读扫描）
//
// 选择目录 → 后台只读遍历 → 按大小列出大目录/大文件 → 面包屑下钻/返回。
// 严格只读：不提供任何删除/移动入口，避免误操作。
struct DiskEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let path: String
    let isDir: Bool
    let bytes: Int64
}

final class DiskViewModel: ObservableObject {
    enum ViewMode: String, CaseIterable, Identifiable {
        case items
        case largeFiles
        case duplicates
        var id: String { rawValue }
        var title: String {
            switch self {
            case .items: return L("项目", "Items")
            case .largeFiles: return L("大文件", "Large Files")
            case .duplicates: return L("重复大文件", "Duplicates")
            }
        }
    }

    @Published private(set) var scannedPath: String = ""
    @Published private(set) var breadcrumb: [String] = []
    @Published private(set) var isScanning = false
    /// 是否至少完成过一次扫描：用于区分「未扫描」与「扫描后为空」的首屏文案。
    @Published private(set) var hasScanned = false
    @Published private(set) var progressText = ""
    @Published private(set) var entries: [DiskEntry] = []
    @Published private(set) var largeFiles: [DiskEntry] = []
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var totalFiles = 0
    @Published private(set) var truncated = false
    @Published private(set) var errorText: String?
    /// 用户点了「停止」：与「扫描后为空」区分开，给一次性停止态提示。
    @Published private(set) var stopped = false
    /// 当前结果是命中的下钻缓存（未重新扫描）：UI 用一个小标签明示。
    @Published private(set) var servedFromCache = false
    @Published var viewMode: ViewMode = .items
    @Published var largeFileThreshold: Int64 = 20 * 1024 * 1024

    /// 上限：避免扫全盘时无限跑（按“文件数”截断，并显式提示结果不完整）。
    let maxFiles = 400_000
    private let lock = NSLock()
    private var generationValue = 0
    private var didAutoStart = false
    /// D5：按目录路径缓存 walk 聚合结果（子树聚合值），下钻/返回/面包屑跳转命中即秒开。
    /// 只在主线程读写；离开分区（leaveSection）整体释放。
    let cache = DiskCache()
    /// P6：重复大文件（纯按需；只有进入「重复大文件」并点开始才会读文件内容）。
    let dedup = DedupViewModel()

    // MARK: P1/P3：目录索引 + 空间编年史
    let index: DiskIndex
    let trendStore: DiskTrendStore
    private let indexDisabled: Bool
    private let trendReadOnly: Bool
    @Published private(set) var indexBuilding = false
    @Published private(set) var indexReady = false
    @Published private(set) var indexScanned = 0
    @Published private(set) var indexBuiltAt: Date?
    @Published private(set) var indexVerifiedAt: Date?
    @Published private(set) var indexRecordCount = 0
    @Published private(set) var indexFileBytes = 0
    @Published private(set) var indexTruncated = false
    @Published private(set) var indexRepairs = 0
    /// 本次结果是索引命中（区别于 D5 会话缓存）。
    @Published private(set) var servedFromIndex = false
    @Published private(set) var trend: DiskTrendAnalysis?
    @Published private(set) var trendSnapshotCount = 0
    @Published private(set) var trendLoaded = false
    private var indexAutoStarted = false
    private var trendAutoLoaded = false
    private var didAutoDrill = false

    init() {
        let env = ProcessInfo.processInfo.environment
        let start = env["OTTER_DISK_PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        scannedPath = start
        breadcrumb = [start]
        indexDisabled = env["OTTER_DISK_INDEX"]?.lowercased() == "off"
        let indexURL = env["OTTER_DISK_INDEX_PATH"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        index = DiskIndex(fileURL: indexURL, rootPath: start)
        let trendURL = env["OTTER_TREND_PATH"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        trendStore = DiskTrendStore(fileURL: trendURL)
        // 截图/验收用的 fixture 趋势文件只读，避免把真实快照写进证据目录。
        trendReadOnly = trendURL != nil
    }

    // MARK: 控件动作

    func autoStartIfNeeded() {
        guard !didAutoStart else { return }
        didAutoStart = true
        loadTrendIfNeeded()
        prepareIndexIfNeeded()
        let env = ProcessInfo.processInfo.environment["OTTER_DISK_PATH"]
        if let path = env, !path.isEmpty {
            scan(path)
        }
    }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = L("扫描", "Scan")
        panel.message = L("选择要分析的目录（只读扫描，不会修改任何文件）",
                           "Choose a folder to analyze (read-only; nothing is modified)")
        if !scannedPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (scannedPath as NSString).expandingTildeInPath)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        breadcrumb = [url.standardizedFileURL.path]
        scan(url.path)
    }

    func setQuick(_ path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        breadcrumb = [expanded]
        scan(expanded)
    }

    /// 显式「重新扫描」：失效当前子树的缓存后重扫（避免一直吃旧结果）。
    func rescan() {
        guard !scannedPath.isEmpty else { return }
        cache.invalidate(subtree: scannedPath)
        scan(scannedPath, useCache: false)
    }

    /// 离开分区 / 关窗：作废在途扫描并释放整棵缓存（不留常驻内存）。
    func leaveSection() {
        _ = nextGeneration()
        isScanning = false
        cache.removeAll()
        // P6：离开分区释放去重结果与在途扫描，不留后台任务。
        dedup.leaveSection()
    }

    func drill(_ entry: DiskEntry) {
        guard entry.isDir else { return }
        breadcrumb.append(entry.path)
        scan(entry.path)
    }

    func goUp() {
        if breadcrumb.count > 1 {
            breadcrumb.removeLast()
            scan(breadcrumb[breadcrumb.count - 1])
        } else {
            let parent = (scannedPath as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != scannedPath else { return }
            breadcrumb = [parent]
            scan(parent)
        }
    }

    func jump(to index: Int) {
        guard index >= 0 && index < breadcrumb.count else { return }
        breadcrumb = Array(breadcrumb.prefix(index + 1))
        scan(breadcrumb[index])
    }

    /// 当前目录的父级路径（仅用于展示）。
    var parentPath: String {
        scannedPath.isEmpty ? "" : (scannedPath as NSString).deletingLastPathComponent
    }

    // MARK: 扫描

    func scan(_ path: String) {
        scan(path, useCache: true)
    }

    /// `useCache=false` 只用于显式重扫（rescan 已先失效子树缓存）。
    func scan(_ path: String, useCache: Bool) {
        let expanded = (path as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            errorText = L("目录不存在或不可读取：\(expanded)", "Folder missing or unreadable: \(expanded)")
            return
        }
        // /tmp 等符号链接根：先解析成真实路径，否则 FileManager.enumerator 返回 /private/... 路径，
        // 与传入前缀错位，相对路径会算出伪条目（批 2 只在自测侧绕过，这里修生产路径）。
        let url = URL(fileURLWithPath: Self.canonicalPath(expanded))
        if useCache, let node = cache.node(for: url.path) {
            applyCached(node, path: url.path)
            return
        }
        // P1：索引已就绪且覆盖此路径 → 下钻读索引（只 stat 当前层），不重扫整棵子树。
        if useCache, indexReady, index.covers(url.path) {
            startIndexedScan(url: url)
            return
        }
        startFullScan(url: url)
    }

    /// 现有全量扫描路径（构建完成前/索引不可用时无缝降级）。
    private func startFullScan(url: URL) {
        let generation = nextGeneration()
        scannedPath = url.path
        dedup.resetIfRootChanged(url.path)
        if !breadcrumb.isEmpty { breadcrumb[breadcrumb.count - 1] = url.path }
        isScanning = true
        stopped = false
        servedFromCache = false
        servedFromIndex = false
        errorText = nil
        entries = []
        largeFiles = []
        totalBytes = 0
        totalFiles = 0
        truncated = false
        progressText = L("准备扫描…", "Preparing…")
        if viewMode != .duplicates { viewMode = .items }
        let threshold = largeFileThreshold

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let result = Self.walk(url: url, limit: self.maxFiles, threshold: threshold,
                                   collectListings: true,
                                   isCancelled: { !self.isCurrent(generation) }) { files, bytes in
                DispatchQueue.main.async {
                    guard self.isCurrent(generation), self.isScanning else { return }
                    self.totalFiles = files
                    self.totalBytes = bytes
                    self.progressText = L("已扫描 \(files) 个文件 · \(Fmt.bytes(Double(bytes)))",
                                          "Scanned \(files) files · \(Fmt.bytes(Double(bytes)))")
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isCurrent(generation) else { return }
                self.isScanning = false
                self.hasScanned = true
                self.entries = result.entries
                self.largeFiles = result.largeFiles
                self.totalBytes = result.totalBytes
                self.totalFiles = result.totalFiles
                self.truncated = result.truncated
                self.errorText = result.error
                self.progressText = result.entries.isEmpty ? L("该目录为空", "Folder is empty") : L("扫描完成", "Scan complete")
                self.storeCache(result, rootPath: url.path)
                self.maybeAutoDrill()
            }
        }
    }

    /// 索引命中路径：后台校验当前层 mtime，必要时只重算 dirty 子树。
    private func startIndexedScan(url: URL) {
        let generation = nextGeneration()
        scannedPath = url.path
        dedup.resetIfRootChanged(url.path)
        if !breadcrumb.isEmpty { breadcrumb[breadcrumb.count - 1] = url.path }
        isScanning = true
        stopped = false
        servedFromCache = false
        servedFromIndex = false
        errorText = nil
        entries = []
        largeFiles = []
        totalBytes = 0
        totalFiles = 0
        truncated = false
        progressText = L("校验目录索引…", "Verifying directory index…")
        if viewMode != .duplicates { viewMode = .items }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let listing = self.index.listing(for: url.path, limit: self.maxFiles,
                                             isCancelled: { !self.isCurrent(generation) },
                                             onRepair: { name in
                DispatchQueue.main.async {
                    guard self.isCurrent(generation), self.isScanning else { return }
                    self.progressText = L("重建索引 · \(name)", "Rebuilding index · \(name)")
                }
            })
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isCurrent(generation) else { return }
                guard let listing = listing else {
                    // 索引读失败（损坏/换卷/IO）：静默退回现有扫描路径。
                    self.startFullScan(url: url)
                    return
                }
                self.isScanning = false
                self.hasScanned = true
                self.entries = listing.entries
                self.largeFiles = Self.largeFiles(in: listing.entries, threshold: self.largeFileThreshold)
                self.totalBytes = listing.totalBytes
                self.totalFiles = listing.totalFiles
                self.truncated = false
                self.servedFromIndex = true
                self.servedFromCache = false
                self.indexVerifiedAt = listing.verifiedAt
                self.indexRepairs += listing.repaired
                self.progressText = listing.repaired > 0
                    ? L("索引已更新（重算 \(listing.repaired) 个子树）", "Index updated (\(listing.repaired) subtrees)")
                    : L("索引命中（未重扫）", "Index hit (not rescanned)")
                var walk = Self.WalkResult()
                walk.entries = listing.entries
                walk.totalBytes = listing.totalBytes
                walk.totalFiles = listing.totalFiles
                self.storeCache(walk, rootPath: url.path)
                self.maybeAutoDrill()
            }
        }
    }

    // MARK: 索引编排（P1）

    /// 首次进入磁盘分区：加载索引；缺失/损坏/换卷则后台全量构建。
    func prepareIndexIfNeeded() {
        guard !indexAutoStarted else { return }
        indexAutoStarted = true
        guard !indexDisabled else { return }
        if index.load() {
            syncIndexMeta()
            indexReady = true
            indexVerifiedAt = Date()
            if index.needsRevalidate() { startIndexRevalidate() }
            refreshTrend(recordIfNeeded: !trendReadOnly)
            return
        }
        startIndexBuild()
    }

    private func startIndexBuild() {
        guard !indexDisabled else { return }
        indexBuilding = true
        indexScanned = 0
        index.startBuildIfNeeded(onProgress: { [weak self] scanned, _ in
            DispatchQueue.main.async {
                guard let self = self, self.indexBuilding else { return }
                self.indexScanned = scanned
            }
        }, onDone: { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.indexBuilding = false
                guard ok else { return }
                self.syncIndexMeta()
                self.indexReady = true
                self.indexVerifiedAt = Date()
                self.refreshTrend(recordIfNeeded: !self.trendReadOnly)
            }
        })
    }

    private func startIndexRevalidate() {
        indexBuilding = true
        indexScanned = 0
        index.startRevalidate(onProgress: { [weak self] scanned, _ in
            DispatchQueue.main.async {
                guard let self = self, self.indexBuilding else { return }
                self.indexScanned = scanned
            }
        }, onDone: { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.indexBuilding = false
                guard ok else { return }
                self.syncIndexMeta()
                self.indexReady = true
                self.indexVerifiedAt = Date()
                self.refreshTrend(recordIfNeeded: !self.trendReadOnly)
            }
        })
    }

    func cancelIndexBuild() {
        index.cancelBuild()
        indexBuilding = false
    }

    private func syncIndexMeta() {
        indexRecordCount = index.recordCount
        indexFileBytes = index.fileSizeBytes
        indexBuiltAt = index.builtAt
        indexTruncated = index.truncated
    }

    // MARK: 空间编年史（P3）

    func loadTrendIfNeeded() {
        guard !trendAutoLoaded else { return }
        trendAutoLoaded = true
        refreshTrend(recordIfNeeded: false)
    }

    /// 读趋势文件（75KB 级，按需读）；recordIfNeeded=true 时顺带补记当天快照。
    func refreshTrend(recordIfNeeded: Bool) {
        let provider: () -> [(path: String, bytes: Int64)] = { [weak self] in
            guard let self = self, self.indexReady else { return [] }
            return self.index.topDirectories(limit: DiskTrendStore.topDirectoryCount)
        }
        let store = trendStore
        DispatchQueue.global(qos: .utility).async { [weak self] in
            if recordIfNeeded {
                _ = store.recordIfNeeded(dirProvider: provider)
            }
            let snapshots = store.load()
            let analysis = DiskTrendStore.analyze(snapshots)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.trend = analysis
                self.trendSnapshotCount = snapshots.count
                self.trendLoaded = true
            }
        }
    }

    /// 显式记录一条当天快照（截图/自测钩子也走这里）。
    func recordTrendSnapshotNow() {
        refreshTrend(recordIfNeeded: true)
    }

    private func maybeAutoDrill() {
        guard !didAutoDrill,
              let target = ProcessInfo.processInfo.environment["OTTER_DISK_AUTO_DRILL"],
              !target.isEmpty,
              breadcrumb.count == 1,
              let entry = entries.first(where: { $0.isDir && $0.name == target }) else { return }
        didAutoDrill = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.drill(entry)
        }
    }

    // MARK: 缓存

    /// 命中缓存：直接套用聚合结果（不重扫、不启动后台任务）。
    private func applyCached(_ node: DiskCache.Node, path: String) {
        _ = nextGeneration()   // 作废任何在途扫描
        scannedPath = path
        dedup.resetIfRootChanged(path)
        if !breadcrumb.isEmpty { breadcrumb[breadcrumb.count - 1] = path }
        isScanning = false
        stopped = false
        servedFromCache = true
        servedFromIndex = false
        errorText = nil
        hasScanned = true
        entries = node.entries
        // 缓存节点只记录「该目录的直接子项」，大文件视图据此现算（与重扫该目录口径一致）。
        largeFiles = Self.largeFiles(in: node.entries, threshold: largeFileThreshold)
        totalBytes = node.totalBytes
        totalFiles = node.totalFiles
        truncated = node.truncated
        progressText = L("来自缓存（未重新扫描）", "From cache (not rescanned)")
    }

    /// 把本次 walk 收集到的「每个目录的直接子项」写入缓存：子目录先写、根目录最后写，
    /// 超预算时先淘汰更深/更早的节点。上限由 DiskCache 自己守（条目数 + 估算内存）。
    private func storeCache(_ result: WalkResult, rootPath: String) {
        let paths = result.listings.keys
            .filter { $0 != rootPath }
            .sorted { Self.depth($0) > Self.depth($1) }
        for path in paths {
            guard let listing = result.listings[path] else { continue }
            cache.store(DiskCache.Node(entries: listing.entries,
                                       totalBytes: listing.totalBytes,
                                       totalFiles: listing.totalFiles,
                                       truncated: result.truncated),
                        for: path)
        }
        cache.store(DiskCache.Node(entries: result.entries,
                                   totalBytes: result.totalBytes,
                                   totalFiles: result.totalFiles,
                                   truncated: result.truncated),
                    for: rootPath)
    }

    private static func depth(_ path: String) -> Int {
        path.filter { $0 == "/" }.count
    }

    private static func largeFiles(in entries: [DiskEntry], threshold: Int64) -> [DiskEntry] {
        entries.filter { !$0.isDir && $0.bytes >= threshold }
            .sorted { $0.bytes > $1.bytes }
            .prefix(200)
            .map { $0 }
    }

    /// 停止当前扫描：让 generation 失效（后台枚举在下个检查点退出），保留已统计的部分进度展示。
    func stop() {
        _ = nextGeneration()
        guard isScanning else { return }
        isScanning = false
        stopped = true
        progressText = L("已停止扫描", "Scan stopped")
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

    // MARK: 遍历（后台线程；只读）

    private struct Agg {
        var isDir: Bool = false
        var bytes: Int64 = 0
    }

    /// 单个目录的缓存节点数据（直接子项 + 子树聚合）。
    struct Listing {
        var entries: [DiskEntry] = []
        var totalBytes: Int64 = 0
        var totalFiles: Int = 0
    }

    struct WalkResult {
        var entries: [DiskEntry] = []
        var largeFiles: [DiskEntry] = []
        var totalBytes: Int64 = 0
        var totalFiles: Int = 0
        var truncated = false
        var error: String?
        /// 目录路径 → 该目录的直接子项与子树聚合；仅 collectListings=true 时按预算填充。
        var listings: [String: Listing] = [:]
    }

    static func walk(url: URL,
                             limit: Int,
                             threshold: Int64 = 20 * 1024 * 1024,
                             collectListings: Bool = false,
                             isCancelled: () -> Bool,
                             onProgress: @escaping (Int, Int64) -> Void) -> WalkResult {
        var result = WalkResult()
        // 防御：无论调用方传的是原始路径还是链接路径，都以 realpath 作为前缀基准。
        let url = URL(fileURLWithPath: canonicalPath(url.path))
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey,
                                      .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
                                      .fileResourceIdentifierKey, .linkCountKey]
        var firstError: String?

        guard let enumerator = fm.enumerator(at: url,
                                             includingPropertiesForKeys: keys,
                                             options: [],
                                             errorHandler: { url, error in
                                                 if firstError == nil {
                                                     firstError = L("部分目录不可读：\(url.lastPathComponent)（\(error.localizedDescription)）",
                                                                    "Some folders are unreadable: \(url.lastPathComponent) (\(error.localizedDescription))")
                                                 }
                                                 return true
                                             }) else {
            result.error = L("无法读取目录：\(url.path)", "Cannot read folder: \(url.path)")
            return result
        }

        var aggregates: [String: Agg] = [:]
        var large: [DiskEntry] = []
        var seenInodes = Set<String>()
        let rootPath = url.path
        let prefixCount = rootPath.hasSuffix("/") ? rootPath.count : rootPath.count + 1
        var totalBytes: Int64 = 0
        var fileCount = 0
        var scannedCount = 0
        var truncated = false

        // D5：为下钻缓存收集「每个目录的直接子项」。条目数/目录数都有硬上限，
        // 超限就停止收集（只影响缓存命中率，不影响本次扫描结果）。
        let childPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let listingBudget = 12_000
        let dirBudget = 40_000
        var children: [String: [String: Agg]] = [:]
        var listingCount = 0
        var listingOpen = collectListings
        var partialParent: String?
        var dirFiles: [String: Int64] = [:]
        var dirFileCounts: [String: Int] = [:]
        var dirOpen = collectListings

        while let item = enumerator.nextObject() as? URL {
            scannedCount += 1
            if scannedCount % 512 == 0 {
                if isCancelled() { return result }
                onProgress(fileCount, totalBytes)
            }
            if fileCount >= limit {
                truncated = true
                break
            }
            guard item.path.count > prefixCount else { continue }
            let relative = String(item.path.dropFirst(prefixCount))
            guard let firstComponent = relative.split(separator: "/").first.map(String.init),
                  !firstComponent.isEmpty else { continue }

            let values = try? item.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true {
                // enumerator 默认不跟随符号链接；这里只跳过条目本身。
                // 注意不要调用 skipDescendants：macOS 27 上对 symlink 调用会把同级
                // 其余条目一起吞掉（实测导致整棵子树漏计）。
                continue
            }
            let isDir = values?.isDirectory ?? false
            var size: Int64 = 0
            if !isDir {
                // 只统计实际占用：iCloud 未下载/稀疏文件逻辑大小可能远超磁盘，
                // 用 allocated size 才能和「磁盘已用」对得上。
                size = Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)

                // 硬链接只算一次（同一个 inode 可能出现在多个路径）。
                if let linkCount = values?.linkCount, linkCount > 1,
                   let inode = values?.fileResourceIdentifier {
                    let key = String(describing: inode)
                    if seenInodes.contains(key) { continue }
                    seenInodes.insert(key)
                }
                totalBytes += size
                fileCount += 1
            }

            if collectListings {
                let parent = (item.path as NSString).deletingLastPathComponent
                if parent == rootPath || parent.hasPrefix(childPrefix) {
                    if listingOpen {
                        var bucket = children[parent] ?? [:]
                        bucket[item.lastPathComponent] = Agg(isDir: isDir, bytes: isDir ? 0 : size)
                        children[parent] = bucket
                        listingCount += 1
                        if listingCount >= listingBudget {
                            listingOpen = false
                            partialParent = parent
                        }
                    }
                    if dirOpen, !isDir {
                        dirFiles[parent, default: 0] += size
                        dirFileCounts[parent, default: 0] += 1
                        if dirFiles.count >= dirBudget {
                            dirOpen = false
                            listingOpen = false
                            partialParent = parent
                        }
                    }
                }
            }

            var agg = aggregates[firstComponent] ?? Agg(isDir: isDir, bytes: 0)
            if isDir { agg.isDir = true }
            agg.bytes += size
            aggregates[firstComponent] = agg

            if !isDir, size >= threshold, large.count < 4000 {
                large.append(DiskEntry(id: item.path, name: item.lastPathComponent,
                                       path: item.path, isDir: false, bytes: size))
            }
        }

        if isCancelled() { return result }

        result.totalBytes = totalBytes
        result.totalFiles = fileCount
        result.truncated = truncated
        result.error = firstError
        result.entries = aggregates.map { name, agg in
            let path = rootPath.hasSuffix("/") ? rootPath + name : rootPath + "/" + name
            return DiskEntry(id: path, name: name, path: path, isDir: agg.isDir, bytes: agg.bytes)
        }
        .filter { $0.bytes > 0 }
        .sorted { $0.bytes > $1.bytes }
        result.largeFiles = large.sorted { $0.bytes > $1.bytes }.prefix(200).map { $0 }
        if collectListings && !truncated {
            result.listings = assembleListings(rootPath: rootPath,
                                               rootEntries: result.entries,
                                               children: children,
                                               dirFiles: dirFiles,
                                               dirFileCounts: dirFileCounts,
                                               partialParent: partialParent)
        }
        onProgress(fileCount, totalBytes)
        return result
    }
}

// MARK: - 下钻缓存（按目录路径存子树聚合）

/// 轻量 LRU 缓存：键是目录真实路径，值是「该目录的直接子项 + 子树聚合」。
/// 双重上限：节点数 + 估算内存（每条 DiskEntry 约 160B，节点固定开销约 320B）。
/// 只在主线程使用；离开分区整体释放（DiskViewModel.leaveSection）。
final class DiskCache {
    struct Node {
        var entries: [DiskEntry]
        var totalBytes: Int64
        var totalFiles: Int
        var truncated: Bool
    }

    /// 估算常量：三个短字符串 + 结构体本身（保守取大，宁少存不超限）。
    static let bytesPerEntry = 160
    static let bytesPerNode = 320

    let maxBytes: Int
    let maxNodes: Int

    private(set) var estimatedBytes = 0
    private(set) var nodeCount = 0
    private(set) var hits = 0
    private(set) var misses = 0
    private(set) var evictions = 0
    private(set) var invalidations = 0

    private var nodes: [String: Node] = [:]
    private var useOrder: [String] = []

    init(maxBytes: Int = 2 * 1024 * 1024, maxNodes: Int = 48) {
        self.maxBytes = maxBytes
        self.maxNodes = maxNodes
    }

    static func estimate(_ node: Node) -> Int {
        node.entries.count * bytesPerEntry + bytesPerNode
    }

    /// 命中返回节点并刷新 LRU；未命中只记一次 miss。
    func node(for path: String) -> Node? {
        guard let node = nodes[path] else {
            misses += 1
            return nil
        }
        hits += 1
        touch(path)
        return node
    }

    func store(_ node: Node, for path: String) {
        if let old = nodes[path] {
            estimatedBytes -= Self.estimate(old)
        }
        nodes[path] = node
        estimatedBytes += Self.estimate(node)
        touch(path)
        evictIfNeeded()
    }

    /// 失效当前子树（目录自身 + 所有后代）：显式重扫时用。
    func invalidate(subtree path: String) {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        let doomed = nodes.keys.filter { $0 == path || $0.hasPrefix(prefix) }
        for key in doomed {
            if let node = nodes.removeValue(forKey: key) {
                estimatedBytes -= Self.estimate(node)
                invalidations += 1
            }
            useOrder.removeAll { $0 == key }
        }
        nodeCount = nodes.count
    }

    func removeAll() {
        nodes.removeAll(keepingCapacity: false)
        useOrder.removeAll(keepingCapacity: false)
        estimatedBytes = 0
        nodeCount = 0
    }

    private func touch(_ path: String) {
        useOrder.removeAll { $0 == path }
        useOrder.append(path)
    }

    private func evictIfNeeded() {
        while !useOrder.isEmpty, nodes.count > maxNodes || estimatedBytes > maxBytes {
            let oldest = useOrder.removeFirst()
            if let node = nodes.removeValue(forKey: oldest) {
                estimatedBytes -= Self.estimate(node)
                evictions += 1
            }
        }
        nodeCount = nodes.count
    }
}

// MARK: - 磁盘分区（视图）
struct DiskView: View {
    @ObservedObject var model: DiskViewModel

    private var quickPaths: [(String, String)] {
        [
            (L("主目录", "Home"), "~"), (L("下载", "Downloads"), "~/Downloads"),
            (L("文稿", "Documents"), "~/Documents"), (L("桌面", "Desktop"), "~/Desktop"),
            (L("应用程序", "Applications"), "/Applications"), (L("资源库", "Library"), "~/Library")
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            SectionHeader(title: L("磁盘", "Disk"),
                          subtitle: L("分析目录占用、按大小找出大文件与大目录，可逐层下钻；重复大文件只在二次确认后移入系统废纸篓。",
                                      "Analyze usage, find large files and folders and drill down. Duplicates are only moved to Trash after your confirmation.")) {
                HStack(spacing: DS.sm) {
                    if model.isScanning {
                        ProgressView().controlSize(.small)
                    }
                    Button(L("选择目录…", "Choose…")) { model.chooseDirectory() }
                        .buttonStyle(.bordered)
                    Button(model.isScanning ? L("扫描中…", "Scanning…") : L("扫描", "Scan")) { model.rescan() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isScanning || model.scannedPath.isEmpty)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: DS.md) {
                    // P3：空间编年史（30 天曲线 + TOP3 增长目录 + 一句结论）。
                    if let trend = model.trend {
                        ChronicleCard(analysis: trend,
                                      verifiedAt: model.indexVerifiedAt,
                                      indexReady: model.indexReady)
                    } else if model.trendLoaded {
                        ChronicleEmptyCard(snapshotCount: model.trendSnapshotCount)
                    }
                    // P7：海獭日报（今日三行 + 最近 7 条历史；只读本地文件）。
                    DailyReportCard()
                    // P1：首次后台建索引的进度（可取消；完成前下钻走常规扫描）。
                    if model.indexBuilding {
                        indexBuildBanner
                    }
                    if model.indexTruncated && !model.isScanning {
                        StatusBanner(kind: .info,
                                     title: L("目录索引不完整", "Directory index is partial"),
                                     message: L("本次索引达到 40 万文件上限；更深目录进入时仍会按需重算。",
                                                "The index hit the 400k-file limit; deeper folders are still recomputed on demand."))
                    }
                    pathBar
                    breadcrumbBar
                    viewModeBar
                    if model.isScanning && model.viewMode != .duplicates {
                        scanningBanner
                    }
                    if let error = model.errorText {
                        StatusBanner(kind: .warning, title: error)
                    }
                    if model.truncated && !model.isScanning && model.viewMode != .duplicates {
                        StatusBanner(kind: .info,
                                     title: L("结果可能不完整", "Results may be incomplete"),
                                     message: L("已达到 \(model.maxFiles) 个文件的扫描上限；可先进入子目录再扫描。",
                                                "Reached the \(model.maxFiles)-file limit; scan a subfolder instead."))
                    }
                    if model.stopped && !model.isScanning && model.viewMode != .duplicates {
                        StatusBanner(kind: .info,
                                     title: L("扫描已停止", "Scan stopped"),
                                     message: L("未保留部分结果；可重新扫描或换一个目录。",
                                                "Partial results were discarded. Rescan or pick another folder."),
                                     actionTitle: L("重新扫描", "Rescan")) { model.rescan() }
                    }
                    if model.viewMode != .duplicates && !model.entries.isEmpty && !model.isScanning {
                        summaryBar
                    }
                    listArea
                }
                .padding(.horizontal, DS.pageInset)
                .padding(.bottom, DS.lg)
            }
        }
        .onAppear {
            model.autoStartIfNeeded()
            // 截图/验收钩子：直接进入「重复大文件」模式（OTTER_DEDUP_MODE=1）。
            if ProcessInfo.processInfo.environment["OTTER_DEDUP_MODE"] == "1" {
                model.viewMode = .duplicates
            }
        }
        // 离开分区（含关窗）：作废在途扫描并释放下钻缓存与去重结果，不留常驻内存。
        .onDisappear { model.leaveSection() }
    }

    // MARK: 路径与快捷入口

    private var pathBar: some View {
        PanelCard(padding: DS.md) {
            VStack(alignment: .leading, spacing: DS.sm) {
                HStack(spacing: DS.sm) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.accentColor)
                    Text(model.scannedPath.isEmpty ? L("未选择目录", "No folder selected") : model.scannedPath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: DS.sm)
                    if model.isScanning {
                        Text(model.progressText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if model.indexReady, let verified = model.indexVerifiedAt, model.trend == nil {
                        // 有编年史卡片时校验时间已显示在卡片头部，这里只补空态。
                        Text(L("索引校验于 \(hhmm(verified))", "Index verified \(hhmm(verified))"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }
                HStack(spacing: 6) {
                    Text(L("快捷", "Quick"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    ForEach(quickPaths, id: \.1) { item in
                        Button(item.0) { model.setQuick(item.1) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
            }
        }
    }

    private var breadcrumbBar: some View {
        HStack(spacing: DS.sm) {
            Button {
                model.goUp()
            } label: {
                Label(L("上一级", "Up"), systemImage: "arrow.up.left")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(model.isScanning)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(Array(model.breadcrumb.enumerated()), id: \.offset) { index, path in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        let isLast = index == model.breadcrumb.count - 1
                        Button {
                            model.jump(to: index)
                        } label: {
                            Text(displayName(path))
                                .font(.caption)
                                .fontWeight(isLast ? .semibold : .regular)
                                .foregroundStyle(isLast ? Color.primary : Color.secondary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isScanning)
                    }
                }
                .padding(.vertical, 2)
            }
            Spacer(minLength: DS.sm)
            if !model.parentPath.isEmpty {
                Text(L("父级：", "Parent: ") + model.parentPath)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 200, alignment: .trailing)
            }
        }
    }

    /// 视图模式切换：项目 / 大文件 / 重复大文件。重复模式是纯按需入口，
    /// 不切换就不会枚举或读取任何文件内容。
    private var viewModeBar: some View {
        HStack(spacing: DS.md) {
            Picker("", selection: $model.viewMode) {
                ForEach(DiskViewModel.ViewMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 300)
            Spacer(minLength: DS.sm)
            if model.viewMode == .duplicates {
                Text(L("按需读取；离开磁盘分区即释放扫描状态",
                       "Read on demand; scan state is released when you leave this section"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private func displayName(_ path: String) -> String {
        if path == NSHomeDirectory() { return "~" }
        if path.hasPrefix(NSHomeDirectory() + "/") {
            return String(path.dropFirst(NSHomeDirectory().count + 1))
        }
        return (path as NSString).lastPathComponent.isEmpty ? path : (path as NSString).lastPathComponent
    }

    private var indexBuildBanner: some View {
        PanelCard(padding: DS.md) {
            HStack(spacing: DS.md) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("正在后台建立目录索引…", "Building the directory index in the background…"))
                        .font(.callout.weight(.medium))
                    Text(L("已扫描 \(model.indexScanned) 项 · 低优先级 .utility；完成前下钻仍走常规扫描，可随时取消。",
                           "Scanned \(model.indexScanned) items · low-priority .utility. Drill-down keeps using the regular scan until it finishes."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("取消", "Cancel")) { model.cancelIndexBuild() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private var scanningBanner: some View {
        PanelCard(padding: DS.md) {
            HStack(spacing: DS.md) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("正在只读扫描…", "Scanning (read-only)…")).font(.callout.weight(.medium))
                    Text(model.progressText).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("停止", "Stop")) { model.stop() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private var summaryBar: some View {
        HStack(alignment: .bottom, spacing: DS.xl) {
            StatChip(title: L("总计", "Total"), value: Fmt.bytes(Double(model.totalBytes)))
            StatChip(title: L("文件", "Files"), value: "\(model.totalFiles)")
            StatChip(title: L("项目", "Items"), value: "\(model.entries.count)")
            if model.servedFromIndex {
                Text(L("索引", "Index"))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                    .help(L("命中持久化目录索引：只 stat 了当前层直接子目录，未重扫整棵子树；点「扫描」可强制全量重扫。",
                            "Served from the persistent directory index: only the current level was stat'ed, no subtree rescan. Press Scan to force a full rescan."))
            } else if model.servedFromCache {
                Text(L("缓存", "Cached"))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                    .help(L("命中下钻缓存，未重新扫描；点「扫描」可重新扫描当前目录",
                            "Served from the drill-down cache without rescanning. Press Scan to rescan this folder."))
            }
            Spacer()
        }
        .padding(.top, DS.xs)
    }

    // MARK: 列表

    @ViewBuilder
    private var listArea: some View {
        if model.viewMode == .duplicates {
            // 重复大文件：独立三态（空闲/扫描/结果），与磁盘统计扫描互不干扰。
            DedupPane(model: model.dedup, root: model.scannedPath)
                .frame(maxHeight: .infinity)
        } else if model.stopped && !model.isScanning && model.entries.isEmpty {
            EmptyStateView(icon: "stop.circle",
                           title: L("扫描已停止", "Scan Stopped"),
                           message: L("扫描在完成前被停止，未保留部分结果。可重新扫描当前目录。",
                                      "The scan stopped before finishing and partial results were discarded. You can rescan this folder."),
                           actionTitle: L("重新扫描", "Rescan")) { model.rescan() }
                .frame(maxHeight: .infinity)
        } else if !model.hasScanned && !model.isScanning && model.errorText == nil {
            // 首屏：还没扫描过 —— 明确引导，不能误导成「空目录」。
            EmptyStateView(icon: "internaldrive",
                           title: L("选择目录开始分析", "Choose a folder to begin"),
                           message: L("选择目录或点击右上角「扫描」，按大小查看大文件与大目录。占用分析是只读的；重复大文件处置也只在二次确认后移入系统废纸篓。",
                                      "Choose a folder or press Scan to list large files and folders by size. Usage analysis is read-only; duplicates are only moved to Trash after confirmation."),
                           actionTitle: L("扫描当前目录", "Scan This Folder")) { model.rescan() }
                .frame(maxHeight: .infinity)
        } else if !model.isScanning && model.entries.isEmpty && model.errorText == nil {
            EmptyStateView(icon: "folder",
                           title: L("该目录没有可显示的项目", "Nothing to Show"),
                           message: L("该目录为空，或没有可统计大小的项目。可返回上一级或换一个目录。",
                                      "This folder is empty or has nothing measurable. Go up a level or pick another folder."),
                           actionTitle: L("重新扫描", "Rescan")) { model.rescan() }
                .frame(maxHeight: .infinity)
        } else if model.entries.isEmpty && model.isScanning {
            EmptyStateView(icon: "hourglass",
                           title: L("正在扫描…", "Scanning…"),
                           message: L("大目录可能需要一些时间，可继续操作其他分区。",
                                      "Large folders can take a while. You can keep using other sections."))
                .frame(maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: DS.sm) {
                if model.viewMode == .largeFiles {
                    HStack(spacing: DS.sm) {
                        Text(L("阈值", "Threshold")).font(.caption).foregroundStyle(.secondary)
                        Menu(Fmt.bytes(Double(model.largeFileThreshold))) {
                            ForEach([20, 100, 500, 1024], id: \.self) { mb in
                                Button("\(mb) MB") {
                                    model.largeFileThreshold = Int64(mb) * 1024 * 1024
                                    model.rescan()
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 90)
                        Spacer()
                        Text(model.servedFromIndex
                             ? L("索引下钻只收集本层大文件；整树大文件请点「扫描」",
                                 "Index drill-down lists this level only; press Scan for the whole tree")
                             : L("扫描时收集，修改阈值会重新扫描", "Collected during scan; changing it rescans"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                entryList
            }
        }
    }

    private var entryList: some View {
        LazyVStack(spacing: 0) {
            let items: [DiskEntry] = model.viewMode == .items ? model.entries : model.largeFiles
            if items.isEmpty {
                Text(L("未发现大于 \(Fmt.bytes(Double(model.largeFileThreshold))) 的单个文件",
                       "No files larger than \(Fmt.bytes(Double(model.largeFileThreshold)))"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, DS.xl)
            } else {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 {
                        Rectangle().fill(DS.divider).frame(height: DS.hairline)
                    }
                    entryRow(entry)
                }
            }
        }
        .cardSurface(padding: nil)
    }

    private func entryRow(_ entry: DiskEntry) -> some View {
        let fraction = model.totalBytes > 0 ? Double(entry.bytes) / Double(model.totalBytes) : 0
        return HStack(spacing: 10) {
            Image(systemName: entry.isDir ? "folder.fill" : "doc.fill")
                .font(.system(size: 13))
                .foregroundStyle(entry.isDir ? Color.accentColor : Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(.callout.weight(entry.isDir ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(entry.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: DS.sm)
            VStack(alignment: .trailing, spacing: 2) {
                Text(Fmt.bytes(Double(entry.bytes)))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                HStack(spacing: 5) {
                    ZStack(alignment: .leading) {
                        Capsule().fill(DS.track).frame(width: 38, height: 3)
                        Capsule()
                            .fill(Color.accentColor.opacity(0.6))
                            .frame(width: max(1, 38 * CGFloat(min(max(fraction, 0), 1))), height: 3)
                    }
                    Text(String(format: "%.1f%%", fraction * 100))
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
            }
            .frame(width: 96, alignment: .trailing)

            Button { revealInFinder(entry) } label: {
                Image(systemName: "folder")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("在 Finder 中显示", "Reveal in Finder"))

            if entry.isDir {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 8)
            } else {
                Color.clear.frame(width: 8)
            }
        }
        .padding(.horizontal, DS.md)
        .padding(.vertical, DS.sm)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture { if entry.isDir { model.drill(entry) } }
        .contextMenu {
            Button(L("在 Finder 中显示", "Reveal in Finder")) { revealInFinder(entry) }
        }
    }

    private func hhmm(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private func revealInFinder(_ entry: DiskEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
    }
}

extension DiskViewModel {
    /// 真实路径（realpath）：/tmp 等符号链接目录会被解析成 /private/tmp，
    /// 保证 walk 的前缀裁剪与 FileManager.enumerator 返回的路径一致。
    private static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// 由「每个目录的直接子项 + 本目录直属文件字节」自底向上算出子树聚合，产出缓存节点数据。
    /// `partialParent`：因为预算中断而记录不完整的目录，直接丢弃（宁可不缓存，也不缓存半份）。
    private static func assembleListings(rootPath: String,
                                         rootEntries: [DiskEntry],
                                         children: [String: [String: Agg]],
                                         dirFiles: [String: Int64],
                                         dirFileCounts: [String: Int],
                                         partialParent: String?) -> [String: Listing] {
        let childPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        func join(_ dir: String, _ name: String) -> String {
            dir.hasSuffix("/") ? dir + name : dir + "/" + name
        }

        var subtreeBytes = dirFiles
        var subtreeFiles = dirFileCounts
        for (dir, kids) in children {
            if subtreeBytes[dir] == nil { subtreeBytes[dir] = 0 }
            if subtreeFiles[dir] == nil { subtreeFiles[dir] = 0 }
            for (name, agg) in kids where agg.isDir {
                let child = join(dir, name)
                if subtreeBytes[child] == nil { subtreeBytes[child] = 0 }
                if subtreeFiles[child] == nil { subtreeFiles[child] = 0 }
            }
        }
        // 深路径先汇总：父目录一定比子目录浅，反向遍历即可自底向上。
        for dir in subtreeBytes.keys.sorted(by: { depth($0) > depth($1) }) {
            guard dir != rootPath, dir.hasPrefix(childPrefix) else { continue }
            let parent = (dir as NSString).deletingLastPathComponent
            guard subtreeBytes[parent] != nil else { continue }
            subtreeBytes[parent, default: 0] += subtreeBytes[dir] ?? 0
            subtreeFiles[parent, default: 0] += subtreeFiles[dir] ?? 0
        }

        var out: [String: Listing] = [:]
        for (dir, kids) in children {
            if let partial = partialParent, dir == partial { continue }
            var list: [DiskEntry] = []
            list.reserveCapacity(kids.count)
            for (name, agg) in kids {
                let child = join(dir, name)
                let bytes = agg.isDir ? (subtreeBytes[child] ?? agg.bytes) : agg.bytes
                if bytes <= 0 { continue }
                list.append(DiskEntry(id: child, name: name, path: child, isDir: agg.isDir, bytes: bytes))
            }
            list.sort { $0.bytes > $1.bytes }
            let bytes = list.reduce(Int64(0)) { $0 + $1.bytes }
            out[dir] = Listing(entries: list, totalBytes: bytes, totalFiles: subtreeFiles[dir] ?? 0)
        }
        out[rootPath] = Listing(entries: rootEntries,
                                totalBytes: rootEntries.reduce(Int64(0)) { $0 + $1.bytes },
                                totalFiles: subtreeFiles[rootPath] ?? 0)
        return out
    }

    private static func encodeSelfTest(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"mode\":\"disk\",\"ok\":false,\"error\":\"JSON 序列化失败\"}"
        }
        return text
    }

    /// 自测：fixture 覆盖稀疏文件/硬链接/符号链接，断言只按实际占用统计。
    static func fixtureSelfTestJSON() -> String {
        let fm = FileManager.default
        let root = "/tmp/otter-disk-fixture"
        try? fm.removeItem(atPath: root)
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/real.bin", contents: Data(count: 1_000_000))
        try? fm.linkItem(atPath: root + "/real.bin", toPath: root + "/hardlink.bin")
        // 2GB 稀疏文件：逻辑大小 2GB，实际占用接近 0（只按 allocated size 统计）。
        fm.createFile(atPath: root + "/sparse.bin", contents: Data())
        if let fh = FileHandle(forWritingAtPath: root + "/sparse.bin") {
            fh.truncateFile(atOffset: 2_000_000_000)
            fh.closeFile()
        }
        // 指向 /System 的符号链接，不应被跟随。
        try? fm.createSymbolicLink(atPath: root + "/syslink", withDestinationPath: "/System")

        // 故意传未解析的 /tmp 路径：walk 内部必须自己 realpath（生产修复点，防止前缀错位）。
        let scanRoot = URL(fileURLWithPath: root)
        let result = walk(url: scanRoot, limit: 1_000_000,
                          isCancelled: { false }, onProgress: { _, _ in })
        let real = (try? fm.attributesOfItem(atPath: root + "/real.bin")[.size] as? Int64) ?? 0
        let sparseLogical = (try? fm.attributesOfItem(atPath: root + "/sparse.bin")[.size] as? Int64) ?? 0
        let hardlinkCountedOnce = result.totalFiles == 2
        let sparseExcluded = result.totalBytes < 1_500_000
        let symlinkSkipped = !result.entries.contains { $0.name == "syslink" }
        let ok = result.error == nil && hardlinkCountedOnce && sparseExcluded && symlinkSkipped

        // D5：下钻缓存断言（子树聚合、命中、未命中、失效、双重上限下的 LRU 淘汰）。
        let cacheRoot = "/tmp/otter-disk-cache-fixture"
        try? fm.removeItem(atPath: cacheRoot)
        try? fm.createDirectory(atPath: cacheRoot + "/sub/deep", withIntermediateDirectories: true)
        fm.createFile(atPath: cacheRoot + "/plain.bin", contents: Data(count: 100_000))
        fm.createFile(atPath: cacheRoot + "/sub/a.bin", contents: Data(count: 300_000))
        fm.createFile(atPath: cacheRoot + "/sub/deep/b.bin", contents: Data(count: 200_000))
        let cacheWalk = walk(url: URL(fileURLWithPath: cacheRoot), limit: 1_000_000,
                             collectListings: true,
                             isCancelled: { false }, onProgress: { _, _ in })
        // walk 内部会 realpath（/tmp → /private/tmp），缓存键必须是解析后的真实路径。
        let cacheRootReal: String = {
            guard let resolved = realpath(cacheRoot, nil) else { return cacheRoot }
            defer { free(resolved) }
            return String(cString: resolved)
        }()
        let subKey = cacheRootReal + "/sub"
        let deepKey = cacheRootReal + "/sub/deep"
        let listingsOK = cacheWalk.listings[cacheRootReal] != nil
            && cacheWalk.listings[subKey] != nil
            && cacheWalk.listings[deepKey] != nil
        let subListing = cacheWalk.listings[subKey]
        let subAggregateOK = (subListing?.totalBytes ?? 0) >= 500_000
            && (subListing?.totalBytes ?? 0) <= 900_000
            && (subListing?.totalFiles ?? 0) == 2
            && (subListing?.entries.contains { $0.isDir && $0.name == "deep" } ?? false)
        let cache = DiskCache(maxBytes: 512 * 1024, maxNodes: 8)
        for (path, listing) in cacheWalk.listings {
            cache.store(DiskCache.Node(entries: listing.entries,
                                       totalBytes: listing.totalBytes,
                                       totalFiles: listing.totalFiles,
                                       truncated: cacheWalk.truncated),
                        for: path)
        }
        let cacheHit = cache.node(for: subKey) != nil
        let cacheMiss = cache.node(for: cacheRoot + "/not-cached") == nil
        cache.invalidate(subtree: cacheRootReal)
        let cacheInvalidated = cache.node(for: subKey) == nil && cache.node(for: cacheRootReal) == nil

        let lru = DiskCache(maxBytes: 5_000, maxNodes: 2)
        for index in 0..<6 {
            lru.store(DiskCache.Node(entries: [], totalBytes: Int64(index), totalFiles: 0, truncated: false),
                      for: "/tmp/otter-disk-lru/\(index)")
        }
        let cacheEvicted = lru.nodeCount <= 2 && lru.evictions >= 4
            && lru.estimatedBytes <= lru.maxBytes

        return encodeSelfTest([
            "mode": "disk-fixture",
            "ok": ok,
            "bytes": result.totalBytes,
            "files": result.totalFiles,
            "logicalRealFile": real,
            "logicalSparseFile": sparseLogical,
            "hardlinkCountedOnce": hardlinkCountedOnce,
            "sparseExcluded": sparseExcluded,
            "symlinkSkipped": symlinkSkipped,
            "error": result.error ?? "",
            "cacheListings": cacheWalk.listings.count,
            "cacheListingsOK": listingsOK,
            "cacheSubtreeAggregateOK": subAggregateOK,
            "cacheSubtreeBytes": subListing?.totalBytes ?? 0,
            "cacheSubtreeFiles": subListing?.totalFiles ?? 0,
            "cacheHit": cacheHit,
            "cacheMiss": cacheMiss,
            "cacheInvalidated": cacheInvalidated,
            "cacheEvicted": cacheEvicted,
            "cacheMaxBytes": cache.maxBytes,
            "cacheEstimatedBytes": lru.estimatedBytes
        ])
    }

    /// 自测：扫描指定目录并输出总量 + 前 10 项，用于和 du 对照。
    static func selfTestJSON(path: String) -> String {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        guard exists, isDir.boolValue else {
            return encodeSelfTest([
                "mode": "disk-scan",
                "ok": false,
                "path": url.path,
                "bytes": 0,
                "files": 0,
                "truncated": false,
                "error": exists ? "目标不是目录：\(url.path)" : "目录不存在：\(url.path)"
            ])
        }
        // 故意传未解析的 /tmp 路径：walk 内部必须自己 realpath（生产修复点，防止前缀错位）。
        let scanRoot = URL(fileURLWithPath: url.path)
        let result = walk(url: scanRoot, limit: 1_000_000,
                          isCancelled: { false }, onProgress: { _, _ in })
        let top = result.entries.prefix(10).map { entry -> [String: Any] in
            ["name": entry.name, "bytes": entry.bytes, "isDir": entry.isDir]
        }
        return encodeSelfTest([
            "mode": "disk-scan",
            "ok": result.error == nil,
            "path": url.path,
            "scannedPath": canonicalPath(url.path),
            "bytes": result.totalBytes,
            "files": result.totalFiles,
            "truncated": result.truncated,
            "top": Array(top),
            "error": result.error ?? ""
        ])
    }
}
