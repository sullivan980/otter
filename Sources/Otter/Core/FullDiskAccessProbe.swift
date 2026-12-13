import AppKit
import Foundation

// MARK: - 完全磁盘访问能力探测（只读）
//
// macOS 没有公开的「是否已获完全磁盘访问」API，这里用只读样本探测：
// 读取受 TCC 保护的文件（TCC.db 等），能读 → 已授权；明确 EPERM/EACCES → 未授权；
// 样本都不存在或返回其它错误 → 无法判定（不弹提示，避免误报）。
//
// 约束：仅在进入卸载分区 / 首次删除前调用一次并缓存本会话结果；不轮询、不常驻。

enum FullDiskAccessStatus {
    case granted
    case denied
    /// 没有可用的探测样本，无法判断（不展示提示条）。
    case unknown
}

enum FullDiskAccessProbe {
    /// 打开「完全磁盘访问」设置的共用深链：新设置面板首选，旧路径回退。
    static let settingsURLs = [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
    ]

    static func openSystemSettings() {
        for raw in settingsURLs {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    /// 已知受 TCC「App 数据」保护的只读样本；按优先级尝试。
    private static let sampleFiles = [
        "Library/Application Support/com.apple.TCC/TCC.db",
    ]

    private static let sampleDirectories = [
        "Library/Safari",
        "Library/Mail",
        "Library/Application Support/MobileSync",
    ]

    private static func home(_ relative: String) -> String {
        NSHomeDirectory() + "/" + relative
    }

    /// 探测当前进程是否具备完全磁盘访问（只读、幂等）。
    static func status() -> FullDiskAccessStatus {
        let fm = FileManager.default

        for relative in sampleFiles {
            let path = home(relative)
            guard fm.fileExists(atPath: path) else { continue }
            switch canOpen(path) {
            case .some(true): return .granted
            case .some(false): return .denied
            case .none: continue
            }
        }

        for relative in sampleDirectories {
            let path = home(relative)
            guard fm.fileExists(atPath: path) else { continue }
            switch canList(path) {
            case .some(true): return .granted
            case .some(false): return .denied
            case .none: continue
            }
        }

        return .unknown
    }

    /// true = 能读；false = 明确被权限拒绝；nil = 其它错误（无法判定）。
    private static func canOpen(_ path: String) -> Bool? {
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            do {
                _ = try handle.read(upToCount: 4096)
            } catch {
                try? handle.close()
                return permissionVerdict(error)
            }
            try? handle.close()
            return true
        } catch {
            return permissionVerdict(error)
        }
    }

    private static func canList(_ path: String) -> Bool? {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: path)
            return true
        } catch {
            return permissionVerdict(error)
        }
    }

    private static func permissionVerdict(_ error: Error) -> Bool? {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            if ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError {
                return false
            }
            return nil
        }
        if ns.domain == NSPOSIXErrorDomain {
            if ns.code == Int(EPERM) || ns.code == Int(EACCES) {
                return false
            }
            return nil
        }
        return nil
    }
}
