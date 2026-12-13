import AppKit
import Foundation

func bootstrapServices() {
    importLaunchEnvironmentArguments()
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
    // 清理分区证据链的 fixture home（截图/人工验收用；只读，不执行清理）。
    if let cleanHome = env["OTTER_CLEAN_TEST_HOME"], !cleanHome.isEmpty {
        NativeCleanService.testHome = cleanHome
    }

    let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    OtterLog.shared.add("启动 Otter v\(v)")
}

/// 验收/自测参数桥：LaunchServices 的 `open --args -OTTER_X=Y` 不会进入进程环境变量，
/// 这里在启动时统一转成 OTTER_* 环境变量，让 GUI/自测钩子不依赖 main.swift 的旧映射。
private func importLaunchEnvironmentArguments() {
    for arg in CommandLine.arguments where arg.hasPrefix("-OTTER_") {
        let body = String(arg.dropFirst(1))
        if let eq = body.firstIndex(of: "=") {
            let key = String(body[..<eq])
            let value = String(body[body.index(after: eq)...])
            setenv(key, value, 1)
        } else {
            setenv(body, "1", 1)
        }
    }
}

// MARK: - 验收自测入口（AppDelegate 在 OTTER_SELFTEST 存在时调用，完成后自行 exit）
//
// 支持模式（红线：只读扫描，不执行真实清理；fixture 只操作 /tmp 下自建数据）：
// - metrics：真实采样两次（间隔 1.2s 用于差分），打印 CPU/内存/磁盘/网络数值；
// - clean：原生清理只读预览（分类/条目/大小），绝不删除或移入废纸篓；
// - menubar：菜单栏标题格式（不补零/单位/空态/顺序）；
// - disk-fixture：/tmp fixture 覆盖稀疏文件、硬链接、符号链接，断言只按实际占用统计；
// - disk-scan：扫描 OTTER_DISK_PATH（默认用户主目录）并输出总量 + 前 10 项；
// - uninstall：列出真实应用并扫描第一个应用的关联残留；
// - uninstall-fixture：在 /tmp 自建假 app + 假 home 残留，验证「枚举 → 扫描 → 移入废纸篓」；
// - orphans-fixture：在 /tmp 自建假 home 三类目录（可匹配 / 不可匹配 / 系统前缀），验证孤儿分级；
// - onboarding：首启权限引导的纯逻辑（权限状态映射 / 跳过不再弹 / 深链 / 文案），不弹窗口；
// - evidence：/tmp fixture 验证证据链（置信档 / 孤儿 / 证据串 / 排序 / 耗时增幅）；
// - action：合成告警验证上下文字段、通知动作与带参深链（不真发通知、不执行处置）；
// - dedup：/tmp fixture 验证重复大文件三级漏斗（S1 大小 / S2 首尾指纹 / S3 全量）；
// - dedup-scan：对 OTTER_DEDUP_PATH（默认 home）做一次真实按需扫描，输出实测数字（只读）；
// - update：版本比较 / update.json 解析 / 远端版本判定 / 下载白名单（fixture 只写 /tmp）；
// - daily：合成日报素材 + 哨兵日志 + 表情态离屏渲染（fixture 只写 /tmp）；
// - daily-notify：只发一条示例日报通知给截图用，不写偏好。

func runSelfTest(mode: String) {
    switch mode {
    case "metrics":
        runSelfTestMetrics()
    case "clean":
        runSelfTestClean()
    case "menubar":
        emitSelfTestRawJSON(MenuBarFormat.selfTestJSON())
    case "disk-fixture":
        emitSelfTestRawJSON(DiskViewModel.fixtureSelfTestJSON())
    case "disk-scan":
        let path = ProcessInfo.processInfo.environment["OTTER_DISK_PATH"] ?? NSHomeDirectory()
        emitSelfTestRawJSON(DiskViewModel.selfTestJSON(path: path))
    case "uninstall":
        runSelfTestUninstall()
    case "uninstall-fixture":
        runSelfTestUninstallFixture()
    case "orphans-fixture":
        runSelfTestOrphansFixture()
    case "onboarding":
        runSelfTestOnboarding()
    case "alerts":
        runSelfTestAlerts()
    case "battery":
        emitSelfTestRawJSON(BatteryService.selfTestJSON())
    case "menubar-image":
        runSelfTestMenuBarImage()
    case "disk-cache":
        runSelfTestDiskCache()
    case "disk-index-fixture":
        emitSelfTestRawJSON(DiskIndex.selfTestJSON())
    case "trend-fixture":
        emitSelfTestRawJSON(DiskTrendStore.selfTestJSON())
    case "disk-index-bench":
        runSelfTestDiskIndexBench()
    case "disk-index-seed":
        runSelfTestDiskIndexSeed()
    case "disk-index-ui":
        runSelfTestDiskIndexUI()
    case "trend-seed":
        runSelfTestTrendSeed()
    case "sentinel":
        runSelfTestSentinel()
    case "sampling":
        runSelfTestSampling()
    case "sentinel-demo":
        runSelfTestSentinelDemo()
    case "evidence":
        runSelfTestEvidence()
    case "evidence-demo":
        runSelfTestEvidenceDemo()
    case "action":
        runSelfTestAction()
    case "dedup":
        emitSelfTestRawJSON(DedupScanner.selfTestJSON())
    case "dedup-scan":
        let env = ProcessInfo.processInfo.environment
        let path = env["OTTER_DEDUP_PATH"] ?? NSHomeDirectory()
        let maxSeconds = Double(env["OTTER_DEDUP_MAX_SECONDS"] ?? "") ?? 300
        emitSelfTestRawJSON(DedupScanner.measureJSON(path: path, maxSeconds: maxSeconds))
    case "update":
        runSelfTestUpdate()
    case "daily":
        runSelfTestDaily()
    case "daily-notify":
        runSelfTestDailyNotifyDemo()
    default:
        emitSelfTestJSON(["mode": mode, "ok": false, "error": "未知自测模式"])
    }
}

// MARK: - metrics（只读）

private func runSelfTestMetrics() {
    let sampler = RealMetricsSampler()
    // 第一次采样建立 CPU/网络/进程差分基线；间隔一小段时间后取真实增量。
    _ = sampler.sample()
    Thread.sleep(forTimeInterval: 1.2)
    let m = sampler.sample()

    let top = m.topProcesses.map { process -> [String: Any] in
        [
            "pid": Int(process.id),
            "name": process.name,
            "cpu": roundTo(process.cpuPercent, 1),
            "mem": Int64(process.memBytes)
        ]
    }

    var dict: [String: Any] = [
        "mode": "metrics",
        "ok": m.isReady,
        "cpu": roundTo(m.cpuPercent, 1),
        "mem_used_pct": roundTo(m.memUsedPercent, 1),
        "mem_used": Int64(m.memUsedBytes),
        "mem_total": Int64(m.memTotalBytes),
        "disk_used_pct": roundTo(m.diskUsedPercent, 1),
        "disk_used": m.diskUsedBytes,
        "disk_total": m.diskTotalBytes,
        "down": Int64(m.downBytesPerSec.rounded()),
        "up": Int64(m.upBytesPerSec.rounded()),
        "cores": m.coreCount,
        "uptime": Int64(m.uptime),
        "top": top,
        "machine_mem_total": Int64(ProcessInfo.processInfo.physicalMemory)
    ]
    // 合法性保护：自测输出必须让验收脚本能直接断言。
    if m.cpuPercent < 0 || m.cpuPercent > 100 { dict["cpu_warning"] = "out_of_range" }
    if m.memTotalBytes == 0 { dict["mem_warning"] = "total_bytes_zero" }
    emitSelfTestJSON(dict)
}

// MARK: - clean（原生只读预览）

private func runSelfTestClean() {
    let service = NativeCleanService()
    service.callbackQueue = DispatchQueue(label: "com.ottermac.selftest.clean", qos: .userInitiated)

    let started = Date()
    guard let outcome = waitForAsync(timeout: 120, { done in
        service.preview(onLine: { _ in }, completion: { done($0) })
    }) else {
        emitSelfTestJSON(["mode": "clean", "ok": false, "error": "预览超时（120s）"])
        return
    }
    let duration = Int(Date().timeIntervalSince(started) * 1000)

    switch outcome {
    case .failure(let error):
        emitSelfTestJSON(["mode": "clean", "ok": false, "error": error.localizedDescription,
                          "duration_ms": duration])
    case .success(let plan):
        emitSelfTestJSON([
            "mode": "clean",
            "ok": true,
            "engine": "native",
            // 批 1 后的语义：普通项移入系统废纸篓（Finder 可恢复），系统缓存提权直删。
            // 本自测只做预览，不产生任何写操作。
            "readOnly": true,
            "trash": "system",
            "categories": plan.categories.count,
            "items": plan.categories.reduce(0) { $0 + $1.items.count },
            "totalBytes": plan.totalBytes,
            "potential_bytes": plan.potentialBytes ?? plan.totalBytes,
            "duration_ms": duration,
            "categories_detail": plan.categories.map { category -> [String: Any] in
                ["title": category.title, "bytes": category.bytes, "items": category.items.count]
            }
        ])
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

// MARK: - orphans-fixture（只读：只写 /tmp 自建 fixture）

/// 在 /tmp 造一个假 home + 假应用目录，覆盖三类条目：
///   1) 可匹配（bundleId / 名称 / Group Containers TeamID 前缀）→ 必须被排除；
///   2) 不可匹配（无任何已装应用对应）→ 高置信度；
///   3) 系统前缀（com.apple.* / org.cups.*）→ 低置信度、默认不勾选。
private func runSelfTestOrphansFixture() {
    let fm = FileManager.default
    let root = "/tmp/otter-orphans-fixture"
    try? fm.removeItem(atPath: root)
    let appsDir = root + "/Applications"
    let home = root + "/home"
    let library = home + "/Library"

    func makeFile(_ path: String, bytes: Int) {
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if path.hasSuffix(".plist") {
            fm.createFile(atPath: path, contents: Data("<?xml version=\"1.0\"?><plist><dict/></plist>".utf8))
        } else {
            try? fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            fm.createFile(atPath: path + "/payload.bin", contents: Data(count: bytes))
        }
    }

    // 假应用：Ghostly.app / com.otter.selftest.installed
    let appPath = appsDir + "/Ghostly.app"
    makeFile(appPath + "/Contents/MacOS/Ghostly", bytes: 0)
    let plist: [String: Any] = [
        "CFBundleIdentifier": "com.otter.selftest.installed",
        "CFBundleName": "Ghostly",
        "CFBundleExecutable": "Ghostly",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
    ]
    if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
        fm.createFile(atPath: appPath + "/Contents/Info.plist", contents: data)
    }

    // 1) 可匹配：bundleId / 名称 / TeamID+group 前缀
    makeFile(library + "/Caches/com.otter.selftest.installed", bytes: 120_000)
    makeFile(library + "/Application Support/Ghostly", bytes: 60_000)
    makeFile(library + "/Group Containers/ABCD123456.group.com.otter.selftest.installed", bytes: 2_000)
    // 2) 不可匹配：高置信度
    makeFile(library + "/Caches/com.example.ghostapp", bytes: 200_000)
    makeFile(library + "/Logs/legacy-tool-runner", bytes: 30_000)
    makeFile(library + "/Saved Application State/com.example.ghostapp.savedState", bytes: 10_000)
    // 3) 系统前缀：低置信度
    makeFile(library + "/Caches/com.apple.Safari", bytes: 40_000)
    makeFile(library + "/LaunchAgents/org.cups.cupsd.plist", bytes: 0)

    UninstallService.testHome = home
    UninstallService.testAppDirectories = [appsDir]
    defer {
        UninstallService.testHome = nil
        UninstallService.testAppDirectories = nil
    }

    let scanner = OrphanScanner()
    scanner.callbackQueue = DispatchQueue(label: "com.ottermac.selftest.orphans", qos: .userInitiated)
    let started = Date()
    guard let scanned = waitForAsync(timeout: 120, { done in
        scanner.scan(completion: { done($0) })
    }) else {
        emitSelfTestJSON(["mode": "orphans-fixture", "ok": false, "error": "孤儿扫描超时（120s）"])
        return
    }
    let duration = Int(Date().timeIntervalSince(started) * 1000)
    guard case .success(let scan) = scanned else {
        var message = "扫描失败"
        if case .failure(let error) = scanned { message = error.localizedDescription }
        emitSelfTestJSON(["mode": "orphans-fixture", "ok": false, "error": message, "duration_ms": duration])
        return
    }

    let highNames = scan.high.map { ($0.path as NSString).lastPathComponent }.sorted()
    let lowNames = scan.low.map { ($0.path as NSString).lastPathComponent }.sorted()
    let expectedHigh = ["com.example.ghostapp", "com.example.ghostapp.savedState", "legacy-tool-runner"]
    let expectedLow = ["com.apple.Safari", "org.cups.cupsd.plist"]
    let matchedExcluded = !scan.items.contains { item in
        let name = (item.path as NSString).lastPathComponent
        return name.contains("com.otter.selftest.installed") || name == "Ghostly"
    }
    let allBytesPositive = scan.items.allSatisfy { $0.bytes > 0 }
    let defaultSelection = OrphanViewModel.defaultSelection(scan)
    let defaultSelectionHighOnly = defaultSelection == Set(scan.high.map { $0.id })
        && !scan.low.contains { defaultSelection.contains($0.id) }
    let allUnderFixtureHome = scan.items.allSatisfy { $0.path.hasPrefix(home) }
    let ok = highNames == expectedHigh
        && lowNames == expectedLow
        && matchedExcluded
        && allBytesPositive
        && defaultSelectionHighOnly
        && allUnderFixtureHome
        && scan.installedApps == 1

    emitSelfTestJSON([
        "mode": "orphans-fixture",
        "ok": ok,
        "high": highNames,
        "low": lowNames,
        "highCount": scan.high.count,
        "lowCount": scan.low.count,
        "installedApps": scan.installedApps,
        "scannedDirs": scan.scannedDirs,
        "totalBytes": scan.totalBytes,
        "highBytes": scan.highBytes,
        "lowBytes": scan.lowBytes,
        "matchedExcluded": matchedExcluded,
        "defaultSelectionHighOnly": defaultSelectionHighOnly,
        "allBytesPositive": allBytesPositive,
        "allUnderFixtureHome": allUnderFixtureHome,
        "usedSystemPrefixRule": scan.usedSystemPrefixRule,
        "duration_ms": duration,
    ])
}

// MARK: - alerts（纯逻辑，固定时间轴断言）

/// 告警「持续 N 秒才告警 + 冷却 + 回落重置 + 采样空档保护」的确定性自测。
/// 全部用注入的时间轴与配置，不读真实偏好、不发通知、不启动 GUI。
private func runSelfTestAlerts() {
    func metrics(cpu: Double = 0, mem: Double = 0, disk: Double = 0) -> SystemMetrics {
        var m = SystemMetrics.zero
        m.cpuPercent = cpu
        m.memUsedPercent = mem
        m.diskUsedPercent = disk
        m.isReady = true
        return m
    }
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let config = AlertConfig(duration: 30, cooldown: 600, cpu: 90, mem: 90, disk: 90, maxSampleGap: 15)

    // 1) 单次尖峰不告警（duration 未满）
    let spike = AlertMonitor()
    let spikeEvents = spike.evaluate(metrics(cpu: 95), now: base, config: config)
    // 2) 持续 31 秒 → 告警一次，正文带持续秒数（采样间隔 10s，小于 maxSampleGap）
    _ = spike.evaluate(metrics(cpu: 95), now: base.addingTimeInterval(10), config: config)
    _ = spike.evaluate(metrics(cpu: 95), now: base.addingTimeInterval(20), config: config)
    let sustained = spike.evaluate(metrics(cpu: 95), now: base.addingTimeInterval(31), config: config)
    // 3) 冷却期内不重复
    let cooling = spike.evaluate(metrics(cpu: 95), now: base.addingTimeInterval(60), config: config)

    // 4) 回落清零后必须重新累计满 N 秒
    let restart = AlertMonitor()
    _ = restart.evaluate(metrics(mem: 95), now: base, config: config)
    _ = restart.evaluate(metrics(mem: 10), now: base.addingTimeInterval(10), config: config)
    _ = restart.evaluate(metrics(mem: 95), now: base.addingTimeInterval(20), config: config)
    let restartEarly = restart.evaluate(metrics(mem: 95), now: base.addingTimeInterval(34), config: config)
    let restartMid = restart.evaluate(metrics(mem: 95), now: base.addingTimeInterval(45), config: config)
    let restartLater = restart.evaluate(metrics(mem: 95), now: base.addingTimeInterval(51), config: config)

    // 5) 采样空档（暂停采集 / 关掉再打开）后重新计时，不补发
    let gap = AlertMonitor()
    _ = gap.evaluate(metrics(disk: 95), now: base, config: config)
    let afterGap = gap.evaluate(metrics(disk: 95), now: base.addingTimeInterval(125), config: config)

    // 6) 冷却到期后仍在阈值上 → 再次提醒
    let repeatConfig = AlertConfig(duration: 10, cooldown: 20, cpu: 90, mem: 90, disk: 90, maxSampleGap: 15)
    let repeatMonitor = AlertMonitor()
    _ = repeatMonitor.evaluate(metrics(cpu: 95), now: base, config: repeatConfig)
    let firstFire = repeatMonitor.evaluate(metrics(cpu: 95), now: base.addingTimeInterval(12), config: repeatConfig)
    let inCooldown = repeatMonitor.evaluate(metrics(cpu: 95), now: base.addingTimeInterval(20), config: repeatConfig)
    let afterCooldown = repeatMonitor.evaluate(metrics(cpu: 95), now: base.addingTimeInterval(32), config: repeatConfig)

    // 7) 指标未就绪 / 关闭告警清空状态
    let notReady = AlertMonitor().evaluate(SystemMetrics.zero, now: base, config: config)
    let resetMonitor = AlertMonitor()
    _ = resetMonitor.evaluate(metrics(cpu: 95), now: base, config: config)
    let hadState = resetMonitor.hasState
    resetMonitor.reset()
    let clearedState = !resetMonitor.hasState

    let sustainedBody = sustained.first?.body ?? ""
    let bodyHasDuration = sustainedBody.contains("31")
    let spikeNoAlert = spikeEvents.isEmpty
    let sustainedAlert = sustained.count == 1 && sustained.first?.kind == "cpu" && bodyHasDuration
    let cooldownMuted = cooling.isEmpty
    let restartNeedsFullDuration = restartEarly.isEmpty && restartMid.isEmpty && restartLater.count == 1
    let gapResets = afterGap.isEmpty
    let cooldownExpiresRefires = firstFire.count == 1 && inCooldown.isEmpty && afterCooldown.count == 1
    let notReadySilent = notReady.isEmpty
    let resetWorks = hadState && clearedState
    let ok = spikeNoAlert && sustainedAlert && cooldownMuted && restartNeedsFullDuration
        && gapResets && cooldownExpiresRefires && notReadySilent && resetWorks

    emitSelfTestJSON([
        "mode": "alerts",
        "ok": ok,
        "duration": config.duration,
        "cooldown": config.cooldown,
        "spikeNoAlert": spikeNoAlert,
        "sustainedAlert": sustainedAlert,
        "sustainedBody": sustainedBody,
        "cooldownMuted": cooldownMuted,
        "restartNeedsFullDuration": restartNeedsFullDuration,
        "gapResets": gapResets,
        "cooldownExpiresRefires": cooldownExpiresRefires,
        "notReadySilent": notReadySilent,
        "resetWorks": resetWorks,
        "events": ["spike": spikeEvents.count, "sustained": sustained.count,
                   "cooling": cooling.count, "restartEarly": restartEarly.count, "restartMid": restartMid.count,
                   "restartLater": restartLater.count, "afterGap": afterGap.count,
                   "firstFire": firstFire.count, "inCooldown": inCooldown.count,
                   "afterCooldown": afterCooldown.count],
    ])
}



// MARK: - disk-index-ui（生产路径：DiskViewModel 索引命中 → 下钻 → dirty 重算）

private func runSelfTestDiskIndexUI() {
    let fm = FileManager.default
    let root = "/tmp/otter-disk-index-ui-fixture"
    try? fm.removeItem(atPath: root)
    try? fm.createDirectory(atPath: root + "/Alpha/sub", withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: root + "/Beta", withIntermediateDirectories: true)
    fm.createFile(atPath: root + "/Alpha/a.bin", contents: Data(count: 300_000))
    fm.createFile(atPath: root + "/Alpha/sub/b.bin", contents: Data(count: 200_000))
    fm.createFile(atPath: root + "/Beta/c.bin", contents: Data(count: 100_000))
    defer { try? fm.removeItem(atPath: root) }

    let canonical = DiskIndex.canonical(root)
    let indexURL = "/tmp/otter-disk-index-ui.bin"
    try? fm.removeItem(atPath: indexURL)
    let seed = DiskIndex(fileURL: URL(fileURLWithPath: indexURL), rootPath: canonical)
    guard seed.buildSynchronously(limit: 400_000, isCancelled: { false }, onProgress: { _, _ in }) else {
        emitSelfTestJSON(["mode": "disk-index-ui", "ok": false, "error": "预建索引失败"])
        return
    }
    let baseline = seed.node(for: canonical)?.bytes ?? 0

    setenv("OTTER_DISK_PATH", root, 1)
    setenv("OTTER_DISK_INDEX_PATH", indexURL, 1)
    setenv("OTTER_TREND_PATH", "/tmp/otter-disk-index-ui-trend.bin", 1)
    let model = DiskViewModel()
    model.prepareIndexIfNeeded()

    func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    model.scan(root)
    let rootSettled = waitUntil(20, { !model.isScanning && model.hasScanned })
    let rootFromIndex = model.servedFromIndex
    let rootEntries = model.entries.count
    let indexReady = model.indexReady
    let verified = model.indexVerifiedAt != nil
    let bytesBefore = model.totalBytes

    guard let alpha = model.entries.first(where: { $0.name == "Alpha" }) else {
        emitSelfTestJSON(["mode": "disk-index-ui", "ok": false, "error": "索引扫描未列出 Alpha",
                          "rootFromIndex": rootFromIndex, "rootEntries": rootEntries])
        return
    }
    model.drill(alpha)
    let drillSettled = waitUntil(10, { !model.isScanning })
    let drillFromIndex = model.servedFromIndex
    let alphaEntries = model.entries.count

    // 目录条目增删 → mtime 变化 → 回到 root 时应命中索引并重算 dirty 子树。
    fm.createFile(atPath: root + "/Alpha/new.bin", contents: Data(count: 80_000))
    model.cache.removeAll()
    model.scan(root)
    let afterSettled = waitUntil(20, { !model.isScanning })
    let bytesAfter = model.totalBytes
    let repaired = model.indexRepairs
    let afterFromIndex = model.servedFromIndex
    model.leaveSection()

    let ok = rootSettled && rootFromIndex && rootEntries >= 2 && indexReady && verified
        && drillSettled && drillFromIndex && alphaEntries >= 2
        && afterSettled && afterFromIndex && repaired >= 1 && bytesAfter > bytesBefore
        && bytesBefore == baseline
    emitSelfTestJSON([
        "mode": "disk-index-ui",
        "ok": ok,
        "root": root,
        "rootSettled": rootSettled,
        "rootFromIndex": rootFromIndex,
        "rootEntries": rootEntries,
        "indexReady": indexReady,
        "verifiedAtPresent": verified,
        "drillSettled": drillSettled,
        "drillFromIndex": drillFromIndex,
        "alphaEntries": alphaEntries,
        "afterSettled": afterSettled,
        "afterFromIndex": afterFromIndex,
        "repaired": repaired,
        "bytesBefore": bytesBefore,
        "bytesAfter": bytesAfter,
        "baseline": baseline,
    ])
}

// MARK: - disk-index-bench（真实目录索引构建/下钻计时，只读）

/// Phase 0/1 校准用：对 OTTER_DISK_PATH（默认 home）跑一次真实索引构建，
/// 再与现有 walk 口径对照，并测二次下钻耗时；索引文件写到 /tmp（不污染用户缓存）。
private func runSelfTestDiskIndexBench() {
    let env = ProcessInfo.processInfo.environment
    let path = DiskIndex.canonical(env["OTTER_DISK_PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory())
    let outPath = env["OTTER_DISK_INDEX_PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp/otter-index-bench.bin"
    let fileURL = URL(fileURLWithPath: outPath)
    try? FileManager.default.removeItem(at: fileURL)

    let index = DiskIndex(fileURL: fileURL, rootPath: path)
    let buildStart = Date()
    let built = index.buildSynchronously(limit: DiskIndex.maxFiles,
                                         isCancelled: { false },
                                         onProgress: { _, _ in })
    let buildMs = Int(Date().timeIntervalSince(buildStart) * 1000)

    let walkStart = Date()
    let walk = DiskViewModel.walk(url: URL(fileURLWithPath: path), limit: DiskIndex.maxFiles,
                                  isCancelled: { false }, onProgress: { _, _ in })
    let walkMs = Int(Date().timeIntervalSince(walkStart) * 1000)
    let walkStart2 = Date()
    _ = DiskViewModel.walk(url: URL(fileURLWithPath: path), limit: DiskIndex.maxFiles,
                           isCancelled: { false }, onProgress: { _, _ in })
    let walkMs2 = Int(Date().timeIntervalSince(walkStart2) * 1000)
    let buildStart2 = Date()
    let built2 = index.buildSynchronously(limit: DiskIndex.maxFiles,
                                          isCancelled: { false }, onProgress: { _, _ in })
    let buildMs2 = Int(Date().timeIntervalSince(buildStart2) * 1000)

    func measure(_ target: String, repeats: Int) -> (first: Int, p95: Int, bytes: Int64, repaired: Int) {
        let firstStart = Date()
        let first = index.listing(for: target, limit: DiskIndex.maxFiles, isCancelled: { false })
        let firstMs = Int(Date().timeIntervalSince(firstStart) * 1000)
        var timings: [Int] = []
        for _ in 0..<max(1, repeats) {
            let start = Date()
            _ = index.listing(for: target, limit: DiskIndex.maxFiles, isCancelled: { false })
            timings.append(Int(Date().timeIntervalSince(start) * 1000))
        }
        timings.sort()
        let p95 = timings[min(timings.count - 1, Int(Double(timings.count) * 0.95))]
        return (firstMs, p95, first?.totalBytes ?? -1, first?.repaired ?? 0)
    }

    let rootTiming = measure(path, repeats: 9)
    let libraryPath = path + "/Library"
    var libraryTiming: (first: Int, p95: Int, bytes: Int64, repaired: Int)? = nil
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: libraryPath, isDirectory: &isDir), isDir.boolValue {
        libraryTiming = measure(libraryPath, repeats: 9)
    }

    let node = index.node(for: path)
    let fileBytes = index.fileSizeBytes
    let ok = built && node != nil && node!.bytes == walk.totalBytes && node!.files == walk.totalFiles

    emitSelfTestJSON([
        "mode": "disk-index-bench",
        "ok": ok,
        "path": path,
        "buildMs": buildMs,
        "collectMs": index.lastCollectMs,
        "collectLoopMs": index.lastCollectLoopMs,
        "collectSortMs": index.lastCollectSortMs,
        "collectPropagateMs": index.lastCollectPropagateMs,
        "finalizeMs": index.lastFinalizeMs,
        "saveMs": index.lastSaveMs,
        "walkMs": walkMs,
        "walkMs2": walkMs2,
        "buildMs2": buildMs2,
        "withinBudget": Double(buildMs) <= Double(walkMs) * 1.3 + 500,
        "withinBudgetWarm": Double(buildMs2) <= Double(walkMs2) * 1.3 + 500,
        "built2": built2,
        "recordCount": index.recordCount,
        "fileBytes": fileBytes,
        "walkBytes": walk.totalBytes,
        "walkFiles": walk.totalFiles,
        "indexBytes": node?.bytes ?? -1,
        "indexFiles": node?.files ?? -1,
        "parity": node?.bytes == walk.totalBytes && node?.files == walk.totalFiles,
        "truncated": index.truncated,
        "rootFirstMs": rootTiming.first,
        "rootP95Ms": rootTiming.p95,
        "rootBytes": rootTiming.bytes,
        "rootRepaired": rootTiming.repaired,
        "libraryFirstMs": libraryTiming?.first ?? -1,
        "libraryP95Ms": libraryTiming?.p95 ?? -1,
        "libraryBytes": libraryTiming?.bytes ?? -1,
        "libraryRepaired": libraryTiming?.repaired ?? -1,
    ])
}

// MARK: - disk-index-seed（给 GUI 截图预建索引，只写 /tmp）

private func runSelfTestDiskIndexSeed() {
    let env = ProcessInfo.processInfo.environment
    let path = DiskIndex.canonical(env["OTTER_DISK_PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory())
    let outPath = env["OTTER_DISK_INDEX_PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp/otter-index-seed.bin"
    let index = DiskIndex(fileURL: URL(fileURLWithPath: outPath), rootPath: path)
    let built = index.buildSynchronously(limit: DiskIndex.maxFiles,
                                         isCancelled: { false }, onProgress: { _, _ in })
    emitSelfTestJSON([
        "mode": "disk-index-seed",
        "ok": built,
        "path": path,
        "file": outPath,
        "recordCount": index.recordCount,
        "fileBytes": index.fileSizeBytes,
    ])
}

// MARK: - trend-seed（给 GUI 截图造 30 天趋势文件，只写 /tmp）

private func runSelfTestTrendSeed() {
    let env = ProcessInfo.processInfo.environment
    let outPath = env["OTTER_TREND_PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp/otter-trend-seed.bin"
    let gb = 1024.0 * 1024 * 1024
    var fs = statfs()
    let total: Int64
    if statfs("/", &fs) == 0 {
        total = Int64(fs.f_blocks) * Int64(fs.f_bsize)
    } else {
        total = Int64(460 * gb)
    }
    let days = 30
    let now = Date()
    var snapshots: [DiskTrendSnapshot] = []
    for day in 0..<days {
        let date = now.addingTimeInterval(Double(day - (days - 1)) * 86_400)
        // 30 天净增 10GB/天：free 从 400GB 降到 110GB，约 11 天后触及 5GB 安全余量。
        let free = (400.0 - Double(day) * 10.0) * gb
        let dirs: [(path: String, bytes: Int64)] = [
            ("~/Library/Developer", Int64(60 * gb + Double(day) * 8.5 * gb)),
            ("~/Library/Caches", Int64(12 * gb + Double(day) * 1.0 * gb)),
            ("~/Code", Int64(80 * gb + Double(day) * 0.5 * gb)),
            ("~/Documents", Int64(6 * gb + Double(day) * 0.05 * gb)),
            ("~/Downloads", Int64(3 * gb)),
        ]
        snapshots.append(DiskTrendSnapshot(date: date, freeBytes: Int64(free),
                                           purgeableBytes: Int64(4.2 * gb),
                                           totalBytes: total, dirs: dirs))
    }
    let store = DiskTrendStore(fileURL: URL(fileURLWithPath: outPath))
    let saved = store.save(snapshots)
    let analysis = DiskTrendStore.analyze(store.load(), now: now)
    emitSelfTestJSON([
        "mode": "trend-seed",
        "ok": saved && analysis != nil,
        "file": outPath,
        "days": days,
        "stable": analysis?.stable ?? true,
        "daysToFull": analysis?.daysToFull ?? -1,
        "growthPerDay": analysis?.usedGrowthPerDay ?? -1,
        "top": analysis?.contributions.first?.path ?? "",
    ])
}

// MARK: - disk-cache（下钻缓存的生产路径：scan → drill → goUp → rescan）

/// 直接驱动 DiskViewModel（与 UI 同一条代码路径）：根目录扫描时顺手缓存子目录聚合，
/// 下钻/返回命中缓存应立即返回（isScanning 不启动、servedFromCache=true）；
/// 显式重扫会失效当前子树并重新扫描。只写 /tmp fixture，不碰真实用户目录。
private func runSelfTestDiskCache() {
    let fm = FileManager.default
    let root = "/tmp/otter-disk-cache-ui-fixture"
    try? fm.removeItem(atPath: root)
    try? fm.createDirectory(atPath: root + "/Alpha/sub", withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: root + "/Beta", withIntermediateDirectories: true)
    fm.createFile(atPath: root + "/Alpha/a.bin", contents: Data(count: 300_000))
    fm.createFile(atPath: root + "/Alpha/sub/b.bin", contents: Data(count: 200_000))
    fm.createFile(atPath: root + "/Beta/c.bin", contents: Data(count: 100_000))
    defer { try? fm.removeItem(atPath: root) }

    /// 泵主 RunLoop 等 UI 状态收敛（DiskViewModel 的回调都在主队列）。
    func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    let model = DiskViewModel()
    model.scan(root)
    guard waitUntil(20, { !model.isScanning && model.hasScanned }) else {
        emitSelfTestJSON(["mode": "disk-cache", "ok": false, "error": "根目录扫描超时"])
        return
    }
    let rootEntries = model.entries.count
    guard let alpha = model.entries.first(where: { $0.name == "Alpha" }) else {
        emitSelfTestJSON(["mode": "disk-cache", "ok": false, "error": "根目录未列出 Alpha",
                          "rootEntries": rootEntries])
        return
    }

    let drillStart = Date()
    model.drill(alpha)
    let drillSettled = waitUntil(5, { !model.isScanning })
    let drillMs = Int(Date().timeIntervalSince(drillStart) * 1000)
    let drillFromCache = model.servedFromCache
    let alphaEntries = model.entries.count

    let backStart = Date()
    model.goUp()
    let backSettled = waitUntil(5, { !model.isScanning })
    let backMs = Int(Date().timeIntervalSince(backStart) * 1000)
    let backFromCache = model.servedFromCache
    let backEntries = model.entries.count

    // 显式重扫：先失效子树再重扫，结果不能再标「来自缓存」。
    model.rescan()
    _ = waitUntil(20, { !model.isScanning })
    let rescannedFromCache = model.servedFromCache
    let rescanEntries = model.entries.count

    let hits = model.cache.hits
    let misses = model.cache.misses
    model.leaveSection()
    let clearedCache = model.cache.nodeCount == 0

    let ok = rootEntries >= 2 && alphaEntries >= 2
        && drillSettled && backSettled
        && drillFromCache && backFromCache
        && !rescannedFromCache
        && rescanEntries == rootEntries
        && hits >= 2
        && clearedCache

    emitSelfTestJSON([
        "mode": "disk-cache",
        "ok": ok,
        "root": root,
        "rootEntries": rootEntries,
        "alphaEntries": alphaEntries,
        "backEntries": backEntries,
        "drillFromCache": drillFromCache,
        "backFromCache": backFromCache,
        "drillMs": drillMs,
        "backMs": backMs,
        "rescannedFromCache": rescannedFromCache,
        "rescanEntries": rescanEntries,
        "cacheHits": hits,
        "cacheMisses": misses,
        "cacheClearedOnLeave": clearedCache,
    ])
}

// MARK: - menubar-image（把真实菜单栏标题离屏渲染成 PNG）

/// 本机 screencapture 取不到系统菜单栏（隐藏菜单栏 / 远程会话下菜单栏不进截图，
/// 状态项也不是独立可截窗口），所以把**真实渲染路径**的菜单栏标题离屏画成 PNG：
/// 用的是 StatusBarController.fixedWidth + previewAttributed（与线上同一套预算/降级/字体/颜色）。
private func runSelfTestMenuBarImage() {
    let dir = ProcessInfo.processInfo.environment["OTTER_SNAPSHOT_DIR"] ?? "/tmp/otter-menubar-image"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

    var metrics = SystemMetrics.zero
    metrics.isReady = true
    metrics.cpuPercent = 42
    metrics.memUsedPercent = 61
    metrics.diskUsedPercent = 18
    metrics.upBytesPerSec = 820 * 1024
    metrics.downBytesPerSec = 1.5 * 1024 * 1024

    let cases: [(name: String, kinds: [MetricKind], style: MenuBarStyle)] = [
        ("combined-cpu-mem", [.cpu, .mem], MenuBarStyle.combined),
        ("combined-three", [.cpu, .mem, .disk], MenuBarStyle.combined),
        ("value-cpu-mem", [.cpu, .mem], MenuBarStyle.value),
        ("label-cpu-mem", [.cpu, .mem], MenuBarStyle.label),
    ]

    var files: [String] = []
    var widths: [String: Int] = [:]
    let previous = NSApp.appearance
    for dark in [false, true] {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        for item in cases {
            let appearanceName = dark ? "dark" : "light"
            guard let attributed = StatusBarController.previewAttributed(kinds: item.kinds,
                                                                        style: item.style,
                                                                        metrics: metrics) else { continue }
            let titleSize = attributed.size()
            let height: CGFloat = 24
            let padding: CGFloat = 8
            let width = ceil(titleSize.width) + padding * 2
            let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
                // 菜单栏底色（浅色/深色两种系统观感下的近似值，仅用于截图对比）
                (dark ? NSColor(srgbRed: 0.13, green: 0.13, blue: 0.14, alpha: 1)
                      : NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1)).setFill()
                rect.fill()
                attributed.draw(at: NSPoint(x: padding, y: (height - titleSize.height) / 2))
                return true
            }
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { continue }
            let name = "menubar-\(item.name)-\(appearanceName).png"
            let path = dir + "/" + name
            try? png.write(to: URL(fileURLWithPath: path))
            files.append(name)
            widths["\(item.name)-\(appearanceName)"] = Int(width.rounded())
        }
    }
    NSApp.appearance = previous

    // 宽度预算降级链（D17）：给一个很窄的预算，必须按既有策略丢掉尾部指标而不是溢出。
    let tightBudget: CGFloat = 70
    let tight = StatusBarController.fittedTitle(kinds: [.cpu, .mem, .disk],
                                                trend: nil,
                                                metrics: metrics,
                                                labelColor: MenuBarGlyph.currentLabelColor(),
                                                colorByLoad: false,
                                                style: MenuBarStyle.combined,
                                                budget: tightBudget)
    let fullWidth = StatusBarController.fixedWidth(kinds: [.cpu, .mem, .disk],
                                                   style: MenuBarStyle.combined,
                                                   showIcon: false)

    emitSelfTestJSON([
        "mode": "menubar-image",
        "ok": files.count == cases.count * 2,
        "dir": dir,
        "files": files,
        "widths": widths,
        "budget": Int(ShellPrefs.menuBarWidthBudget),
        "combinedTitle": MenuBarFormat.compactTitle(ids: ["cpu", "mem"], metrics: metrics,
                                                    order: Prefs.shared.menuBarOrder),
        "downgradeTitle": tight?.string ?? "",
        "downgradeBudget": Int(tightBudget),
        "combinedFixedWidth": Int(fullWidth),
    ])
}

// MARK: - 输出工具

/// 等待一次带 completion 的异步回调（自测专用，超时返回 nil）。
func waitForAsync<T>(timeout: TimeInterval,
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

/// 把内部生成的 JSON 字符串归一化后统一输出（保证键排序 + 尊重 OTTER_SELFTEST_OUT）。
private func emitSelfTestRawJSON(_ raw: String) {
    guard let data = raw.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        emitSelfTestJSON(["mode": "unknown", "ok": false, "error": "自测 JSON 解析失败"])
        return
    }
    emitSelfTestJSON(object)
}

func roundTo(_ value: Double, _ places: Int) -> Double {
    let scale = pow(10.0, Double(places))
    return (value * scale).rounded() / scale
}

/// 打印一行 JSON（键排序保证可复现），并在 OTTER_SELFTEST_OUT 指定时落盘。
func emitSelfTestJSON(_ dictionary: [String: Any]) {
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

// MARK: - sentinel-demo（通知样式截图用：只发一条示例通知，不改任何状态）

/// 用生产文案格式发一条「基线偏差」通知，停留若干秒供 `screencapture` 抓横幅。
/// 仅 OTTER_SELFTEST=sentinel-demo 时使用；不读进程、不写偏好。
private func runSelfTestSentinelDemo() {
    let alert = ProcessSentinel.makeProcessAlert(name: "Google Chrome",
                                                 pid: 0,
                                                 instant: 18.4,
                                                 p95: 1.2,
                                                 ratio: 15.3,
                                                 sigma: 4.2,
                                                 step: true,
                                                 sustained: 34)
    Notifications.shared.post(title: alert.title, body: alert.body)
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { exit(0) }
    RunLoop.main.run(until: Date().addingTimeInterval(10))
    exit(0)
}

// MARK: - daily-notify（日报通知样式截图用）

/// 用生产模板生成一条双语日报，按当前语言发一条系统通知，停留供截图。
/// 仅 OTTER_SELFTEST=daily-notify 使用；素材为合成值，不读用户趋势/日志、不写偏好。
private func runSelfTestDailyNotifyDemo() {
    let gb: Int64 = 1024 * 1024 * 1024
    let now = Date()
    let snapshots = [
        DiskTrendSnapshot(date: now.addingTimeInterval(-86_400),
                          freeBytes: 100 * gb, purgeableBytes: 0, totalBytes: 500 * gb,
                          dirs: [("~/Library/Developer/Xcode", 10 * gb)]),
        DiskTrendSnapshot(date: now, freeBytes: 100 * gb - Int64(1.2 * Double(gb)),
                          purgeableBytes: 0, totalBytes: 500 * gb,
                          dirs: [("~/Library/Developer/Xcode", 10 * gb + Int64(1.2 * Double(gb)))]),
    ]
    let entries = [
        SentinelLogEntry(at: now.addingTimeInterval(-3600), kind: "proc_baseline",
                         subject: "Google Chrome", usual: 2.1, current: 18.4),
        SentinelLogEntry(at: now.addingTimeInterval(-7200), kind: "proc_baseline",
                         subject: "Google Chrome", usual: 2.0, current: 17.9),
        SentinelLogEntry(at: now.addingTimeInterval(-10800), kind: "proc_baseline",
                         subject: "Google Chrome", usual: 2.0, current: 22.1),
    ]
    let context = DailyReportContext.make(snapshots: snapshots, entries: entries,
                                          analysis: nil, now: now)
    let drafts = DailyReportEngine.renderBilingual(context, seed: 20_261_211)
    let record = DailyReportRecord(createdAt: now, linesZh: drafts.zh.lines, linesEn: drafts.en.lines)
    let english = L10n.isEnglish
    Notifications.shared.post(title: record.title(for: english),
                              body: record.body(for: english), section: "disk")
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { exit(0) }
    RunLoop.main.run(until: Date().addingTimeInterval(10))
    exit(0)
}
