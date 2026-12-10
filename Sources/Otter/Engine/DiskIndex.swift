import Foundation
import Darwin

// MARK: - 惰性目录聚合索引（P1）
//
// 目标：把「一次全量 walk」的结果按目录落盘，之后下钻只需读索引 + stat 当前层，
// 不再重扫整棵子树。设计要点：
//   · 每目录一条定长 48B 记录 + 路径 arena（名字分段存，父链重建完整路径）；
//   · 单文件持久化在 ~/Library/Caches/<bundleid>/diskindex/index.bin（可重建数据）；
//   · 文件头带 magic/版本/记录数/卷 st_dev/校验和，损坏或换卷 → 静默重建；
//   · tmp + rename 原子写；
//   · 首次构建后台 .utility 全量 walk（与 DiskViewModel.walk 同口径：
//     allocatedSize、硬链接 fileResourceIdentifier 去重、symlink 跳过、40 万上限）；
//   · 下钻：枚举当前层 → 直接子目录 mtime 与索引比对 → 一致用聚合值，
//     不一致只重算 dirty 子树并回写；24h 后低 QoS 全量重校验一次。
//
// 诚实边界：目录 mtime 只对「条目增删/改名」敏感，文件原地改写不会改变任何目录
// mtime，因此占用值会滞后（上限 = 原地增长总量），直到该子树被下钻或 24h 重校验。
struct DiskIndexDir: Equatable {
    var bytes: Int64
    var files: Int
    var mtime: Double
    var maxDescendantMtime: Double
}

struct DiskIndexListing {
    var entries: [DiskEntry]
    var totalBytes: Int64
    var totalFiles: Int
    var repaired: Int
    var verifiedAt: Date
    var usedIndex: Bool
}

final class DiskIndex {
    // MARK: - 磁盘格式常量

    static let magic: [UInt8] = Array("OTTERDIX".utf8)
    static let version: UInt32 = 1
    static let headerSize = 128
    static let recordSize = 56
    static let maxFiles = 400_000
    static let maxAge: TimeInterval = 24 * 60 * 60

    /// 定长记录（序列化时手工按小端写入，保证跨进程稳定 48B）。
    private struct Record {
        var parent: UInt32        // 根记录为 UInt32.max
        var nameOffset: UInt32    // 指向 arena 的 NUL 结尾名字（根存完整路径）
        var fileCount: UInt32
        var childCount: UInt32
        var allocBytes: UInt64
        var mtime: Double
        var maxDescendantMtime: Double
        var pathHash: UInt64      // 完整路径 FNV-1a：查询/重建 hash 表无需重建字符串
        var flags: UInt16
        var reserved: UInt16
        var generation: UInt32
    }

    /// 一份已加载/刚构建好的索引（数组写时复制，读取方拿快照后不受后续替换影响）。
    private struct IndexFile {
        var records: [Record]
        var arena: Data
        var hashes: [UInt64]
        var hashIndices: [UInt32]
        var builtAt: Double
        var volumeDevice: UInt32
        var truncated: Bool
        var rootPath: String
    }

    /// 用 class 而不是 struct：构建时每个文件都要累加父目录，
    /// 引用语义可以省掉「读结构体→改→写回字典」的 COW 开销和 String 引用计数。
    private final class DirAgg {
        let parent: String
        let depth: Int
        var directBytes: Int64 = 0
        var directFiles: Int = 0
        var mtime: Double
        var maxMtime: Double
        var childDirs: Int = 0
        var bytes: Int64 = 0
        var files: Int = 0
        init(parent: String, depth: Int, mtime: Double) {
            self.parent = parent
            self.depth = depth
            self.mtime = mtime
            self.maxMtime = mtime
        }
    }

    private struct BuildStats {
        var dirs: [String: DirAgg]
        var truncated: Bool
        var scanned: Int
        var files: Int
        var bytes: Int64
        var loopMs: Int = 0
        var sortMs: Int = 0
        var propagateMs: Int = 0
    }

    // MARK: - 状态（跨队列由 lock 保护）

    let fileURL: URL
    let rootPath: String
    private let lock = NSLock()
    private var stored: IndexFile?
    private var cancelFlag = false
    private var generationCounter = 0

    /// 只读诊断计数（UI/报告用）。
    private(set) var hits = 0
    private(set) var misses = 0
    private(set) var repairs = 0
    private(set) var lastBuildMs = 0
    private(set) var lastCollectMs = 0
    private(set) var lastCollectLoopMs = 0
    private(set) var lastCollectSortMs = 0
    private(set) var lastCollectPropagateMs = 0
    private(set) var lastFinalizeMs = 0
    private(set) var lastSaveMs = 0
    private(set) var lastListMs = 0
    private(set) var lastSaveBytes = 0
    private(set) var lastVerifiedAt: Date?
    private(set) var lastBuildTruncated = false
    private(set) var rebuildsFromCorruption = 0
    private(set) var isBuilding = false

    init(fileURL: URL? = nil, rootPath: String = NSHomeDirectory()) {
        self.fileURL = fileURL ?? DiskIndex.defaultFileURL()
        self.rootPath = DiskIndex.canonical(rootPath)
    }

    /// 可重建数据放 Caches（系统可随时清理，且不占备份体积）。
    static func defaultFileURL() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let bundle = Bundle.main.bundleIdentifier ?? "com.ottermac.app"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("diskindex", isDirectory: true)
            .appendingPathComponent("index.bin")
    }

    // MARK: - 对外查询

    var isLoaded: Bool {
        lock.lock(); defer { lock.unlock() }
        return stored != nil
    }

    var builtAt: Date? {
        lock.lock(); defer { lock.unlock() }
        guard let s = stored else { return nil }
        return Date(timeIntervalSince1970: s.builtAt)
    }

    var recordCount: Int {
        lock.lock(); defer { lock.unlock() }
        return stored?.records.count ?? 0
    }

    var fileSizeBytes: Int {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
    }

    var truncated: Bool {
        lock.lock(); defer { lock.unlock() }
        return stored?.truncated ?? false
    }

    var verifiedAt: Date? { lastVerifiedAt }

    /// 24h TTL：过期后建议后台全量重校验。
    func needsRevalidate(now: Date = Date()) -> Bool {
        guard let t = builtAt else { return true }
        return now.timeIntervalSince(t) > DiskIndex.maxAge
    }

    /// 加载并校验文件；损坏/换卷/版本不符返回 false（调用方静默重建，不打扰用户）。
    @discardableResult
    func load() -> Bool {
        // 用 mmap 读：9MB 级索引只需常驻 dirty 的记录/hash/arena，
        // 干净的文件页不计入 footprint，也不必先复制一份完整 Data。
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
              data.count >= DiskIndex.headerSize else {
            return false
        }
        guard let file = DiskIndex.parse(data) else {
            lock.lock(); stored = nil; lock.unlock()
            return false
        }
        guard file.rootPath == rootPath else { return false }
        guard DiskIndex.volumeDevice(of: rootPath) == file.volumeDevice else { return false }
        lock.lock()
        stored = file
        lock.unlock()
        lastBuildTruncated = file.truncated
        lastSaveBytes = data.count
        DiskIndex.relieveMemory()
        return true
    }

    /// 索引是否覆盖该路径。
    func covers(_ path: String) -> Bool {
        guard isLoaded else { return false }
        let p = DiskIndex.canonical(path)
        return p == rootPath || p.hasPrefix(rootPath + "/")
    }

    /// 取某目录的聚合值（不校验 mtime，纯读）。
    func node(for path: String) -> DiskIndexDir? {
        lock.lock(); defer { lock.unlock() }
        guard let s = stored, let idx = DiskIndex.recordIndex(for: DiskIndex.canonical(path), in: s) else {
            misses += 1
            return nil
        }
        let r = s.records[idx]
        guard r.flags & 1 != 0 else { misses += 1; return nil }
        hits += 1
        return DiskIndexDir(bytes: Int64(r.allocBytes),
                            files: Int(r.fileCount),
                            mtime: r.mtime,
                            maxDescendantMtime: r.maxDescendantMtime)
    }

    /// 索引里最大的 N 个目录（按子树占用）。用于每日趋势快照的 top-50。
    /// 只对最终入选的 N 条重建路径：116k 目录全量重建字符串会瞬时吃掉几十 MB。
    func topDirectories(limit: Int) -> [(path: String, bytes: Int64)] {
        guard limit > 0 else { return [] }
        lock.lock(); let s = stored; lock.unlock()
        guard let file = s else { return [] }
        var best: [(bytes: Int64, idx: Int)] = []
        best.reserveCapacity(limit)
        for idx in 0..<file.records.count {
            let r = file.records[idx]
            guard r.flags & 1 != 0, r.allocBytes > 0 else { continue }
            let bytes = Int64(r.allocBytes)
            if best.count < limit {
                best.append((bytes, idx))
                if best.count == limit { best.sort { $0.bytes < $1.bytes } }
            } else if bytes > best[0].bytes {
                best[0] = (bytes, idx)
                if best.count > 1 {
                    var i = 0
                    while i + 1 < best.count, best[i].bytes > best[i + 1].bytes {
                        best.swapAt(i, i + 1)
                        i += 1
                    }
                }
            }
        }
        var seen = Set<String>()
        var out: [(path: String, bytes: Int64)] = []
        for item in best.sorted(by: { $0.bytes > $1.bytes }) {
            guard let path = DiskIndex.path(of: item.idx, in: file) else { continue }
            if seen.insert(path).inserted {
                out.append((path, item.bytes))
            }
        }
        return out
    }

    // MARK: - 构建

    /// 异步首次构建（.utility QoS）。已经加载且未过期时直接返回。
    func startBuildIfNeeded(onProgress: @escaping (Int, Int) -> Void,
                            onDone: @escaping (Bool) -> Void) {
        lock.lock()
        if stored != nil { lock.unlock(); onDone(true); return }
        if isBuilding { lock.unlock(); onDone(false); return }
        isBuilding = true
        cancelFlag = false
        generationCounter += 1
        let generation = generationCounter
        lock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let started = Date()
            let ok = self.buildSynchronously(limit: DiskIndex.maxFiles,
                                             isCancelled: { self.buildCancelled(generation: generation) },
                                             onProgress: { scanned, files in
                onProgress(scanned, files)
            })
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            self.lock.lock()
            self.isBuilding = false
            self.lastBuildMs = ok ? ms : 0
            self.lock.unlock()
            onDone(ok)
        }
    }

    /// 24h 全量重校验：后台低 QoS 重建一次并原子替换（旧索引在替换前继续可用）。
    func startRevalidate(onProgress: @escaping (Int, Int) -> Void,
                         onDone: @escaping (Bool) -> Void) {
        lock.lock()
        if isBuilding { lock.unlock(); onDone(false); return }
        isBuilding = true
        cancelFlag = false
        generationCounter += 1
        let generation = generationCounter
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let ok = self.buildSynchronously(limit: DiskIndex.maxFiles,
                                             isCancelled: { self.buildCancelled(generation: generation) },
                                             onProgress: onProgress)
            self.lock.lock(); self.isBuilding = false; self.lock.unlock()
            if ok { self.rebuildsFromCorruption += 0 }
            onDone(ok)
        }
    }

    func cancelBuild() {
        lock.lock(); cancelFlag = true; lock.unlock()
    }

    private func buildCancelled(generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelFlag || generationCounter != generation
    }

    /// 同步全量构建（自测直接调用；生产走 startBuildIfNeeded）。
    @discardableResult
    func buildSynchronously(limit: Int,
                            isCancelled: () -> Bool,
                            onProgress: (Int, Int) -> Void) -> Bool {
        let root = rootPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let collectStart = Date()
        let stats = DiskIndex.collect(root: root, limit: limit,
                                      isCancelled: isCancelled, onProgress: onProgress)
        let collectMs = Int(Date().timeIntervalSince(collectStart) * 1000)
        if isCancelled() { return false }
        let finalizeStart = Date()
        guard let file = DiskIndex.makeIndexFile(from: stats, rootPath: root) else { return false }
        let finalizeMs = Int(Date().timeIntervalSince(finalizeStart) * 1000)
        let saveStart = Date()
        guard save(file) else { return false }
        let saveMs = Int(Date().timeIntervalSince(saveStart) * 1000)
        lock.lock()
        lastCollectMs = collectMs
        lastCollectLoopMs = stats.loopMs
        lastCollectSortMs = stats.sortMs
        lastCollectPropagateMs = stats.propagateMs
        lastFinalizeMs = finalizeMs
        lastSaveMs = saveMs
        lock.unlock()
        lock.lock()
        stored = file
        lastBuildTruncated = stats.truncated
        lastSaveBytes = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        lastVerifiedAt = Date()
        lock.unlock()
        // 构建期间 11.6 万目录的临时字典/记录数组会留下大量已 free 的脏页；
        // 主动归还给系统，避免主窗 footprint 被一次性构建永久抬高。
        DiskIndex.relieveMemory()
        return true
    }

    // MARK: - 下钻查询（索引命中 + 当前层一致性校验 + dirty 子树惰性重算）

    /// 返回当前层的条目；索引不可用/无法枚举时返回 nil（调用方退回现有全量扫描）。
    func listing(for rawPath: String,
                 limit: Int,
                 isCancelled: () -> Bool,
                 onRepair: (String) -> Void = { _ in }) -> DiskIndexListing? {
        let path = DiskIndex.canonical(rawPath)
        let started = Date()
        var file: IndexFile
        lock.lock()
        guard let s = stored else { lock.unlock(); misses += 1; return nil }
        file = s
        lock.unlock()
        guard path == file.rootPath || path.hasPrefix(file.rootPath + "/") else { return nil }
        guard let selfIdx = DiskIndex.recordIndex(for: path, in: file) else {
            misses += 1
            return nil
        }

        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey,
                                      .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
                                      .fileResourceIdentifierKey, .linkCountKey,
                                      .contentModificationDateKey]
        guard let children = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: path),
                                                        includingPropertiesForKeys: keys,
                                                        options: []) else {
            return nil
        }

        var entries: [DiskEntry] = []
        entries.reserveCapacity(children.count)
        var seenInodes = Set<String>()
        var totalBytes: Int64 = 0
        var totalFiles = 0
        var repaired = 0
        var dirtyPaths: [String] = []

        for item in children {
            if isCancelled() { return nil }
            let values = try? item.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true { continue }
            let isDir = values?.isDirectory ?? false
            let name = item.lastPathComponent
            let childPath = item.path
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0

            if isDir {
                var bytes: Int64 = 0
                var files = 0
                var dirty = false
                if let recIdx = DiskIndex.recordIndex(for: childPath, in: file) {
                    let rec = file.records[recIdx]
                    if rec.flags & 1 != 0, abs(rec.mtime - mtime) <= 0.001 {
                        bytes = Int64(rec.allocBytes)
                        files = Int(rec.fileCount)
                    } else {
                        dirty = true
                    }
                } else {
                    dirty = true
                }
                if dirty {
                    dirtyPaths.append(childPath)
                    onRepair(name)
                    if let fresh = rebuildSubtree(path: childPath, in: &file,
                                                  limit: limit, isCancelled: isCancelled) {
                        bytes = fresh.bytes
                        files = fresh.files
                        repaired += 1
                    }
                }
                guard bytes > 0 else { continue }
                totalBytes += bytes
                totalFiles += files
                entries.append(DiskEntry(id: childPath, name: name, path: childPath,
                                         isDir: true, bytes: bytes))
            } else {
                var size = Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
                if let linkCount = values?.linkCount, linkCount > 1,
                   let inode = values?.fileResourceIdentifier {
                    let key = String(describing: inode)
                    if seenInodes.contains(key) { continue }
                    seenInodes.insert(key)
                }
                if size <= 0 { size = 0 }
                totalBytes += size
                totalFiles += 1
                if size > 0 {
                    entries.append(DiskEntry(id: childPath, name: name, path: childPath,
                                             isDir: false, bytes: size))
                }
            }
        }

        // 当前层聚合值回写（可能因下层 dirty 重算，或本层直接文件增删而变）。
        var current = file.records[selfIdx]
        let newBytes = UInt64(max(0, totalBytes))
        let newFiles = UInt32(max(0, totalFiles))
        let actualMtime = (try? URL(fileURLWithPath: path)
            .resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate?.timeIntervalSince1970 ?? current.mtime
        var currentChanged = false
        if current.allocBytes != newBytes || current.fileCount != newFiles
            || abs(current.mtime - actualMtime) > 0.001 {
            current.mtime = actualMtime
            current.maxDescendantMtime = max(current.maxDescendantMtime, actualMtime)
            currentChanged = true
            let deltaBytes = Int64(newBytes) - Int64(current.allocBytes)
            let deltaFiles = Int(newFiles) - Int(current.fileCount)
            current.allocBytes = newBytes
            current.fileCount = newFiles
            file.records[selfIdx] = current
            var parent = current.parent
            var guardCount = 0
            while parent != UInt32.max, Int(parent) < file.records.count, guardCount < 4096 {
                var p = file.records[Int(parent)]
                p.allocBytes = UInt64(max(0, Int64(p.allocBytes) + deltaBytes))
                p.fileCount = UInt32(max(0, Int(p.fileCount) + deltaFiles))
                file.records[Int(parent)] = p
                parent = p.parent
                guardCount += 1
            }
        }

        // 有 dirty 重算/本层变化才落盘（原子写）；纯命中不产生任何 I/O。
        if repaired > 0 || !dirtyPaths.isEmpty || currentChanged {
            if !save(file) { return nil }
            lock.lock(); stored = file; repairs += repaired; lock.unlock()
        }

        entries.sort { $0.bytes > $1.bytes }
        let verified = Date()
        lastListMs = Int(Date().timeIntervalSince(started) * 1000)
        lastVerifiedAt = verified
        return DiskIndexListing(entries: entries,
                                totalBytes: totalBytes,
                                totalFiles: totalFiles,
                                repaired: repaired,
                                verifiedAt: verified,
                                usedIndex: true)
    }

    /// 重算一个 dirty 子树：全量 walk 该子树（同口径），把新记录追加进 arena。
    /// 旧记录不删除：查询按 hash 取「最新一条」，旧记录只有在路径重新存在时才会再被选中，
    /// 下次全量重建会自然压实。
    private func rebuildSubtree(path: String,
                                in file: inout IndexFile,
                                limit: Int,
                                isCancelled: () -> Bool) -> (bytes: Int64, files: Int)? {
        let stats = DiskIndex.collect(root: path, limit: min(limit, DiskIndex.maxFiles),
                                      isCancelled: isCancelled, onProgress: { _, _ in })
        if isCancelled() { return nil }
        guard let rootAgg = stats.dirs[path] else { return nil }
        var mini = stats
        // 只保留本子树（collect 的 root 就是 path，理论上是干净的；防御性过滤）。
        mini.dirs = mini.dirs.filter { $0.key == path || $0.key.hasPrefix(path + "/") }
        guard let made = DiskIndex.makeIndexFile(from: mini, rootPath: path) else { return nil }

        // mini 的根记录在 made 里是 index 0；把整棵 mini 追加到当前索引。
        let base = file.records.count
        let oldBytes: Int64
        let oldFiles: Int
        if let old = DiskIndex.recordIndex(for: path, in: file) {
            oldBytes = Int64(file.records[old].allocBytes)
            oldFiles = Int(file.records[old].fileCount)
        } else {
            oldBytes = 0
            oldFiles = 0
        }
        let parentIndex = DiskIndex.recordIndex(for: (path as NSString).deletingLastPathComponent, in: file)
        let newNameStart = file.arena.count

        // arena 先追加 mini 的 arena（mini 的 nameOffset 是相对 mini.arena 的）。
        // 注意：mini 的根记录存的是「完整路径」，接进主索引后只能存路径最后一段，
        // 否则父链重组会拼出 root/Alpha//private/tmp/.../Alpha 这种伪路径。
        file.arena.append(made.arena)
        let miniRootNameOffset = UInt32(file.arena.count)
        file.arena.append(contentsOf: (path as NSString).lastPathComponent.utf8)
        file.arena.append(0)
        for (i, rec) in made.records.enumerated() {
            var r = rec
            r.nameOffset = UInt32(newNameStart + Int(rec.nameOffset))
            if i == 0 {
                r.parent = parentIndex.map { UInt32($0) } ?? UInt32.max
                r.nameOffset = miniRootNameOffset
            } else {
                r.parent = UInt32(base + Int(rec.parent))
            }
            r.generation = UInt32(base + i)
            file.records.append(r)
        }
        // 祖先聚合按 delta 冒泡（从 dirty 子树的父目录一路到根）。
        let deltaBytes = Int64(rootAgg.bytes) - oldBytes
        let deltaFiles = rootAgg.files - oldFiles
        if let parentIndex = parentIndex {
            var node = parentIndex
            var guardCount = 0
            while guardCount < 4096 {
                var p = file.records[node]
                p.allocBytes = UInt64(max(0, Int64(p.allocBytes) + deltaBytes))
                p.fileCount = UInt32(max(0, Int(p.fileCount) + deltaFiles))
                p.maxDescendantMtime = max(p.maxDescendantMtime, rootAgg.maxMtime)
                file.records[node] = p
                let up = p.parent
                if up == UInt32.max || Int(up) >= file.records.count { break }
                node = Int(up)
                guardCount += 1
            }
        }
        let pairs = DiskIndex.computeHashTable(file)
        file.hashes = pairs.hashes
        file.hashIndices = pairs.indices
        return (rootAgg.bytes, rootAgg.files)
    }

    // MARK: - 序列化

    private func save(_ file: IndexFile) -> Bool {
        guard let data = DiskIndex.serialize(file) else { return false }
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = fileURL.appendingPathExtension("tmp-\(ProcessInfo.processInfo.processIdentifier)")
        do {
            try data.write(to: tmp, options: [.atomic])
            _ = try fm.replaceItemAt(fileURL, withItemAt: tmp)
            lock.lock(); lastSaveBytes = data.count; lock.unlock()
            return true
        } catch {
            try? fm.removeItem(atPath: tmp.path)
            // 目标不存在时 replaceItemAt 会失败，退回 rename。
            if !fm.fileExists(atPath: fileURL.path) {
                do {
                    try fm.moveItem(at: tmp, to: fileURL)
                    lock.lock(); lastSaveBytes = data.count; lock.unlock()
                    return true
                } catch {
                    return false
                }
            }
            return false
        }
    }

    private static func serialize(_ file: IndexFile) -> Data? {
        var out = Data()
        out.reserveCapacity(headerSize + file.records.count * recordSize
                            + file.hashes.count * 12 + file.arena.count)
        let pairs = computeHashTable(file)
        let hashCount = pairs.hashes.count
        // 记录区
        var recordsData = Data()
        recordsData.reserveCapacity(file.records.count * recordSize)
        for r in file.records {
            recordsData.appendLE(r.parent)
            recordsData.appendLE(r.nameOffset)
            recordsData.appendLE(r.fileCount)
            recordsData.appendLE(r.childCount)
            recordsData.appendLE(r.allocBytes)
            recordsData.appendLEDouble(r.mtime)
            recordsData.appendLEDouble(r.maxDescendantMtime)
            recordsData.appendLE(r.pathHash)
            recordsData.appendLE(r.flags)
            recordsData.appendLE(r.reserved)
            recordsData.appendLE(r.generation)
        }
        // hash 表
        var hashData = Data()
        hashData.reserveCapacity(hashCount * 12)
        for i in 0..<hashCount {
            hashData.appendLE(pairs.hashes[i])
            hashData.appendLE(pairs.indices[i])
        }
        let payload = recordsData + hashData + file.arena
        let checksum = fnv1a(payload)
        // 头
        var header = Data()
        header.append(contentsOf: magic)
        header.appendLE(version)
        header.appendLE(UInt32(recordSize))
        header.appendLE(UInt32(file.records.count))
        header.appendLE(UInt32(file.truncated ? 1 : 0))
        header.appendLEDouble(file.builtAt)
        header.appendLE(file.volumeDevice)
        header.appendLE(UInt32(0))
        header.appendLE(UInt64(file.arena.count))
        header.appendLE(UInt32(hashCount))
        header.appendLE(UInt32(0))
        header.appendLE(checksum)
        while header.count < headerSize { header.append(0) }
        out.append(header)
        out.append(payload)
        return out
    }

    private static func parse(_ data: Data) -> IndexFile? {
        guard data.count >= headerSize else { return nil }
        let magicBytes = [UInt8](data[0..<8])
        guard magicBytes == magic else { return nil }
        guard readU32(data, 8) == version else { return nil }
        guard readU32(data, 12) == UInt32(recordSize) else { return nil }
        let count = Int(readU32(data, 16))
        let flags = readU32(data, 20)
        let builtAt = readDouble(data, 24)
        let volumeDevice = readU32(data, 32)
        let arenaBytes = Int(readU64(data, 40))
        let hashCount = Int(readU32(data, 48))
        let checksum = readU64(data, 56)
        guard count >= 1, hashCount == count else { return nil }
        let expected = headerSize + count * recordSize + hashCount * 12 + arenaBytes
        guard data.count == expected else { return nil }
        guard fnv1a(data, from: headerSize) == checksum else { return nil }

        var records: [Record] = []
        records.reserveCapacity(count)
        var off = headerSize
        for _ in 0..<count {
            records.append(Record(parent: readU32(data, off),
                                  nameOffset: readU32(data, off + 4),
                                  fileCount: readU32(data, off + 8),
                                  childCount: readU32(data, off + 12),
                                  allocBytes: readU64(data, off + 16),
                                  mtime: readDouble(data, off + 24),
                                  maxDescendantMtime: readDouble(data, off + 32),
                                  pathHash: readU64(data, off + 40),
                                  flags: readU16(data, off + 48),
                                  reserved: readU16(data, off + 50),
                                  generation: readU32(data, off + 52)))
            off += recordSize
        }
        var hashes: [UInt64] = []
        var indices: [UInt32] = []
        hashes.reserveCapacity(hashCount)
        indices.reserveCapacity(hashCount)
        for _ in 0..<hashCount {
            hashes.append(readU64(data, off))
            indices.append(readU32(data, off + 8))
            off += 12
        }
        let arena = data.subdata(in: off..<data.count)

        var file = IndexFile(records: records, arena: arena, hashes: hashes, hashIndices: indices,
                             builtAt: builtAt, volumeDevice: volumeDevice,
                             truncated: flags & 1 != 0, rootPath: "")
        guard let root = path(of: 0, in: file) else { return nil }
        file.rootPath = root
        return file
    }

    // MARK: - 路径 / hash

    private static func fnv1a(_ data: Data) -> UInt64 {
        fnv1a(data, from: 0)
    }

    private static func fnv1a(_ data: Data, from offset: Int) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        data.withUnsafeBytes { raw in
            guard offset < raw.count else { return }
            for i in offset..<raw.count {
                hash ^= UInt64(raw[i])
                hash = hash &* 0x100000001b3
            }
        }
        return hash
    }

    /// 归还 malloc 里已 free 的页（构建/加载/重算后调用），
    /// 让「一次性工作」的峰值内存不跟着进程常驻。
    static func relieveMemory() {
        _ = malloc_zone_pressure_relief(nil, 0)
    }

    private static func fnv1a(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    private static func path(of index: Int, in file: IndexFile) -> String? {
        guard index >= 0, index < file.records.count else { return nil }
        var components: [String] = []
        var cursor = index
        var guardCount = 0
        while guardCount < 4096 {
            guard cursor >= 0, cursor < file.records.count else { return nil }
            let r = file.records[cursor]
            guard let name = name(at: Int(r.nameOffset), in: file.arena) else { return nil }
            components.append(name)
            if r.parent == UInt32.max { break }
            cursor = Int(r.parent)
            guardCount += 1
        }
        guard let first = components.last else { return nil }
        if first == "/" { return "/" }
        var full = first
        for component in components.dropLast().reversed() {
            full += full.hasSuffix("/") ? component : "/" + component
        }
        return full
    }

    private static func name(at offset: Int, in arena: Data) -> String? {
        guard offset >= 0, offset < arena.count else { return nil }
        var end = offset
        while end < arena.count, arena[end] != 0 { end += 1 }
        guard end > offset else { return "" }
        return String(data: arena.subdata(in: offset..<end), encoding: .utf8)
    }

    private static func recordIndex(for path: String, in file: IndexFile) -> Int? {
        let hash = fnv1a(path)
        var lo = 0
        var hi = file.hashes.count - 1
        var found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let value = file.hashes[mid]
            if value < hash { lo = mid + 1 }
            else if value > hash { hi = mid - 1 }
            else { found = mid; break }
        }
        guard found >= 0 else { return nil }
        var start = found
        while start > 0, file.hashes[start - 1] == hash { start -= 1 }
        var best: Int? = nil
        var i = start
        while i < file.hashes.count, file.hashes[i] == hash {
            let idx = Int(file.hashIndices[i])
            if idx < file.records.count, file.records[idx].flags & 1 != 0,
               DiskIndex.path(of: idx, in: file) == path {
                if best == nil || idx > best! { best = idx }
            }
            i += 1
        }
        return best
    }

    /// 计算 (pathHash, recordIndex) 并排序（serialize 与 rebuild 共用）。
    private static func computeHashTable(_ file: IndexFile) -> (hashes: [UInt64], indices: [UInt32]) {
        var pairs: [(UInt64, UInt32)] = []
        pairs.reserveCapacity(file.records.count)
        for idx in 0..<file.records.count where file.records[idx].flags & 1 != 0 {
            pairs.append((file.records[idx].pathHash, UInt32(idx)))
        }
        pairs.sort { a, b in a.0 == b.0 ? a.1 < b.1 : a.0 < b.0 }
        return (pairs.map { $0.0 }, pairs.map { $0.1 })
    }

    // MARK: - 构建收集

    private static func collect(root: String,
                                limit: Int,
                                isCancelled: () -> Bool,
                                onProgress: (Int, Int) -> Void) -> BuildStats {
        let url = URL(fileURLWithPath: root)
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey,
                                      .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
                                      .fileResourceIdentifierKey, .linkCountKey,
                                      .contentModificationDateKey]
        let rootValues = try? url.resourceValues(forKeys: Set(keys))
        let rootDepth = depth(root)
        let rootDir = DirAgg(parent: "", depth: rootDepth,
                             mtime: rootValues?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        var dirs: [String: DirAgg] = [root: rootDir]
        var seenInodes = Set<String>()
        var fileCount = 0
        var totalBytes: Int64 = 0
        var scanned = 0
        var truncated = false

        guard let enumerator = fm.enumerator(at: url,
                                             includingPropertiesForKeys: keys,
                                             options: [],
                                             errorHandler: { _, _ in true }) else {
            return BuildStats(dirs: dirs, truncated: true, scanned: 0, files: 0, bytes: 0)
        }
        let loopStart = Date()
        while let item = enumerator.nextObject() as? URL {
            scanned += 1
            if scanned % 2048 == 0 {
                if isCancelled() { break }
                onProgress(scanned, fileCount)
            }
            if fileCount >= limit { truncated = true; break }
            let values = try? item.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true {
                // 只跳过条目本身；不要 skipDescendants（macOS 27 上对 symlink 调用会吞掉同级）。
                continue
            }
            let isDir = values?.isDirectory ?? false
            let path = item.path
            let parent = parentPath(of: path)
            if isDir {
                if let agg = dirs[path] {
                    agg.mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? agg.mtime
                    agg.maxMtime = agg.mtime
                } else {
                    let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
                    dirs[path] = DirAgg(parent: parent, depth: depth(path), mtime: mtime)
                    dirs[parent]?.childDirs += 1
                }
                continue
            }
            let size = Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
            if let linkCount = values?.linkCount, linkCount > 1,
               let inode = values?.fileResourceIdentifier {
                let key = String(describing: inode)
                if seenInodes.contains(key) { continue }
                seenInodes.insert(key)
            }
            fileCount += 1
            totalBytes += size
            if let parentAgg = dirs[parent] {
                parentAgg.directBytes += size
                parentAgg.directFiles += 1
            } else {
                let fallback = DirAgg(parent: parentPath(of: parent), depth: depth(parent), mtime: 0)
                fallback.directBytes = size
                fallback.directFiles = 1
                dirs[parent] = fallback
            }
        }
        let loopMs = Int(Date().timeIntervalSince(loopStart) * 1000)
        if isCancelled() {
            return BuildStats(dirs: dirs, truncated: true, scanned: scanned, files: fileCount,
                              bytes: totalBytes, loopMs: loopMs)
        }
        // 自底向上汇总：先初始化每目录自身值，再按深度降序把子树加到父目录。
        for agg in dirs.values {
            agg.bytes = agg.directBytes
            agg.files = agg.directFiles
            agg.maxMtime = agg.mtime
        }
        let sortStart = Date()
        var ordered: [(path: String, depth: Int)] = []
        ordered.reserveCapacity(dirs.count)
        for (path, agg) in dirs where path != root {
            ordered.append((path, agg.depth))
        }
        ordered.sort { $0.depth > $1.depth }
        let sortMs = Int(Date().timeIntervalSince(sortStart) * 1000)
        let propagateStart = Date()
        for item in ordered {
            guard let agg = dirs[item.path], let parent = dirs[agg.parent] else { continue }
            parent.bytes += agg.bytes
            parent.files += agg.files
            parent.maxMtime = max(parent.maxMtime, agg.maxMtime)
        }
        let propagateMs = Int(Date().timeIntervalSince(propagateStart) * 1000)
        onProgress(scanned, fileCount)
        return BuildStats(dirs: dirs, truncated: truncated, scanned: scanned,
                          files: fileCount, bytes: totalBytes,
                          loopMs: loopMs, sortMs: sortMs, propagateMs: propagateMs)
    }

    private static func parentPath(of path: String) -> String {
        if let slash = path.lastIndex(of: "/") {
            if slash == path.startIndex { return "/" }
            return String(path[..<slash])
        }
        return ""
    }

    private static func makeIndexFile(from stats: BuildStats, rootPath: String) -> IndexFile? {
        guard let rootAgg = stats.dirs[rootPath] else { return nil }
        var records: [Record] = []
        records.reserveCapacity(stats.dirs.count)
        var arena = Data()
        var indexByPath: [String: UInt32] = [:]
        indexByPath[rootPath] = 0
        // 根记录
        let rootName = rootPath
        records.append(Record(parent: UInt32.max,
                              nameOffset: UInt32(arena.count),
                              fileCount: UInt32(max(0, rootAgg.files)),
                              childCount: UInt32(max(0, rootAgg.childDirs)),
                              allocBytes: UInt64(max(0, rootAgg.bytes)),
                              mtime: rootAgg.mtime,
                              maxDescendantMtime: rootAgg.maxMtime,
                              pathHash: fnv1a(rootPath),
                              flags: 1, reserved: 0, generation: 0))
        arena.append(contentsOf: rootName.utf8)
        arena.append(0)
        // 其余目录按路径稳定排序，父目录先分配 index 之前不允许；改成循环解析：
        // 先分配所有 index，再回填 parent。
        var pending: [(path: String, agg: DirAgg, nameOffset: UInt32)] = []
        for (path, agg) in stats.dirs where path != rootPath {
            pending.append((path, agg, 0))
        }
        pending.sort { $0.path < $1.path }
        for i in 0..<pending.count {
            indexByPath[pending[i].path] = UInt32(i + 1)
        }
        for var item in pending {
            let name = (item.path as NSString).lastPathComponent
            item.nameOffset = UInt32(arena.count)
            arena.append(contentsOf: name.utf8)
            arena.append(0)
            let parentPath = item.agg.parent
            let parentIndex = indexByPath[parentPath] ?? 0
            records.append(Record(parent: parentIndex,
                                  nameOffset: item.nameOffset,
                                  fileCount: UInt32(max(0, item.agg.files)),
                                  childCount: UInt32(max(0, item.agg.childDirs)),
                                  allocBytes: UInt64(max(0, item.agg.bytes)),
                                  mtime: item.agg.mtime,
                                  maxDescendantMtime: item.agg.maxMtime,
                                  pathHash: fnv1a(item.path),
                                  flags: 1, reserved: 0, generation: UInt32(records.count)))
        }
        var file = IndexFile(records: records, arena: arena, hashes: [], hashIndices: [],
                             builtAt: Date().timeIntervalSince1970,
                             volumeDevice: volumeDevice(of: rootPath),
                             truncated: stats.truncated, rootPath: rootPath)
        let pairs = computeHashTable(file)
        file.hashes = pairs.hashes
        file.hashIndices = pairs.indices
        return file
    }

    // MARK: - 小工具

    private static func depth(_ path: String) -> Int {
        path.reduce(0) { $1 == "/" ? $0 + 1 : $0 }
    }

    static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func volumeDevice(of path: String) -> UInt32 {
        var st = stat()
        guard stat(path, &st) == 0 else { return 0 }
        return UInt32(truncatingIfNeeded: st.st_dev)
    }

    private static func readU16(_ d: Data, _ off: Int) -> UInt16 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt16.self) }
    }
    private static func readU32(_ d: Data, _ off: Int) -> UInt32 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt32.self) }
    }
    private static func readU64(_ d: Data, _ off: Int) -> UInt64 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt64.self) }
    }
    private static func readDouble(_ d: Data, _ off: Int) -> Double {
        Double(bitPattern: readU64(d, off))
    }
}

// MARK: - Data 小端写入

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
    mutating func appendLEDouble(_ value: Double) {
        appendLE(value.bitPattern)
    }
}
// MARK: - 自测（OTTER_SELFTEST=disk-index-fixture；只写 /tmp）

extension DiskIndex {
    static func selfTestJSON() -> String {
        let fm = FileManager.default
        let base = "/tmp/otter-disk-index-fixture"
        let root = base + "/root"
        let indexURL = URL(fileURLWithPath: base + "/index.bin")
        try? fm.removeItem(atPath: base)
        try? fm.createDirectory(atPath: root + "/Alpha/sub", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/Beta", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/Empty", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/a.bin", contents: Data(count: 300_000))
        fm.createFile(atPath: root + "/Alpha/sub/b.bin", contents: Data(count: 200_000))
        fm.createFile(atPath: root + "/Alpha/c.bin", contents: Data(count: 100_000))
        fm.createFile(atPath: root + "/Beta/d.bin", contents: Data(count: 100_000))
        try? fm.linkItem(atPath: root + "/a.bin", toPath: root + "/link.bin")
        try? fm.createSymbolicLink(atPath: root + "/syslink", withDestinationPath: "/System")
        defer { try? fm.removeItem(atPath: base) }

        func json(_ object: [String: Any]) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else {
                return "{\"mode\":\"disk-index-fixture\",\"ok\":false,\"error\":\"JSON 序列化失败\"}"
            }
            return text
        }
        func ms(_ body: () -> Void) -> Int {
            let start = Date()
            body()
            return Int(Date().timeIntervalSince(start) * 1000)
        }

        // 现有 walk 口径（作为 du 对照基准）。
        let walkStart = Date()
        let walk = DiskViewModel.walk(url: URL(fileURLWithPath: root), limit: 1_000_000,
                                      isCancelled: { false }, onProgress: { _, _ in })
        let walkMs = Int(Date().timeIntervalSince(walkStart) * 1000)
        let canonicalRoot = canonical(root)

        let index2 = DiskIndex(fileURL: indexURL, rootPath: canonicalRoot)
        let buildStart = Date()
        let built2 = index2.buildSynchronously(limit: 400_000, isCancelled: { false }, onProgress: { _, _ in })
        let buildMs = Int(Date().timeIntervalSince(buildStart) * 1000)
        let rootNode = index2.node(for: canonicalRoot)
        let fileBytes = index2.fileSizeBytes
        let recordCount = index2.recordCount

        var rootListing: DiskIndexListing?
        let firstRootMs = ms { rootListing = index2.listing(for: canonicalRoot, limit: 400_000,
                                                            isCancelled: { false }) }
        let alphaWalk = DiskViewModel.walk(url: URL(fileURLWithPath: root + "/Alpha"), limit: 1_000_000,
                                           isCancelled: { false }, onProgress: { _, _ in })
        var alphaListing: DiskIndexListing?
        let alphaMs = ms { alphaListing = index2.listing(for: canonicalRoot + "/Alpha", limit: 400_000,
                                                         isCancelled: { false }) }

        // 二次下钻 p95（fixture 小，命中路径应远低于 100ms）。
        var timings: [Int] = [firstRootMs]
        for _ in 0..<9 {
            let t = ms { _ = index2.listing(for: canonicalRoot, limit: 400_000, isCancelled: { false }) }
            timings.append(t)
        }
        timings.sort()
        let p95 = timings[min(timings.count - 1, Int(Double(timings.count) * 0.95))]

        // 持久化：新实例加载后结果一致。
        let reloaded = DiskIndex(fileURL: indexURL, rootPath: canonicalRoot)
        let loaded = reloaded.load()
        let reloadNode = reloaded.node(for: canonicalRoot)
        var reloadAlpha: DiskIndexListing?
        let reloadAlphaMs = ms { reloadAlpha = reloaded.listing(for: canonicalRoot + "/Alpha",
                                                                limit: 400_000, isCancelled: { false }) }

        // 目录条目增删（mtime 变化）→ dirty → 惰性重算 → 回写。
        fm.createFile(atPath: root + "/Alpha/new.bin", contents: Data(count: 50_000))
        var repairedRoot: DiskIndexListing?
        _ = ms { repairedRoot = reloaded.listing(for: canonicalRoot, limit: 400_000, isCancelled: { false }) }
        let alphaAfter = reloaded.node(for: canonicalRoot + "/Alpha")
        let alphaWalkAfter = DiskViewModel.walk(url: URL(fileURLWithPath: root + "/Alpha"), limit: 1_000_000,
                                                isCancelled: { false }, onProgress: { _, _ in })

        // 文件原地改写（目录 mtime 不变）→ 诚实边界：索引滞后，不重算。
        let betaWalkBefore = DiskViewModel.walk(url: URL(fileURLWithPath: root + "/Beta"), limit: 1_000_000,
                                                isCancelled: { false }, onProgress: { _, _ in })
        if let fh = FileHandle(forWritingAtPath: root + "/Beta/d.bin") {
            fh.seekToEndOfFile()
            fh.write(Data(count: 100_000))
            fh.closeFile()
        }
        var lagRoot: DiskIndexListing?
        _ = ms { lagRoot = reloaded.listing(for: canonicalRoot, limit: 400_000, isCancelled: { false }) }
        let betaAfter = reloaded.node(for: canonicalRoot + "/Beta")
        let betaWalkAfter = DiskViewModel.walk(url: URL(fileURLWithPath: root + "/Beta"), limit: 1_000_000,
                                               isCancelled: { false }, onProgress: { _, _ in })

        // 本层「直接文件」增删（不涉及子目录 mtime）也必须回写：
        // 枚举当前层时已经看到新文件，聚合值要更新并落盘。
        fm.createFile(atPath: root + "/Beta/e.bin", contents: Data(count: 50_000))
        var betaDirectListing: DiskIndexListing?
        _ = ms { betaDirectListing = reloaded.listing(for: canonicalRoot + "/Beta",
                                                       limit: 400_000, isCancelled: { false }) }
        let betaDirectWalk = DiskViewModel.walk(url: URL(fileURLWithPath: root + "/Beta"),
                                                limit: 1_000_000, isCancelled: { false },
                                                onProgress: { _, _ in })
        let directFileParity = betaDirectListing?.totalBytes == betaDirectWalk.totalBytes
        let reloadedDirect = DiskIndex(fileURL: indexURL, rootPath: canonicalRoot)
        let directFilePersisted = reloadedDirect.load()
            && reloadedDirect.node(for: canonicalRoot + "/Beta")?.bytes == betaDirectWalk.totalBytes

        // 回写落盘：再次从磁盘加载仍然看到新增文件。
        let reloaded2 = DiskIndex(fileURL: indexURL, rootPath: canonicalRoot)
        let loaded2 = reloaded2.load()
        var alphaReload2: DiskIndexListing?
        _ = ms { alphaReload2 = reloaded2.listing(for: canonicalRoot + "/Alpha",
                                                   limit: 400_000, isCancelled: { false }) }

        // 损坏 → 静默重建，不报错打扰用户；版本不符同样拒绝加载。
        let corruptURL = URL(fileURLWithPath: base + "/corrupt.bin")
        try? fm.copyItem(at: indexURL, to: corruptURL)
        if let fh = FileHandle(forWritingAtPath: corruptURL.path) {
            fh.seek(toFileOffset: 200)
            fh.write(Data([0xEF, 0xBE, 0xAD, 0xDE]))
            fh.closeFile()
        }
        let corrupt = DiskIndex(fileURL: corruptURL, rootPath: canonicalRoot)
        let corruptRejected = corrupt.load() == false
        var rebuiltFromCorrupt = false
        if corruptRejected {
            rebuiltFromCorrupt = corrupt.buildSynchronously(limit: 400_000,
                                                            isCancelled: { false },
                                                            onProgress: { _, _ in })
        }
        let corruptRecovered = corrupt.load() && corrupt.node(for: canonicalRoot) != nil

        let versionURL = URL(fileURLWithPath: base + "/version.bin")
        try? fm.copyItem(at: indexURL, to: versionURL)
        if let fh = FileHandle(forWritingAtPath: versionURL.path) {
            fh.seek(toFileOffset: 8)
            fh.write(Data([0x63, 0x00, 0x00, 0x00]))
            fh.closeFile()
        }
        let versionMismatchRejected = DiskIndex(fileURL: versionURL, rootPath: canonicalRoot).load() == false

        // 换卷：同名根路径但卷 st_dev 变了 → 必须拒绝并从零重建。
        let volumeURL = URL(fileURLWithPath: base + "/volume.bin")
        try? fm.copyItem(at: indexURL, to: volumeURL)
        if let fh = FileHandle(forWritingAtPath: volumeURL.path) {
            fh.seek(toFileOffset: 32)
            fh.write(Data([0xEF, 0xBE, 0xAD, 0xDE]))
            fh.closeFile()
        }
        let wrongVolumeRejected = DiskIndex(fileURL: volumeURL, rootPath: canonicalRoot).load() == false
        let wrongRootRejected = DiskIndex(fileURL: indexURL, rootPath: "/Volumes/otter-not-a-volume").load() == false

        let tmpLeftovers = (try? fm.contentsOfDirectory(atPath: base))?.filter { $0.contains(".tmp-") } ?? []
        let recordSizeOK = recordSize == 56 && headerSize == 128
        let sizeOK = fileBytes >= headerSize + recordCount * recordSize
        let ttlStale = reloaded.needsRevalidate(now: Date().addingTimeInterval(25 * 3600))

        let duParity = rootNode != nil && walk.totalBytes == rootNode!.bytes
            && walk.totalFiles == rootNode!.files
        let rootListParity = rootListing?.totalBytes == walk.totalBytes
            && rootListing?.totalFiles == walk.totalFiles
        let alphaParity = alphaListing?.totalBytes == alphaWalk.totalBytes
            && alphaListing?.totalFiles == alphaWalk.totalFiles
        let alphaAfterParity = alphaAfter?.bytes == alphaWalkAfter.totalBytes
            && alphaReload2?.totalBytes == alphaWalkAfter.totalBytes
        let dirtyDetected = (repairedRoot?.repaired ?? 0) >= 1
        // 索引停在改写前的值，而重扫已看到增长：这才是「原地改写会滞后」的诚实边界。
        let inPlaceLagHonest = betaAfter?.bytes == betaWalkBefore.totalBytes
            && betaWalkAfter.totalBytes > betaWalkBefore.totalBytes
            && (lagRoot?.repaired ?? 0) == 0

        let ok = built2 && loaded && duParity && rootListParity && alphaParity
            && alphaAfterParity && dirtyDetected && inPlaceLagHonest && loaded2
            && corruptRejected && rebuiltFromCorrupt && corruptRecovered
            && versionMismatchRejected && wrongVolumeRejected && wrongRootRejected
            && tmpLeftovers.isEmpty && recordSizeOK && sizeOK && ttlStale
            && directFileParity && directFilePersisted
            && p95 <= 100

        return json([
            "mode": "disk-index-fixture",
            "ok": ok,
            "buildMs": buildMs,
            "walkMs": walkMs,
            "recordSize": recordSize,
            "headerSize": headerSize,
            "recordCount": recordCount,
            "fileBytes": fileBytes,
            "rootBytes": rootNode?.bytes ?? -1,
            "walkBytes": walk.totalBytes,
            "rootFiles": rootNode?.files ?? -1,
            "walkFiles": walk.totalFiles,
            "duParity": duParity,
            "rootListParity": rootListParity,
            "rootListEntries": rootListing?.entries.count ?? -1,
            "rootListBytes": rootListing?.totalBytes ?? -1,
            "alphaListBytes": alphaListing?.totalBytes ?? -1,
            "alphaListEntries": alphaListing?.entries.count ?? -1,
            "alphaParity": alphaParity,
            "drillMs": firstRootMs,
            "alphaMs": alphaMs,
            "p95Ms": p95,
            "reloadAlphaMs": reloadAlphaMs,
            "loaded": loaded,
            "reloadParity": reloadNode?.bytes == walk.totalBytes && reloadAlpha?.totalBytes == alphaWalk.totalBytes,
            "loaded2": loaded2,
            "dirtyDetected": dirtyDetected,
            "repaired": repairedRoot?.repaired ?? -1,
            "alphaAfterBytes": alphaAfter?.bytes ?? -1,
            "alphaWalkAfterBytes": alphaWalkAfter.totalBytes,
            "alphaAfterParity": alphaAfterParity,
            "inPlaceLagHonest": inPlaceLagHonest,
            "betaBytes": betaAfter?.bytes ?? -1,
            "betaWalkBeforeBytes": betaWalkBefore.totalBytes,
            "betaWalkAfterBytes": betaWalkAfter.totalBytes,
            "lagRepaired": lagRoot?.repaired ?? -1,
            "directFileParity": directFileParity,
            "directFilePersisted": directFilePersisted,
            "betaDirectBytes": betaDirectListing?.totalBytes ?? -1,
            "betaDirectWalkBytes": betaDirectWalk.totalBytes,
            "corruptRejected": corruptRejected,
            "rebuiltFromCorrupt": rebuiltFromCorrupt,
            "corruptRecovered": corruptRecovered,
            "versionMismatchRejected": versionMismatchRejected,
            "wrongVolumeRejected": wrongVolumeRejected,
            "wrongRootRejected": wrongRootRejected,
            "tmpLeftovers": tmpLeftovers.count,
            "recordSizeOK": recordSizeOK,
            "sizeOK": sizeOK,
            "ttlStale": ttlStale,
            "truncated": index2.truncated,
            "hitCount": index2.hits,
            "missCount": index2.misses,
            "repairCount": index2.repairs,
        ])
    }
}
