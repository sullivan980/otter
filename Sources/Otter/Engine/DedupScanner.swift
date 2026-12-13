import Foundation
import Darwin
import CommonCrypto

// MARK: - 重复大文件：按需三级漏斗（P6）
//
// 旧版重复文件功能因为「全量 SHA256 太重」被砍。这里用三级漏斗把重活推迟到
// 真正需要时，并保证数学性质：
//
//   S1 大小分组：只收「逻辑大小 > minFileSize」的普通文件，用 HashMap 按**精确
//      字节数**分组。内容相等 ⇒ 大小相等，因此同内容文件必落在同一组：
//      构造性零假阴。只 stat，不读内容。（阈值见 minFileSize：默认 1MB 是为了
//      40GB / ~6k 文件的量级；如果候选爆炸（例如 home 里大量 1–100MB 小包），
//      把阈值调到 100MB 即可无损降级，S2/S3 的 IO 随之线性下降。）
//
//   S2 首尾指纹：大小冲突组内（≥2 个不同 inode）只读首 4KB + 尾 4KB，拼起来算
//      SHA256 截断 16B 指纹（CommonCrypto，零第三方依赖）。不足 8KB 的文件全量
//      作指纹。相等内容 ⇒ 首尾字节相等 ⇒ 指纹相等，仍然零假阴（截断碰撞概率
//      2^-128，可忽略）。
//
//   S3 全文件确认：S2 幸存组（≥2 个不同 inode）整文件 SHA256（256KB 分块流式），
//      按完整摘要重新分组，假阳性归零。
//
// 可回收字节口径：
//   · 逻辑大小只用于「判等」；落盘回收按 allocatedSize（totalFileAllocatedSize
//     优先）算，稀疏文件/APFS 压缩文件不会被高估；
//   · 硬链接（同一 fileResourceIdentifier）只算一次；组内非保留 inode 的
//     representative 行记 allocated，其余路径记 0（「0 额外占用」）。只有组内
//     覆盖了该 inode 的全部 linkCount 时才算可回收（链接可能落在扫描根之外）；
//   · iCloud 未下载（isUbiquitousItem 且 downloadingStatus 为 nil/notDownloaded）
//     的占位文件跳过并计数，绝不触发下载；
//   · 权限/读失败走 errorHandler，跳过并计数，不中断整次扫描；
//   · 全程可取消（generation 由调用方持有），进度回调给出阶段/已扫文件数/已读字节。
//
// 纯按需：本文件没有任何定时器/后台常驻任务；扫描状态由 UI 的 DedupViewModel
// 持有，离开磁盘分区即释放（见 DiskViewModel.leaveSection）。

// MARK: - 数据模型

struct DedupFile: Identifiable, Equatable {
    var id: String { path }
    let path: String
    /// 逻辑字节数（判等口径）。
    let size: Int64
    /// 磁盘分配字节数（可回收口径）。
    let allocated: Int64
    let mtime: Date
    let inodeKey: String
    /// 同一 inode 的第 2..N 条路径（硬链接副本）。
    let hardlinkReplica: Bool
    /// 该 inode 的硬链接总数（来自 linkCount；处置后 UI 会按实际删掉的路径数递减）。
    var linkCount: Int
    /// 该行在组内「可回收」的字节数：非保留 inode 的 representative 记 allocated，
    /// 硬链接副本/保留 inode 记 0。
    var extraBytes: Int64 = 0
}

struct DedupGroup: Identifiable, Equatable {
    var id: String { digestKey }
    let digestKey: String
    let size: Int64
    let files: [DedupFile]
    /// 推荐保留：mtime 最新（并列时按路径字典序，保证确定性）。
    let keepPath: String
    /// 组内除保留 inode 外、且组内覆盖了全部 linkCount 的 inode 分配字节和。
    let reclaimable: Int64
    let distinctInodes: Int

    /// 由一组已确认同内容的路径重建分组（扫描与 UI 删除后复用同一套数学）。
    static func make(digestKey: String, size: Int64, files input: [DedupFile]) -> DedupGroup? {
        guard input.count >= 2 else { return nil }
        let files = input.sorted { a, b in
            if a.mtime != b.mtime { return a.mtime > b.mtime }
            return a.path < b.path
        }
        guard let keep = files.first else { return nil }

        var pathsPerInode: [String: Int] = [:]
        for file in files { pathsPerInode[file.inodeKey, default: 0] += 1 }
        guard pathsPerInode.count >= 2 else { return nil }

        var extraByPath: [String: Int64] = [:]
        var emittedInodes = Set<String>()
        var reclaimable: Int64 = 0
        for file in files where file.inodeKey != keep.inodeKey {
            guard !emittedInodes.contains(file.inodeKey) else { continue }
            // 组内路径数 < linkCount：扫描根之外还有硬链接，删光本组也回收不了空间。
            guard (pathsPerInode[file.inodeKey] ?? 0) >= file.linkCount else { continue }
            // 记账落在「首次枚举到的本体」上；其余硬链接副本一律 0 额外占用。
            let representative = files.first {
                $0.inodeKey == file.inodeKey && !$0.hardlinkReplica
            } ?? file
            extraByPath[representative.path] = representative.allocated
            reclaimable += representative.allocated
            emittedInodes.insert(file.inodeKey)
        }
        guard reclaimable > 0 else { return nil }

        let rows = files.map { file -> DedupFile in
            var copy = file
            copy.extraBytes = extraByPath[file.path] ?? 0
            return copy
        }
        return DedupGroup(digestKey: digestKey,
                          size: size,
                          files: rows,
                          keepPath: keep.path,
                          reclaimable: reclaimable,
                          distinctInodes: pathsPerInode.count)
    }
}

/// UI 勾选数学：默认勾选「除推荐保留外的所有路径」；实际可回收量按 inode 计算
/// （同一 inode 的全部路径都被选中且组内覆盖 linkCount 才回收一次）。
enum DedupSelection {
    static func recommended(groups: [DedupGroup]) -> Set<String> {
        var out = Set<String>()
        for group in groups {
            for file in group.files where file.path != group.keepPath {
                out.insert(file.path)
            }
        }
        return out
    }

    static func reclaimable(groups: [DedupGroup], selected: Set<String>) -> Int64 {
        var total: Int64 = 0
        for group in groups {
            var perInode: [String: (selected: Int, total: Int, link: Int, allocated: Int64)] = [:]
            for file in group.files {
                var slot = perInode[file.inodeKey] ?? (0, 0, file.linkCount, file.allocated)
                slot.total += 1
                slot.link = max(slot.link, file.linkCount)
                if selected.contains(file.path) { slot.selected += 1 }
                perInode[file.inodeKey] = slot
            }
            for (_, slot) in perInode where slot.selected > 0
                && slot.selected == slot.total && slot.total >= slot.link {
                total += slot.allocated
            }
        }
        return total
    }
}

struct DedupProgress: Equatable {
    enum Stage: String {
        case enumerating
        case fingerprint
        case verifying
        case done
    }

    var stage: Stage = .enumerating
    /// 已枚举的普通文件数。
    var scannedFiles: Int = 0
    /// S2 + S3 实际读出的字节数。
    var readBytes: Int64 = 0
    var candidateFiles: Int = 0
    var stageDone: Int = 0
    var stageTotal: Int = 0
    var currentPath: String = ""
}

struct DedupStats: Equatable {
    var scannedFiles = 0
    var scannedBytes: Int64 = 0
    var candidateFiles = 0
    var uniqueCandidates = 0
    var skippedSmall = 0
    var skippedUbiquitous = 0
    var skippedUnreadable = 0
    var hardlinkReplicas = 0
    var sizeGroups = 0
    var sizeConflictFiles = 0
    var s2Files = 0
    var s2BytesRead: Int64 = 0
    var s2Subgroups = 0
    var s3Files = 0
    var s3BytesRead: Int64 = 0
    var s3Splits = 0
    var duplicateGroups = 0
    var duplicateFiles = 0
    var reclaimableBytes: Int64 = 0
    var elapsedMs = 0
    var timedOut = false
}

struct DedupScanResult {
    var groups: [DedupGroup] = []
    var stats = DedupStats()
    var cancelled = false
    var error: String?
}

// MARK: - 扫描器

enum DedupScanner {
    /// S1 阈值：只收大于 1MB 的文件。按需 + 只读，常驻零增量。
    /// 降级路径：把这里改成 100 * 1024 * 1024（或通过 UI/环境覆盖）即可把
    /// S2/S3 的候选量压到 1/100，代价是漏掉 1–100MB 的重复组。
    static let minFileSize: Int64 = 1 * 1024 * 1024

    /// S2 读首/尾各 4KB。
    static let fingerprintBytes = 4 * 1024
    /// S2 指纹截断到 16B（128-bit）。
    static let fingerprintDigestBytes = 16
    /// S3 分块大小。
    static let chunkBytes = 256 * 1024

    // MARK: 入口

    /// 同步扫描（调用方放在后台队列）。`deadline` 用于真实 home 实测时防止跑穿；
    /// 到点后与用户取消同路径退出，返回已确认的部分结果。
    static func scan(root: String,
                     minSize: Int64 = minFileSize,
                     deadline: Date? = nil,
                     isCancelled: @escaping () -> Bool,
                     onProgress: @escaping (DedupProgress) -> Void) -> DedupScanResult {
        let started = Date()
        var result = DedupScanResult()
        let fm = FileManager.default
        let rootPath = canonicalPath(root)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootPath, isDirectory: &isDir), isDir.boolValue else {
            result.error = L("目录不存在或不可读取：\(rootPath)", "Folder missing or unreadable: \(rootPath)")
            return result
        }

        func expired() -> Bool {
            if isCancelled() { return true }
            if let deadline = deadline, Date() >= deadline {
                result.stats.timedOut = true
                return true
            }
            return false
        }

        // 两段式 stat：枚举时只取 4 个廉价键（10 万级小文件不构造大字典），
        // 过了 1MB 阈值的候选才补取 allocated/mtime/inode 等键。扫描期 footprint
        // 因此与「小文件数量」基本解耦。
        let scanKeys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ]
        let candidateKeys: Set<URLResourceKey> = [
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
            .contentModificationDateKey, .fileResourceIdentifierKey, .linkCountKey,
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
        ]
        var candidates: [DedupFile] = []
        var seenHardlinks = Set<String>()
        var firstError: String?
        var progress = DedupProgress()
        var enumerated = 0
        var scannedLogical: Int64 = 0

        guard let enumerator = fm.enumerator(at: URL(fileURLWithPath: rootPath),
                                             includingPropertiesForKeys: Array(scanKeys),
                                             options: [.skipsPackageDescendants],
                                             errorHandler: { url, error in
            if firstError == nil {
                firstError = L("部分目录不可读：\(url.lastPathComponent)（\(error.localizedDescription)）",
                               "Some folders are unreadable: \(url.lastPathComponent) (\(error.localizedDescription))")
            }
            return true
        }) else {
            result.error = L("无法读取目录：\(rootPath)", "Cannot read folder: \(rootPath)")
            return result
        }

        while let item = enumerator.nextObject() as? URL {
            var stop = false
            // 每个条目一个 autorelease pool：10 万级目录下 URL/资源值对象不会累积成
            // 几十 MB 的 RSS 峰值（扫描期目标 <60MB）。
            autoreleasepool {
                if expired() {
                    stop = true
                    return
                }
                guard let values = try? item.resourceValues(forKeys: scanKeys) else {
                    result.stats.skippedUnreadable += 1
                    return
                }
                if values.isSymbolicLink == true { return }
                if values.isDirectory == true {
                    // 用户废纸篓里的文件不参与「找重复」：把废纸篓本身当作隔离区。
                    if item.lastPathComponent == ".Trash" || item.lastPathComponent == ".Trashes" {
                        enumerator.skipDescendants()
                    }
                    return
                }
                guard values.isRegularFile == true else { return }
                enumerated += 1
                progress.scannedFiles = enumerated
                if enumerated % 512 == 0 {
                    progress.currentPath = item.path
                    onProgress(progress)
                }

                let size = Int64(values.fileSize ?? 0)
                scannedLogical += size
                guard size >= minSize else {
                    result.stats.skippedSmall += 1
                    return
                }
                // 只有候选（>1MB）才补取完整元数据：小文件不构造大字典。
                guard let full = try? item.resourceValues(forKeys: candidateKeys) else {
                    result.stats.skippedUnreadable += 1
                    return
                }

                // iCloud 占位文件：未下载就跳过并计数；绝不为了算指纹触发下载。
                if full.isUbiquitousItem == true {
                    let status = full.ubiquitousItemDownloadingStatus
                    if status == nil || status == .notDownloaded {
                        result.stats.skippedUbiquitous += 1
                        return
                    }
                }

                let allocated = Int64(full.totalFileAllocatedSize
                                      ?? full.fileAllocatedSize
                                      ?? Int(size))
                let mtime = full.contentModificationDate ?? Date.distantPast
                let linkCount = max(1, full.linkCount ?? 1)
                let inodeKey: String
                if let identifier = full.fileResourceIdentifier {
                    inodeKey = String(describing: identifier)
                } else {
                    inodeKey = "path:" + item.path
                }
                var replica = false
                if linkCount > 1 {
                    if seenHardlinks.contains(inodeKey) {
                        replica = true
                        result.stats.hardlinkReplicas += 1
                    } else {
                        seenHardlinks.insert(inodeKey)
                    }
                }
                candidates.append(DedupFile(path: item.path,
                                            size: size,
                                            allocated: allocated,
                                            mtime: mtime,
                                            inodeKey: inodeKey,
                                            hardlinkReplica: replica,
                                            linkCount: linkCount))
                progress.candidateFiles = candidates.count
            }
            if stop {
                result.cancelled = true
                break
            }
        }

        result.stats.scannedFiles = enumerated
        result.stats.scannedBytes = scannedLogical
        result.stats.candidateFiles = candidates.count
        result.stats.uniqueCandidates = Set(candidates.map { $0.inodeKey }).count
        if let firstError = firstError { result.error = firstError }
        if result.cancelled || result.stats.timedOut {
            result.stats.elapsedMs = elapsedMs(since: started)
            progress.stage = .done
            onProgress(progress)
            return result
        }

        // MARK: S1 大小分组
        var sizeBuckets: [Int64: [Int]] = [:]
        for (index, candidate) in candidates.enumerated() {
            sizeBuckets[candidate.size, default: []].append(index)
        }
        var pathsByInode: [String: [Int]] = [:]
        var s2Targets: [Int] = []
        var collisionGroups = 0
        for bucket in sizeBuckets.values {
            var seen = Set<String>()
            var unique: [Int] = []
            for index in bucket {
                let key = candidates[index].inodeKey
                pathsByInode[key, default: []].append(index)
                if seen.insert(key).inserted { unique.append(index) }
            }
            guard unique.count >= 2 else { continue }
            collisionGroups += 1
            result.stats.sizeConflictFiles += bucket.count
            s2Targets.append(contentsOf: unique)
        }
        result.stats.sizeGroups = collisionGroups
        result.stats.s2Files = s2Targets.count

        // MARK: S2 首尾指纹
        progress.stage = .fingerprint
        progress.stageDone = 0
        progress.stageTotal = s2Targets.count
        progress.currentPath = ""
        onProgress(progress)

        var fingerprintBuckets: [String: [Int]] = [:]
        for (offset, index) in s2Targets.enumerated() {
            if expired() { result.cancelled = true; break }
            let candidate = candidates[index]
            guard let fingerprint = fingerprint(path: candidate.path,
                                                size: candidate.size,
                                                isCancelled: { expired() }) else {
                result.stats.skippedUnreadable += 1
                progress.stageDone = offset + 1
                continue
            }
            let bytesRead = candidate.size <= Int64(fingerprintBytes) * 2
                ? candidate.size
                : Int64(fingerprintBytes) * 2
            result.stats.s2BytesRead += bytesRead
            progress.readBytes += bytesRead
            let key = "\(candidate.size):\(fingerprint)"
            fingerprintBuckets[key, default: []].append(index)
            progress.stageDone = offset + 1
            progress.currentPath = candidate.path
            onProgress(progress)
        }
        result.stats.s2Subgroups = fingerprintBuckets.values.filter { $0.count >= 2 }.count
        if result.cancelled || result.stats.timedOut {
            result.stats.elapsedMs = elapsedMs(since: started)
            progress.stage = .done
            onProgress(progress)
            return result
        }

        // MARK: S3 全文件确认
        let s3Targets = fingerprintBuckets.values.filter { $0.count >= 2 }
        var s3Total = 0
        for bucket in s3Targets { s3Total += bucket.count }
        progress.stage = .verifying
        progress.stageDone = 0
        progress.stageTotal = s3Total
        progress.currentPath = ""
        onProgress(progress)

        var groups: [DedupGroup] = []
        var s3Done = 0
        outer: for bucket in s3Targets {
            var digestBuckets: [String: [Int]] = [:]
            for index in bucket {
                if expired() { result.cancelled = true; break outer }
                let candidate = candidates[index]
                var cancelled = false
                let digest = fullDigest(path: candidate.path,
                                        size: candidate.size,
                                        isCancelled: { expired() },
                                        cancelled: &cancelled,
                                        onBytes: { delta in
                    result.stats.s3BytesRead += delta
                    progress.readBytes += delta
                })
                if cancelled {
                    result.cancelled = true
                    break outer
                }
                s3Done += 1
                progress.stageDone = s3Done
                progress.currentPath = candidate.path
                onProgress(progress)
                guard let digest = digest else {
                    result.stats.skippedUnreadable += 1
                    continue
                }
                result.stats.s3Files += 1
                digestBuckets[digest, default: []].append(index)
            }
            if digestBuckets.count > 1 { result.stats.s3Splits += 1 }
            for (digest, representatives) in digestBuckets where representatives.count >= 2 {
                var files: [DedupFile] = []
                var seenPaths = Set<String>()
                for representative in representatives {
                    let inode = candidates[representative].inodeKey
                    for index in pathsByInode[inode] ?? [] {
                        let file = candidates[index]
                        if seenPaths.insert(file.path).inserted { files.append(file) }
                    }
                }
                if let group = DedupGroup.make(digestKey: "\(candidates[representatives[0]].size):\(digest)",
                                               size: candidates[representatives[0]].size,
                                               files: files) {
                    groups.append(group)
                }
            }
        }

        groups.sort {
            if $0.reclaimable != $1.reclaimable { return $0.reclaimable > $1.reclaimable }
            return $0.size > $1.size
        }
        result.groups = groups
        result.stats.duplicateGroups = groups.count
        result.stats.duplicateFiles = groups.reduce(0) { $0 + $1.files.count }
        result.stats.reclaimableBytes = groups.reduce(Int64(0)) { $0 + $1.reclaimable }
        result.stats.elapsedMs = elapsedMs(since: started)
        progress.stage = .done
        onProgress(progress)
        return result
    }

    // MARK: 哈希

    /// S2：首 4KB + 尾 4KB 的 SHA256，截断到 16B；≤8KB 的文件全量。
    static func fingerprint(path: String, size: Int64, isCancelled: () -> Bool) -> String? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if isCancelled() { return nil }

        var context = CC_SHA256_CTX()
        CC_SHA256_Init(&context)
        let headLength = Int(min(size, Int64(fingerprintBytes)))
        var buffer = [UInt8](repeating: 0, count: fingerprintBytes)
        guard readExact(fd: fd, buffer: &buffer, count: headLength, offset: 0) else { return nil }
        buffer.withUnsafeBytes { pointer in
            _ = CC_SHA256_Update(&context, pointer.baseAddress, CC_LONG(headLength))
        }
        if size > Int64(fingerprintBytes) * 2 {
            let tailLength = fingerprintBytes
            guard readExact(fd: fd, buffer: &buffer, count: tailLength, offset: size - Int64(tailLength)) else {
                return nil
            }
            buffer.withUnsafeBytes { pointer in
                _ = CC_SHA256_Update(&context, pointer.baseAddress, CC_LONG(tailLength))
            }
        } else if size > Int64(headLength) {
            // 4KB < size ≤ 8KB：全量作指纹（补读剩余部分）。
            let rest = Int(size) - headLength
            guard readExact(fd: fd, buffer: &buffer, count: rest, offset: Int64(headLength)) else { return nil }
            buffer.withUnsafeBytes { pointer in
                _ = CC_SHA256_Update(&context, pointer.baseAddress, CC_LONG(rest))
            }
        }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &context)
        return digest.prefix(fingerprintDigestBytes).map { String(format: "%02x", $0) }.joined()
    }

    /// S3：整文件 SHA256（256KB 分块，流式，内存占用与文件大小无关）。
    private static func fullDigest(path: String,
                                   size: Int64,
                                   isCancelled: () -> Bool,
                                   cancelled: inout Bool,
                                   onBytes: (Int64) -> Void) -> String? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var context = CC_SHA256_CTX()
        CC_SHA256_Init(&context)
        var buffer = [UInt8](repeating: 0, count: chunkBytes)
        var offset: Int64 = 0
        while offset < size {
            if isCancelled() {
                cancelled = true
                return nil
            }
            let want = Int(min(Int64(chunkBytes), size - offset))
            guard readExact(fd: fd, buffer: &buffer, count: want, offset: offset) else { return nil }
            buffer.withUnsafeBytes { pointer in
                _ = CC_SHA256_Update(&context, pointer.baseAddress, CC_LONG(want))
            }
            offset += Int64(want)
            onBytes(Int64(want))
        }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &context)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// pread 循环：处理 EINTR 与短读。
    private static func readExact(fd: Int32, buffer: inout [UInt8], count: Int, offset: Int64) -> Bool {
        guard count > 0 else { return true }
        var done = 0
        while done < count {
            let n = buffer.withUnsafeMutableBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                return pread(fd, base.advanced(by: done), count - done, offset + Int64(done))
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            done += n
        }
        return true
    }

    // MARK: 工具

    static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func elapsedMs(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    /// 当前进程 RSS（用于自测断言扫描期峰值；不参与业务逻辑）。
    static func residentBytes() -> Int64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size
                                           / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int64(info.resident_size)
    }

    /// 当前进程 phys_footprint（与 verify.sh 的 /tmp/footprint 同口径；
    /// RSS 会把共享框架算进来，footprint 才是「应用自己占了多少」）。
    static func footprintBytes() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size
                                           / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int64(info.phys_footprint)
    }
}

// MARK: - 自测（OTTER_SELFTEST=dedup；只写 /tmp）

extension DedupScanner {
    private static func encode(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"mode\":\"dedup\",\"ok\":false,\"error\":\"JSON 序列化失败\"}"
        }
        return text
    }

    private static func pattern(seed: UInt32, count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        var state = seed &* 2_654_435_761 &+ 1
        for index in 0..<count {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes[index] = UInt8(truncatingIfNeeded: state >> 24)
        }
        return Data(bytes)
    }

    private static func write(path: String, data: Data, repeats: Int = 1) throws {
        FileManager.default.createFile(atPath: path, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        for _ in 0..<repeats { try handle.write(contentsOf: data) }
        try handle.close()
    }

    /// fixture 自检用：取 inode 号，确认硬链接真的共享 inode。
    private static func inode(_ path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? Int
    }

    private static func setMtime(_ path: String, secondsAgo: TimeInterval) {
        try? FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -secondsAgo)],
            ofItemAtPath: path)
    }

    /// fixture：3×100MB 真副本 / 10k 干扰小文件 / 同大小不同内容 / 硬链接 / 稀疏文件。
    /// 所有断言结果走 JSON，由 tests/checks/dedup_check.py 复述。
    static func selfTestJSON() -> String {
        let fm = FileManager.default
        // 每次运行用独立目录：上一轮遗留的 1 万个文件会让 removeItem 又慢又可能中途失败，
        // 残留的 hard/a-link.bin 还会让 linkItem 撞车、断言变成看不懂的 inode 数。
        let root = "/tmp/otter-dedup-fixture-\(ProcessInfo.processInfo.processIdentifier)"
        // 清场仍要确认干净：清不掉就直说，别让后面的断言变成谜语。
        for _ in 0..<3 {
            try? fm.removeItem(atPath: root)
            if !fm.fileExists(atPath: root) { break }
            usleep(150_000)
        }
        if fm.fileExists(atPath: root) {
            return "{\"mode\":\"dedup\",\"ok\":false,\"error\":\"fixture 目录清理失败：\(root)\"}"
        }
        try? fm.createDirectory(atPath: root + "/dup", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/small", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/same", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/hard", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/sparse", withIntermediateDirectories: true)

        let mb = 1024 * 1024
        let setupStart = Date()

        // 1) 3×100MB 真副本：同一 1MB pattern 重复 100 次。
        let dupPattern = pattern(seed: 11, count: mb)
        for index in 1...3 {
            try? write(path: root + "/dup/copy-\(index).bin", data: dupPattern, repeats: 100)
        }
        setMtime(root + "/dup/copy-1.bin", secondsAgo: 300)
        setMtime(root + "/dup/copy-2.bin", secondsAgo: 200)
        setMtime(root + "/dup/copy-3.bin", secondsAgo: 100)

        // 2) 10k 干扰小文件：每个 4KB，全部 < 1MB，S1 必须排除。
        let smallData = pattern(seed: 23, count: 4096)
        for index in 0..<10_000 {
            _ = autoreleasepool {
                fm.createFile(atPath: root + "/small/f\(index).bin", contents: smallData)
            }
        }

        // 3) 1 组同大小不同内容：首 4KB + 尾 4KB 相同，仅中段不同。
        //    S2 指纹必须相同（进入 S3），S3 必须把它们拆开（假阳性=0）。
        let sameHead = pattern(seed: 31, count: 4096)
        let sameTail = pattern(seed: 37, count: 4096)
        let sameMidA = pattern(seed: 41, count: 4096)
        let sameMidB = pattern(seed: 43, count: 4096)
        for (name, mid) in [("a.bin", sameMidA), ("b.bin", sameMidB)] {
            let path = root + "/same/\(name)"
            fm.createFile(atPath: path, contents: Data(count: 2 * mb))
            let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path))
            try? handle?.seek(toOffset: 0)
            try? handle?.write(contentsOf: sameHead)
            try? handle?.seek(toOffset: UInt64(mb))
            try? handle?.write(contentsOf: mid)
            try? handle?.seek(toOffset: UInt64(2 * mb - 4096))
            try? handle?.write(contentsOf: sameTail)
            try? handle?.close()
        }

        // 4) 硬链接：a.bin 与 a-link.bin 同 inode，b.bin 是独立同内容副本。
        //    组内 3 条路径 / 2 个 inode；a-link 必须标 0 额外占用。
        let hardPattern = pattern(seed: 53, count: mb)
        try? write(path: root + "/hard/a.bin", data: hardPattern, repeats: 2)
        try? fm.linkItem(atPath: root + "/hard/a.bin", toPath: root + "/hard/a-link.bin")
        if let a = inode(root + "/hard/a.bin"), let link = inode(root + "/hard/a-link.bin"), a != link {
            return "{\"mode\":\"dedup\",\"ok\":false,\"error\":\"硬链接创建失败：a.bin 与 a-link.bin 落在不同 inode\"}"
        }
        try? write(path: root + "/hard/b.bin", data: hardPattern, repeats: 2)
        setMtime(root + "/hard/b.bin", secondsAgo: 10)
        setMtime(root + "/hard/a.bin", secondsAgo: 200)
        setMtime(root + "/hard/a-link.bin", secondsAgo: 200)

        // 5) 稀疏文件：逻辑 100MB、实际只写 1MB；可回收量必须按 allocated 算。
        let sparsePattern = pattern(seed: 67, count: mb)
        for name in ["x.bin", "y.bin"] {
            let path = root + "/sparse/\(name)"
            fm.createFile(atPath: path, contents: Data())
            let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path))
            try? handle?.truncate(atOffset: UInt64(100 * mb))
            try? handle?.seek(toOffset: 0)
            try? handle?.write(contentsOf: sparsePattern)
            try? handle?.close()
        }
        setMtime(root + "/sparse/x.bin", secondsAgo: 100)
        setMtime(root + "/sparse/y.bin", secondsAgo: 50)

        // 断言 S1 真副本的推荐保留 = mtime 最新者。
        let rssBase = residentBytes()
        let footprintBase = footprintBytes()
        var rssPeak = rssBase
        var footprintPeak = footprintBase
        var progressEvents = 0
        let result = scan(root: root,
                          isCancelled: { false },
                          onProgress: { _ in
            progressEvents += 1
            rssPeak = max(rssPeak, residentBytes())
            footprintPeak = max(footprintPeak, footprintBytes())
        })
        let stats = result.stats
        let setupMs = Int(Date().timeIntervalSince(setupStart) * 1000)

        func group(withSuffix suffix: String) -> DedupGroup? {
            result.groups.first { $0.files.contains { $0.path.hasSuffix(suffix) } }
        }
        func file(in group: DedupGroup?, suffix: String) -> DedupFile? {
            group?.files.first { $0.path.hasSuffix(suffix) }
        }

        let dupGroup = group(withSuffix: "/dup/copy-1.bin")
        let dupCount = dupGroup?.files.count ?? 0
        let dupAllFound = ["/dup/copy-1.bin", "/dup/copy-2.bin", "/dup/copy-3.bin"]
            .allSatisfy { suffix in dupGroup?.files.contains { $0.path.hasSuffix(suffix) } ?? false }
        let keepNewest = (dupGroup?.keepPath.hasSuffix("/dup/copy-3.bin") ?? false)

        let hardGroup = group(withSuffix: "/hard/a.bin")
        let hardA = file(in: hardGroup, suffix: "/hard/a.bin")
        let hardReplica = hardGroup?.files.first { $0.hardlinkReplica }
        let hardPaths = hardGroup?.files.count ?? 0
        let hardInodes = hardGroup?.distinctInodes ?? 0
        let hardlinkExtraZero = hardReplica != nil && hardReplica?.extraBytes == 0
        let hardReclaimable = hardGroup?.reclaimable ?? 0
        // 非保留 inode 的分配字节（组内只需回收一次，哪怕有多条硬链接路径）。
        let hardNonKeptInodeBytes = hardGroup?.files
            .filter { $0.inodeKey != hardGroup?.files.first?.inodeKey }
            .map { $0.allocated }
            .max() ?? 0
        let hardReclaimableOK = hardReclaimable == hardNonKeptInodeBytes && hardReclaimable > 0

        let sparseGroup = group(withSuffix: "/sparse/x.bin")
        let sparseX = file(in: sparseGroup, suffix: "/sparse/x.bin")
        let sparseY = file(in: sparseGroup, suffix: "/sparse/y.bin")
        let sparseLogical = sparseX?.size ?? 0
        let sparseAllocated = sparseX?.allocated ?? 0
        let sparseReclaimable = sparseGroup?.reclaimable ?? 0
        let sparseAllocatedBasis = sparseX != nil && sparseY != nil
            && sparseAllocated > 0 && sparseAllocated < sparseLogical / 10
            && sparseReclaimable == sparseX!.allocated
            && sparseReclaimable < sparseLogical / 10

        let sameA = group(withSuffix: "/same/a.bin")
        let sameB = group(withSuffix: "/same/b.bin")
        let samePairSeparated = sameA == nil && sameB == nil
        let s3SplitExercised = stats.s3Splits >= 1

        let allPaths = result.groups.flatMap { $0.files.map { $0.path } }
        let uniquePaths = Set(allPaths)
        let crossGroupUnique = uniquePaths.count == allPaths.count
        let expectedDupFiles = 8   // 3 + 3（硬链接组 3 路径）+ 2（稀疏组）
        let foundDupFiles = stats.duplicateFiles
        let falseNegative = !(dupAllFound && hardPaths == 3 && sparseGroup != nil)
        let falsePositive = !samePairSeparated
        let noSmallInResults = !allPaths.contains { $0.contains("/small/") }
        let groupCount = result.groups.count
        let unexpectedGroups = groupCount != 3

        // 勾选数学：默认（除保留外全选）回收量 == 组可回收总量；
        // 只选硬链接副本应回收 0；副本 + representative 才回收该 inode 的 allocated。
        let recommended = DedupSelection.recommended(groups: result.groups)
        let recommendedBytes = DedupSelection.reclaimable(groups: result.groups, selected: recommended)
        let selectionDefaultOK = recommendedBytes == stats.reclaimableBytes
        let replicaPath = hardReplica?.path ?? ""
        let replicaSibling = hardGroup?.files.first {
            $0.inodeKey == hardReplica?.inodeKey && $0.path != replicaPath
        }
        let linkOnly = Set([replicaPath])
        let linkOnlyBytes = DedupSelection.reclaimable(groups: result.groups, selected: linkOnly)
        let linkPlusRepresentative = Set([replicaPath, replicaSibling?.path ?? ""])
        let linkPairBytes = DedupSelection.reclaimable(groups: result.groups, selected: linkPlusRepresentative)
        let hardlinkSelectionOK = !replicaPath.isEmpty
            && linkOnlyBytes == 0
            && linkPairBytes == hardNonKeptInodeBytes
            && hardNonKeptInodeBytes > 0

        // 取消：在 S3 分块中途打断，必须很快返回 cancelled 且不产出半份分组。
        let cancelRoot = root + "/cancel"
        try? fm.createDirectory(atPath: cancelRoot, withIntermediateDirectories: true)
        try? write(path: cancelRoot + "/c1.bin", data: pattern(seed: 71, count: mb), repeats: 4)
        try? write(path: cancelRoot + "/c2.bin", data: pattern(seed: 71, count: mb), repeats: 4)
        let cancelStart = Date()
        final class Counter { var value = 0 }
        let counter = Counter()
        let cancelResult = scan(root: cancelRoot,
                                isCancelled: {
            counter.value += 1
            return counter.value > 30
        },
                                onProgress: { _ in })
        let cancelMs = Int(Date().timeIntervalSince(cancelStart) * 1000)
        let cancelHonored = cancelResult.cancelled && cancelMs < 3_000
        // 取消夹具不留在主 fixture 里，避免下一次真实 GUI 扫描多出一组 4MB 副本。
        try? fm.removeItem(atPath: cancelRoot)

        let ok = result.error == nil
            && !result.cancelled
            && stats.candidateFiles >= 10
            && stats.skippedSmall == 10_000
            && stats.hardlinkReplicas >= 1
            && stats.s2Files == 9
            && stats.s2BytesRead == 9 * 8 * 1024
            && stats.s2Subgroups >= 2
            && s3SplitExercised
            && dupAllFound && dupCount == 3 && keepNewest
            && hardPaths == 3 && hardInodes == 2 && hardlinkExtraZero && hardReclaimableOK
            && sparseAllocatedBasis
            && samePairSeparated && noSmallInResults
            && crossGroupUnique && !falseNegative && !falsePositive
            && foundDupFiles == expectedDupFiles
            && !unexpectedGroups
            && selectionDefaultOK && hardlinkSelectionOK
            && cancelHonored
            && footprintPeak <= 60 * 1024 * 1024

        // 收尾：fixture 只服务自测，跑完就删（失败不影响断言结果）。
        try? fm.removeItem(atPath: root)

        return encode([
            "mode": "dedup",
            "ok": ok,
            "error": result.error ?? "",
            "fixtureRoot": root,
            "setupMs": setupMs,
            "elapsedMs": stats.elapsedMs,
            "progressEvents": progressEvents,
            "rssBaseMB": Double(rssBase) / 1_048_576.0,
            "rssPeakMB": Double(rssPeak) / 1_048_576.0,
            "footprintBaseMB": Double(footprintBase) / 1_048_576.0,
            "footprintPeakMB": Double(footprintPeak) / 1_048_576.0,

            "scannedFiles": stats.scannedFiles,
            "scannedLogicalBytes": stats.scannedBytes,
            "candidateFiles": stats.candidateFiles,
            "uniqueCandidates": stats.uniqueCandidates,
            "skippedSmall": stats.skippedSmall,
            "skippedUbiquitous": stats.skippedUbiquitous,
            "skippedUnreadable": stats.skippedUnreadable,
            "hardlinkReplicas": stats.hardlinkReplicas,

            "sizeGroups": stats.sizeGroups,
            "sizeConflictFiles": stats.sizeConflictFiles,
            "s2Files": stats.s2Files,
            "s2BytesRead": stats.s2BytesRead,
            "s2Subgroups": stats.s2Subgroups,
            "s3Files": stats.s3Files,
            "s3BytesRead": stats.s3BytesRead,
            "s3Splits": stats.s3Splits,

            "groupCount": groupCount,
            "duplicateFiles": foundDupFiles,
            "expectedDupFiles": expectedDupFiles,
            "reclaimableBytes": stats.reclaimableBytes,
            "falseNegative": falseNegative,
            "falsePositive": falsePositive,
            "crossGroupUnique": crossGroupUnique,
            "noSmallInResults": noSmallInResults,
            "unexpectedGroups": unexpectedGroups,

            "dupAllFound": dupAllFound,
            "dupCount": dupCount,
            "keepNewest": keepNewest,
            "hardlinkPaths": hardPaths,
            "hardlinkInodes": hardInodes,
            "hardlinkExtraZero": hardlinkExtraZero,
            "hardlinkReclaimable": hardReclaimable,
            "hardlinkFileBytes": hardA?.size ?? 0,
            "hardlinkAllocated": hardA?.allocated ?? 0,
            "sparseLogical": sparseLogical,
            "sparseAllocated": sparseAllocated,
            "sparseReclaimable": sparseReclaimable,
            "sparseAllocatedBasis": sparseAllocatedBasis,
            "samePairSeparated": samePairSeparated,
            "s3SplitExercised": s3SplitExercised,

            "selectionDefaultOK": selectionDefaultOK,
            "recommendedBytes": recommendedBytes,
            "hardlinkSelectionOK": hardlinkSelectionOK,
            "linkOnlyBytes": linkOnlyBytes,
            "linkPairBytes": linkPairBytes,

            "cancelHonored": cancelHonored,
            "cancelMs": cancelMs,
        ])
    }

    /// `OTTER_SELFTEST=dedup-scan`：对指定目录（默认 home）做一次真实按需扫描，
    /// 输出时长 / IO / 候选量 / 命中组 / RSS 峰值。`OTTER_DEDUP_MAX_SECONDS`
    /// 默认 300 秒封顶（到点与取消同路径退出，报告 timedOut=true）。
    static func measureJSON(path: String, maxSeconds: Double) -> String {
        let root = (path as NSString).expandingTildeInPath
        let rssBase = residentBytes()
        let footprintBase = footprintBytes()
        var rssPeak = rssBase
        var footprintPeak = footprintBase
        var lastProgress = DedupProgress()
        let started = Date()
        let result = scan(root: root,
                          deadline: Date().addingTimeInterval(maxSeconds),
                          isCancelled: { false },
                          onProgress: { progress in
            lastProgress = progress
            rssPeak = max(rssPeak, residentBytes())
            footprintPeak = max(footprintPeak, footprintBytes())
        })
        let stats = result.stats
        return encode([
            "mode": "dedup-scan",
            "ok": result.error == nil,
            "path": root,
            "cancelled": result.cancelled,
            "timedOut": stats.timedOut,
            "error": result.error ?? "",
            "elapsedMs": Int(Date().timeIntervalSince(started) * 1000),
            "stage": lastProgress.stage.rawValue,
            "scannedFiles": stats.scannedFiles,
            "scannedLogicalBytes": stats.scannedBytes,
            "candidateFiles": stats.candidateFiles,
            "uniqueCandidates": stats.uniqueCandidates,
            "skippedSmall": stats.skippedSmall,
            "skippedUbiquitous": stats.skippedUbiquitous,
            "skippedUnreadable": stats.skippedUnreadable,
            "hardlinkReplicas": stats.hardlinkReplicas,
            "sizeGroups": stats.sizeGroups,
            "sizeConflictFiles": stats.sizeConflictFiles,
            "s2Files": stats.s2Files,
            "s2BytesRead": stats.s2BytesRead,
            "s2Subgroups": stats.s2Subgroups,
            "s3Files": stats.s3Files,
            "s3BytesRead": stats.s3BytesRead,
            "s3Splits": stats.s3Splits,
            "groupCount": result.groups.count,
            "duplicateFiles": stats.duplicateFiles,
            "reclaimableBytes": stats.reclaimableBytes,
            "rssBaseMB": Double(rssBase) / 1_048_576.0,
            "rssPeakMB": Double(rssPeak) / 1_048_576.0,
            "footprintBaseMB": Double(footprintBase) / 1_048_576.0,
            "footprintPeakMB": Double(footprintPeak) / 1_048_576.0,
            "topGroups": result.groups.prefix(10).map { group -> [String: Any] in
                [
                    "size": group.size,
                    "copies": group.files.count,
                    "reclaimable": group.reclaimable,
                    "keep": group.keepPath,
                ]
            },
        ])
    }
}