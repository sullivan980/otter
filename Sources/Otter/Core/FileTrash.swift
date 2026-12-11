import Foundation

/// 文件体积统计与「移入系统废纸篓」的公共实现（清理路径使用）。
///
/// 清理的普通项走 `FileManager.trashItem`（系统废纸篓，Finder 天然可恢复），
/// 不再维护应用内自建回收站：自建回收站没有恢复入口，等于悬空承诺。
enum FileTrash {
    struct Outcome {
        var moved = 0
        var bytes: Int64 = 0
        var errors: [String] = []
    }

    /// 逐项明细：成功路径（UI 据此把已删除的行摘掉）与逐项失败原因。
    /// 与 UninstallService.trashDetailed 同口径：部分失败不算整体失败。
    struct DetailedOutcome {
        var movedPaths: [String] = []
        var bytes: Int64 = 0
        var failures: [(path: String, reason: String)] = []
    }

    /// 把路径逐个移入系统废纸篓；已不存在的路径直接跳过（不计失败）。
    /// 调用方负责白名单与安全前缀校验。
    static func moveToTrash(_ paths: [String]) -> Outcome {
        let detailed = moveToTrashDetailed(paths)
        return Outcome(moved: detailed.movedPaths.count,
                       bytes: detailed.bytes,
                       errors: detailed.failures.map { "\($0.path)：\($0.reason)" })
    }

    /// 带逐项成败的移入废纸篓（重复大文件结果页用：删掉成功的行，失败原因可见）。
    static func moveToTrashDetailed(_ paths: [String]) -> DetailedOutcome {
        let fm = FileManager.default
        var result = DetailedOutcome()
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard fm.fileExists(atPath: path) else { continue }
            let bytes = allocatedSize(of: url)
            do {
                var resultingURL: NSURL?
                try fm.trashItem(at: url, resultingItemURL: &resultingURL)
                result.movedPaths.append(path)
                result.bytes += bytes
            } catch {
                result.failures.append((path: path, reason: error.localizedDescription))
            }
        }
        return result
    }

    /// 统计文件/目录的磁盘占用（块分配大小优先，取不到退回逻辑大小；不跟随符号链接）。
    static func allocatedSize(of url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
        if let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true {
            return Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
        }
        guard let it = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in it {
            guard let v = try? f.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            total += Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
        }
        return total
    }
}