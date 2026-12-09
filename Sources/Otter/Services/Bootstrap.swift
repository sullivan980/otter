import Foundation

func bootstrapServices() {
    Services.shared.clean = NativeCleanService()
    Services.shared.uninstall = UninstallService()

    // 验收钩子：把卸载枚举范围指向 fixture 目录，绝不触碰真实应用（与 OTTER_DISK_PATH 同性质）。
    let env = ProcessInfo.processInfo.environment
    if let raw = env["OTTER_UNINSTALL_TEST_APPS"], !raw.isEmpty {
        UninstallService.testAppDirectories = raw.split(separator: ":").map(String.init)
    }
    if let home = env["OTTER_UNINSTALL_TEST_HOME"], !home.isEmpty {
        UninstallService.testHome = home
    }
    // 只用于 /tmp fixture 的 GUI 验收：移入废纸篓后立刻移除，避免给主人的废纸篓留测试垃圾。
    if env["OTTER_UNINSTALL_TEST_REMOVE_AFTER_TRASH"] == "1" {
        UninstallService.testRemoveAfterTrash = true
    }

    let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    OtterLog.shared.add("启动 Otter v\(v)")
}

// MARK: - 验收自测入口（AppDelegate 在 OTTER_SELFTEST 存在时调用，完成后自行 exit）
//
// 支持模式（红线：只读扫描，不执行真实清理；fixture 只操作 /tmp 下自建的假 app）：
// - uninstall：列出真实应用并扫描第一个应用的关联残留；
// - uninstall-fixture：在 /tmp 自建假 app + 假 home 残留，验证「枚举 → 扫描 → 移入废纸篓」。

func runSelfTest(mode: String) {
    switch mode {
    case "uninstall":
        runSelfTestUninstall()
    case "uninstall-fixture":
        runSelfTestUninstallFixture()
    default:
        emitSelfTestJSON(["mode": mode, "ok": false, "error": "未知自测模式"])
    }
}

private func runSelfTestUninstall() {
    guard let service = Services.shared.uninstall as? UninstallService else {
        emitSelfTestJSON(["mode": "uninstall", "ok": false, "error": "卸载服务未注入"])
        return
    }
    service.callbackQueue = DispatchQueue(label: "com.ottermac.selftest.uninstall", qos: .userInitiated)

    guard let listed = waitForAsync(timeout: 60, { done in
        service.listApps { done($0) }
    }) else {
        emitSelfTestJSON(["mode": "uninstall", "ok": false, "error": "枚举应用超时"])
        return
    }
    guard case .success(let apps) = listed else {
        if case .failure(let error) = listed {
            emitSelfTestJSON(["mode": "uninstall", "ok": false, "error": error.localizedDescription])
        }
        return
    }
    guard let first = apps.first else {
        emitSelfTestJSON(["mode": "uninstall", "ok": false, "apps": 0, "error": "没有找到应用"])
        return
    }

    guard let scanned = waitForAsync(timeout: 300, { done in
        service.scan(first) { done($0) }
    }) else {
        emitSelfTestJSON(["mode": "uninstall", "ok": false, "apps": apps.count, "error": "扫描残留超时"])
        return
    }
    switch scanned {
    case .success(let scan):
        var kinds: [String: Int] = [:]
        for item in scan.leftovers { kinds[item.kind, default: 0] += 1 }
        emitSelfTestJSON([
            "mode": "uninstall",
            "ok": true,
            "apps": apps.count,
            "first_app": [
                "name": scan.app.name,
                "bundleId": scan.app.bundleId ?? "",
                "leftovers": scan.leftovers.count,
                "totalBytes": scan.totalBytes,
                "kinds": kinds
            ]
        ])
    case .failure(let error):
        emitSelfTestJSON([
            "mode": "uninstall",
            "ok": false,
            "apps": apps.count,
            "first_app": first.name,
            "error": error.localizedDescription
        ])
    }
}

private func runSelfTestUninstallFixture() {
    let fm = FileManager.default
    let root = "/tmp/otter-uninstall-fixture"
    try? fm.removeItem(atPath: root)
    let appsDir = root + "/Applications"
    let home = root + "/home"
    let appPath = appsDir + "/Otter Test Bundle.app"
    func put(_ relative: String, bytes: Int = 0) {
        let path = appPath + "/" + relative
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: path, contents: Data(count: bytes))
    }
    put("Contents/MacOS/OtterTest")
    let plist: [String: Any] = [
        "CFBundleIdentifier": "com.otter.selftest.app",
        "CFBundleName": "Otter Test Bundle",
        "CFBundleExecutable": "OtterTest",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
    ]
    if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
        fm.createFile(atPath: appPath + "/Contents/Info.plist", contents: data)
    }
    put("Contents/Resources/payload.bin", bytes: 1_000_000)

    let library = home + "/Library"
    func residual(_ relative: String, bytes: Int = 0) {
        let path = library + "/" + relative
        if (path as NSString).pathExtension == "plist" {
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data("<?xml version=\"1.0\"?><plist><dict/></plist>".utf8))
        } else {
            try? fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            fm.createFile(atPath: path + "/data", contents: Data(count: bytes))
        }
    }
    residual("Caches/com.otter.selftest.app", bytes: 200_000)
    residual("Preferences/com.otter.selftest.app.plist")
    residual("Application Support/com.otter.selftest.app", bytes: 100_000)
    residual("LaunchAgents/com.otter.selftest.app.plist")
    residual("Logs/Otter Test Bundle", bytes: 50_000)
    residual("Saved Application State/com.otter.selftest.app.savedState", bytes: 10_000)

    UninstallService.testHome = home
    UninstallService.testAppDirectories = [appsDir]
    UninstallService.testRemoveAfterTrash = true
    defer {
        UninstallService.testHome = nil
        UninstallService.testAppDirectories = nil
        UninstallService.testRemoveAfterTrash = false
        try? fm.removeItem(atPath: root)
    }

    let service = UninstallService()
    service.callbackQueue = DispatchQueue(label: "com.ottermac.selftest.uninstallfixture", qos: .userInitiated)

    guard let listed = waitForAsync(timeout: 30, { done in service.listApps { done($0) } }),
          case .success(let apps) = listed, let app = apps.first else {
        emitSelfTestJSON(["mode": "uninstall-fixture", "ok": false, "error": "枚举 fixture 应用失败"])
        return
    }
    guard let scanned = waitForAsync(timeout: 30, { done in service.scan(app) { done($0) } }),
          case .success(let scan) = scanned else {
        emitSelfTestJSON(["mode": "uninstall-fixture", "ok": false, "error": "扫描 fixture 残留失败"])
        return
    }

    var kinds: [String: Int] = [:]
    for item in scan.leftovers { kinds[item.kind, default: 0] += 1 }
    let trashed = waitForAsync(timeout: 60, { done in service.trash(scan.leftovers) { done($0) } })
    var trashedCount = 0
    var trashError: String?
    if case .success(let count)? = trashed {
        trashedCount = count
    } else if case .failure(let error)? = trashed {
        trashError = error.localizedDescription
    }
    let appGone = !fm.fileExists(atPath: app.path)
    let ok = apps.count == 1 && scan.leftovers.count >= 6
        && kinds["app"] == 1 && kinds["agent"] == 1
        && trashedCount == scan.leftovers.count && appGone && trashError == nil
    emitSelfTestJSON([
        "mode": "uninstall-fixture",
        "ok": ok,
        "apps": apps.count,
        "leftovers": scan.leftovers.count,
        "totalBytes": scan.totalBytes,
        "kinds": kinds,
        "trashed": trashedCount,
        "appGone": appGone,
        "error": trashError ?? "",
    ])
}

// MARK: - 输出工具

/// 等待一次带 completion 的异步回调（自测专用，超时返回 nil）。
private func waitForAsync<T>(timeout: TimeInterval,
                             _ body: (@escaping (T) -> Void) -> Void) -> T? {
    let semaphore = DispatchSemaphore(value: 0)
    var value: T?
    body { result in
        value = result
        semaphore.signal()
    }
    guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
    return value
}

/// 打印一行 JSON（键排序保证可复现），并在 OTTER_SELFTEST_OUT 指定时落盘。
private func emitSelfTestJSON(_ dictionary: [String: Any]) {
    let json: String
    if let data = try? JSONSerialization.data(withJSONObject: dictionary, options: [.sortedKeys]),
       let text = String(data: data, encoding: .utf8) {
        json = text
    } else {
        json = "{\"mode\":\"unknown\",\"ok\":false,\"error\":\"JSON 序列化失败\"}"
    }
    print(json)
    fflush(stdout)

    if let outPath = ProcessInfo.processInfo.environment["OTTER_SELFTEST_OUT"], !outPath.isEmpty {
        try? json.write(toFile: outPath, atomically: true, encoding: .utf8)
    }
    exit(0)
}