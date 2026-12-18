import Foundation

/// 卸载服务错误。
enum UninstallServiceError: LocalizedError {
    case appNotFound(String)
    case noAppsFound
    case unsafePath(String)
    case nothingTrashed([String])

    var errorDescription: String? {
        switch self {
        case .appNotFound(let path):
            return L("应用不存在：\(path)", "App not found: \(path)")
        case .noAppsFound:
            return L("没有找到可卸载的应用", "No apps found to uninstall")
        case .unsafePath(let path):
            return L("拒绝操作不安全路径：\(path)", "Refusing unsafe path: \(path)")
        case .nothingTrashed(let reasons):
            if reasons.isEmpty { return L("没有要移入废纸篓的内容", "Nothing to move to Trash") }
            return L("移入废纸篓失败：\(reasons.prefix(3).joined(separator: "；"))",
                     "Move to Trash failed: \(reasons.prefix(3).joined(separator: "; "))")
        }
    }
}

/// 卸载服务：枚举应用、扫描常规关联残留、把勾选项移入系统废纸篓。
///
/// 轻量化约束：
/// - 枚举只看 /Applications 与 ~/Applications 顶层，不递归；
/// - 体积统计不在服务生命周期里常驻：列表体积由 UI 在后台逐个调用
///   `allocatedSize(at:isCancelled:)`（可取消、可缓存），服务不保存任何尺寸；
/// - 残留扫描只枚举 ~/Library 下约定俗成的位置，不做全盘扫描；
/// - 回收站使用 FileManager.trashItem（不调用 Finder、不需要自动化权限，可找回）；
/// - 有路径安全护栏：拒绝根目录、系统目录、家目录、~/Library 本身等危险目标；
/// - 所有文件系统操作在专用串行队列执行，回调默认投递主队列。
final class UninstallService: UninstallServicing {

    /// 回调投递队列。UI 场景保持默认主队列。
    var callbackQueue: DispatchQueue = .main

    /// 自测/验收用：把 home / 应用目录指向 fixture，避免触碰真实系统。
    static var testHome: String?
    static var testAppDirectories: [String]?
    #if OTTER_TESTING
    /// 自测用：移入废纸篓成功后立刻从废纸篓移除（只允许用于 /tmp fixture，避免给主人的废纸篓留垃圾）。
    static var testRemoveAfterTrash = false
    #endif

    private let fileManager = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.ottermac.uninstall.io", qos: .userInitiated)

    private var homeDirectory: String { Self.testHome ?? NSHomeDirectory() }

    // MARK: - UninstallServicing

    func listApps(completion: @escaping (Result<[AppItem], Error>) -> Void) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let apps = self.enumerateApps()
            self.deliver { completion(.success(apps)) }
        }
    }

    func scan(_ app: AppItem, completion: @escaping (Result<UninstallScan, Error>) -> Void) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                let scan = try autoreleasepool { try self.buildScan(app) }
                self.deliver { completion(.success(scan)) }
            } catch {
                self.deliver { completion(.failure(error)) }
            }
        }
    }

    func trash(_ items: [LeftoverItem], completion: @escaping (Result<Int, Error>) -> Void) {
        trashDetailed(items) { result in
            switch result {
            case .success(let report): completion(.success(report.moved))
            case .failure(let error): completion(.failure(error))
            }
        }
    }

    /// ≥1 项成功即 success，并把逐项失败原因一并带回（UI 据此显示部分失败横幅）。
    func trashDetailed(_ items: [LeftoverItem], completion: @escaping (Result<TrashReport, Error>) -> Void) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard !items.isEmpty else {
                self.deliver { completion(.success(TrashReport(moved: 0, failures: []))) }
                return
            }

            var trashed = 0
            var failures: [String] = []
            for item in items {
                guard self.isSafeTrashPath(item.path) else {
                    failures.append(L("拒绝不安全路径：\(item.path)", "Refusing unsafe path: \(item.path)"))
                    continue
                }
                let url = URL(fileURLWithPath: item.path)
                guard self.fileManager.fileExists(atPath: item.path) else {
                    failures.append(L("不存在：\(item.path)", "Not found: \(item.path)"))
                    continue
                }
                do {
                    var resultingURL: NSURL?
                    try self.fileManager.trashItem(at: url, resultingItemURL: &resultingURL)
                    #if OTTER_TESTING
                    if Self.testRemoveAfterTrash, let trashURL = resultingURL {
                        try? self.fileManager.removeItem(at: trashURL as URL)
                    }
                    #endif
                    trashed += 1
                } catch {
                    failures.append("\(item.path)：\(error.localizedDescription)")
                }
            }

            if trashed == 0 {
                self.deliver { completion(.failure(UninstallServiceError.nothingTrashed(failures))) }
            } else {
                self.deliver { completion(.success(TrashReport(moved: trashed, failures: failures))) }
            }
        }
    }

    // MARK: - 应用枚举

    private func enumerateApps() -> [AppItem] {
        let home = homeDirectory
        let directories = Self.testAppDirectories ?? ["/Applications", home + "/Applications"]
        var seen = Set<String>()
        var apps: [AppItem] = []

        for directory in directories {
            let url = URL(fileURLWithPath: directory, isDirectory: true)
            guard let children = try? fileManager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
            ) else { continue }

            for child in children {
                guard child.pathExtension == "app" else { continue }
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                // 解析 .app 需要目录（软链接指过去的也允许，Path 保留链接本身）。
                guard values?.isDirectory == true else { continue }
                let path = child.resolvingSymlinksInPath().path
                guard seen.insert(path).inserted else { continue }
                let name = child.deletingPathExtension().lastPathComponent
                apps.append(AppItem(id: path,
                                    name: name,
                                    path: path,
                                    bundleId: self.bundleId(of: child)))
            }
        }

        apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return apps
    }

    /// 读取 bundleId：优先 Bundle（能正确处理二进制 plist 与本地化），失败再直接解析 Info.plist。
    private func bundleId(of appURL: URL) -> String? {
        if let bundle = Bundle(url: appURL), let identifier = bundle.bundleIdentifier, !identifier.isEmpty {
            return identifier
        }
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any],
              let identifier = dictionary["CFBundleIdentifier"] as? String,
              !identifier.isEmpty else { return nil }
        return identifier
    }

    // MARK: - 残留扫描

    private func buildScan(_ app: AppItem) throws -> UninstallScan {
        guard fileManager.fileExists(atPath: app.path) else {
            throw UninstallServiceError.appNotFound(app.path)
        }

        let home = homeDirectory
        let library = home + "/Library"
        let appFileName = (app.path as NSString).lastPathComponent
        let appName = appFileName.hasSuffix(".app") ? String(appFileName.dropLast(4)) : appFileName
        let bundleId = app.bundleId ?? self.bundleId(of: URL(fileURLWithPath: app.path))

        var candidates: [(path: String, kind: String)] = []
        candidates.append((app.path, "app"))

        func add(_ path: String, _ kind: String) {
            candidates.append((path, kind))
        }
        // 按应用名和 bundleId 两套约定并列查找（与旧版行为一致）。
        add("\(library)/Caches/\(appName)", "cache")
        add("\(library)/Logs/\(appName)", "logs")
        add("\(library)/Application Support/\(appName)", "data")
        add("\(library)/Preferences/\(appName).plist", "prefs")

        if let bundleId = bundleId, !bundleId.isEmpty {
            add("\(library)/Caches/\(bundleId)", "cache")
            add("\(library)/Preferences/\(bundleId).plist", "prefs")
            add("\(library)/Application Support/\(bundleId)", "data")
            add("\(library)/WebKit/\(bundleId)", "data")
            add("\(library)/HTTPStorages/\(bundleId)", "data")
            add("\(library)/Saved Application State/\(bundleId).savedState", "state")
            add("\(library)/Containers/\(bundleId)", "data")
            add("\(library)/Group Containers/group.\(bundleId)", "data")
            add("\(library)/Cookies/\(bundleId).binarycookies", "data")
            add("\(library)/HTTPStorages/\(bundleId).binarycookies", "data")
            add("\(library)/Application Scripts/\(bundleId)", "data")
            add("\(library)/LaunchAgents/\(bundleId).plist", "agent")
            add("\(library)/LaunchAgents/\(appName).plist", "agent")

            // Group Containers 常见命名带 teamId 前缀，按 bundleId 模糊扫一层。
            if let groups = try? fileManager.contentsOfDirectory(atPath: "\(library)/Group Containers") {
                for g in groups where g.contains(bundleId) {
                    add("\(library)/Group Containers/\(g)", "data")
                }
            }
        }

        var items: [LeftoverItem] = []
        var seen = Set<String>()
        for candidate in candidates {
            let standardized = (candidate.path as NSString).standardizingPath
            guard fileManager.fileExists(atPath: standardized) else { continue }
            guard seen.insert(standardized).inserted else { continue }
            let bytes = Self.allocatedSize(at: standardized)
            items.append(LeftoverItem(id: standardized,
                                      path: standardized,
                                      kind: candidate.kind,
                                      bytes: bytes))
        }

        // 应用本体固定置顶，其余按大小降序，UI 一眼看到大头。
        if let appIndex = items.firstIndex(where: { $0.kind == "app" }), appIndex != 0 {
            let appItem = items.remove(at: appIndex)
            items.insert(appItem, at: 0)
        }
        if items.count > 1 {
            let head = items[0]
            let tail = items.dropFirst().sorted { $0.bytes > $1.bytes }
            items = [head] + tail
        }

        return UninstallScan(app: app, leftovers: items)
    }

    // MARK: - 体积统计（供 UI 在后台逐行调用，可取消）

    /// 递归统计路径占用（块分配大小优先，取不到则退回逻辑大小；不跟随符号链接、不重复计算）。
    /// `isCancelled` 会被周期性检查：被取消时立即返回已统计的部分，后台任务据此退出。
    static func allocatedSize(at path: String, isCancelled: () -> Bool = { false }) -> Int64 {
        let url = URL(fileURLWithPath: path)
        let resourceKeys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey
        ]
        let values = try? url.resourceValues(forKeys: Set(resourceKeys))
        if values?.isDirectory != true {
            return fileBytes(values)
        }

        let fileManager = FileManager.default
        var total: Int64 = 0
        guard let enumerator = fileManager.enumerator(at: url,
                                                      includingPropertiesForKeys: resourceKeys,
                                                      options: [],
                                                      errorHandler: { _, _ in true }) else {
            return 0
        }
        var scanned = 0
        for case let fileURL as URL in enumerator {
            scanned += 1
            if scanned % 256 == 0 && isCancelled() { return total }
            // 逐项释放 Foundation 临时对象，避免整棵目录树的对象攒到队列空闲才回收。
            autoreleasepool {
                guard let fileValues = try? fileURL.resourceValues(forKeys: Set(resourceKeys)) else { return }
                if fileValues.isSymbolicLink == true { return }
                if fileValues.isDirectory == true { return }
                total += fileBytes(fileValues)
            }
        }
        return total
    }

    private static func fileBytes(_ values: URLResourceValues?) -> Int64 {
        guard let values = values else { return 0 }
        if let allocated = values.totalFileAllocatedSize { return Int64(allocated) }
        if let allocated = values.fileAllocatedSize { return Int64(allocated) }
        if let size = values.fileSize { return Int64(size) }
        return 0
    }

    // MARK: - 安全护栏

    /// 只允许把用户可见的应用与用户库内容移入废纸篓；拒绝根、系统目录、家目录、~/Library 等危险目标。
    private func isSafeTrashPath(_ rawPath: String) -> Bool {
        let path = (rawPath as NSString).standardizingPath
        guard path.hasPrefix("/"), path != "/", !path.isEmpty else { return false }
        guard !rawPath.contains("\u{0}") else { return false }

        let home = NSHomeDirectory()
        let forbiddenExact: Set<String> = [
            "/", "/Applications", "/Library", "/System", "/Users", "/Volumes",
            "/usr", "/bin", "/sbin", "/private", "/opt", "/etc", "/var",
            home, home + "/Library", home + "/Applications", home + "/Desktop",
            home + "/Documents", home + "/Downloads", home + "/Movies",
            home + "/Music", home + "/Pictures", home + "/Public"
        ]
        if forbiddenExact.contains(path) { return false }

        let forbiddenPrefixes = ["/System/", "/Library/", "/usr/", "/bin/", "/sbin/",
                                 "/private/", "/etc/", "/var/", "/dev/", "/Volumes/"]
        for prefix in forbiddenPrefixes where path.hasPrefix(prefix) {
            return false
        }
        if path == home + "/Library" { return false }

        return true
    }

    // MARK: - 回调投递

    private func deliver(_ block: @escaping () -> Void) {
        callbackQueue.async(execute: block)
    }
}
