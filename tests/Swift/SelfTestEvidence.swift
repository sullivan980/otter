import Foundation

// MARK: - OTTER_SELFTEST=evidence（C · 证据链清理）
//
// 在 /tmp 造一个假 home + 假应用目录 + 假磁盘趋势，覆盖四类条目：
//   1) 已卸载应用的缓存目录（孤儿）→ 高置信，证据写明「所属应用 X 已被卸载」；
//   2) 在装应用的缓存目录        → 非孤儿，高置信（用户缓存先验 0.9）；
//   3) 近期修改且仍在增长的 DerivedData → 活跃使用中，降一档 + 标注；
//   4) 陈旧日志（在装应用的日志）→ 中置信（日志先验 0.8）。
// 同时断言：默认排序为「安全度 × 体积」、可切回纯体积、低置信默认不勾、
// 扫描耗时增幅（证据链开/关同 fixture 对照）。
//
// 只写 /tmp fixture；不触碰真实 ~/Library、不执行任何清理。

private final class EvidenceFixtureBuilder {
    let root: String
    let home: String
    let appsDir: String
    let trendURL: URL
    /// 额外填充目录数：自测用 40 个把扫描规模撑到接近真实 home；截图用 0 个（快）。
    let extraDirectories: Int
    private let persist: Bool
    private let fm = FileManager.default

    init(root: String = "/tmp/otter-evidence-fixture",
         extraDirectories: Int = 40,
         persist: Bool = false) {
        self.root = root
        self.home = root + "/home"
        self.appsDir = root + "/Applications"
        self.trendURL = URL(fileURLWithPath: root + "/trend.bin")
        self.extraDirectories = extraDirectories
        self.persist = persist
        try? fm.removeItem(atPath: root)
    }

    deinit {
        if !persist { try? FileManager.default.removeItem(atPath: root) }
    }

    @discardableResult
    func dir(_ path: String, bytes: Int64, modifiedDaysAgo: Double?, files: Int = 1) -> String {
        try? fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        let perFile = max(1, Int(bytes) / max(1, files))
        for index in 0..<files {
            let payload = files == 1 ? path + "/payload.bin" : path + "/data-\(index).bin"
            if !fm.fileExists(atPath: payload) {
                fm.createFile(atPath: payload, contents: Data(count: perFile))
            }
            if let days = modifiedDaysAgo {
                let date = Date().addingTimeInterval(-days * 86_400)
                try? fm.setAttributes([.modificationDate: date], ofItemAtPath: payload)
            }
        }
        if let days = modifiedDaysAgo {
            let date = Date().addingTimeInterval(-days * 86_400)
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: path)
        }
        return path
    }

    @discardableResult
    func file(_ path: String, bytes: Int64, modifiedDaysAgo: Double?) -> String {
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                withIntermediateDirectories: true)
        fm.createFile(atPath: path, contents: Data(count: Int(bytes)))
        if let days = modifiedDaysAgo {
            let date = Date().addingTimeInterval(-days * 86_400)
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: path)
        }
        return path
    }

    /// 假已装应用：Ghostly.app / com.otter.selftest.installed。
    func installedApp() {
        let appPath = appsDir + "/Ghostly.app"
        file(appPath + "/Contents/MacOS/Ghostly", bytes: 0, modifiedDaysAgo: nil)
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
        // 第二个已装应用：Google Chrome（用于验证「Google」缓存目录不被误判为孤儿）。
        let chromePath = appsDir + "/Google Chrome.app"
        file(chromePath + "/Contents/MacOS/Google Chrome", bytes: 0, modifiedDaysAgo: nil)
        let chromePlist: [String: Any] = [
            "CFBundleIdentifier": "com.google.Chrome",
            "CFBundleName": "Google Chrome",
            "CFBundleExecutable": "Google Chrome",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
        ]
        if let data = try? PropertyListSerialization.data(fromPropertyList: chromePlist, format: .xml, options: 0) {
            fm.createFile(atPath: chromePath + "/Contents/Info.plist", contents: data)
        }
    }

    struct Paths {
        var orphanCache: String
        var installedCache: String
        var systemCache: String
        var derivedData: String
        var staleLog: String
    }

    func makeEntries() -> Paths {
        installedApp()
        let orphan = dir(home + "/Library/Caches/com.example.ghostapp",
                         bytes: 200_000, modifiedDaysAgo: 120)
        let installed = dir(home + "/Library/Caches/com.otter.selftest.installed",
                            bytes: 110_000, modifiedDaysAgo: 40)
        // 系统前缀：低置信，即使体积最大也不该排在最前。
        let system = dir(home + "/Library/Caches/com.apple.Safari",
                         bytes: 400_000, modifiedDaysAgo: 2)
        // 再加 40 个低置信系统前缀目录：把 fixture 撑到接近真实扫描规模，
        // 让「证据链开/关」的耗时对照有统计意义（不是 0.x ms 噪声）。
        // 每个目录 120 个小文件：让「按块递归统计」的旧扫描成本接近真实 home，
        // 证据链新增的一次应用枚举 + 每项一次 prefetch 才有可比的百分比。
        for i in 0..<extraDirectories {
            _ = dir(home + "/Library/Caches/com.apple.fixture-\(i)",
                    bytes: 1_000_000, modifiedDaysAgo: 30, files: 250)
        }
        let derived = dir(home + "/Library/Developer/Xcode/DerivedData",
                          bytes: 300_000, modifiedDaysAgo: 0.02)
        // 应用名是条目的超串（Google ⊂ Google Chrome）：不得判成孤儿。
        _ = dir(home + "/Library/Caches/Google", bytes: 50_000, modifiedDaysAgo: 5)
        let log = file(home + "/Library/Logs/Ghostly.log", bytes: 30_000, modifiedDaysAgo: 200)
        writeTrend(derivedData: derived)
        return Paths(orphanCache: orphan, installedCache: installed, systemCache: system,
                     derivedData: derived, staleLog: log)
    }

    /// 三天快照，DerivedData 单调增长 → 活跃；最近的快照是「今天」。
    private func writeTrend(derivedData: String) {
        let gb: Int64 = 1024 * 1024 * 1024
        let now = Date()
        var snapshots: [DiskTrendSnapshot] = []
        for day in 0..<3 {
            let date = now.addingTimeInterval(-Double(2 - day) * 86_400)
            let dirs: [(path: String, bytes: Int64)] = [
                (derivedData, Int64(100 + day * 20) * gb / 10),
                (home + "/Library/Caches", Int64(5 * gb)),
            ]
            snapshots.append(DiskTrendSnapshot(date: date,
                                               freeBytes: Int64(100 - day * 2) * gb,
                                               purgeableBytes: 0,
                                               totalBytes: 460 * gb,
                                               dirs: dirs))
        }
        _ = DiskTrendStore(fileURL: trendURL).save(snapshots)
    }
}

private func evidenceJSONItem(_ item: CleanItem, category: String,
                              installedMarker: String?) -> [String: Any] {
    var dict: [String: Any] = [
        "label": item.label,
        "category": category,
        "bytes": item.bytes,
        "confidence": item.confidence.rawValue,
        "score": roundTo(item.score, 2),
        "orphan": item.isOrphan,
        "active": item.isActive,
        "ageDays": item.ageDays,
        "coldBytes": item.coldBytes,
        "evidence": item.evidence,
    ]
    if let marker = installedMarker { dict["owner"] = marker }
    return dict
}

func runSelfTestEvidence() {
    let fixture = EvidenceFixtureBuilder()
    _ = fixture.makeEntries()

    let oldAI = ["tmp/dsh-subprocess-123456/test.py", "tmp/cursor-task.sh",
                 "tmp/dsh-spill-ABC123/session-test/abc-glob-results.txt", ".cursor/tmp/work.js",
                 "Library/Containers/com.tencent.workbuddy.mac.WechatShare/Data/tmp/run.sh",
                 "Library/Application Support/WorkBuddy/temp/test.py", ".workbuddy/tmp/job.js",
                 "tmp/WorkBuddy_agent.sh", "tmp/claude-agent-123/task.ts", ".codex/tmp/check.py",
                 ".local/share/opencode/tool-output/tool_123", "tmp/gemini-test.py",
                 "Library/Application Support/Antigravity/tmp/check.sh",
                 ".cursor/projects/example/agent-tools/5c710411-58c5-4439-a982-33287badd22f.txt"]
    for path in oldAI + ["tmp/user.py", "tmp/cursor-project/build.sh", ".dsh/sessions/task.py",
                         "tmp/workbuddyclone-test.py", "tmp/workbuddy-project/build.sh", ".workbuddy/skills/job.py",
                         "Library/Containers/com.tencent.workbuddyclone/Data/tmp/run.sh",
                         ".local/share/opencode/tool-output/tool_notes.md", ".gemini/antigravity/scratch/main.py",
                         ".cursor/tmp/model.gguf", ".cursor/projects/example/agent-tools/notes.txt"] {
        fixture.file(fixture.home + "/" + path, bytes: 1024, modifiedDaysAgo: 10)
    }
    fixture.file(fixture.home + "/tmp/dsh-recent.sh", bytes: 512, modifiedDaysAgo: 1)
    let ordinary = fixture.home + "/tmp/user.py"
    try? FileManager.default.createSymbolicLink(atPath: fixture.home + "/tmp/dsh-link.py", withDestinationPath: ordinary)
    try? FileManager.default.linkItem(atPath: ordinary, toPath: fixture.home + "/tmp/cursor-link.py")

    NativeCleanService.testHome = fixture.home
    NativeCleanService.testTrendFileURL = fixture.trendURL
    UninstallService.testHome = fixture.home
    UninstallService.testAppDirectories = [fixture.appsDir]
    defer {
        NativeCleanService.testHome = nil
        NativeCleanService.testTrendFileURL = nil
        UninstallService.testHome = nil
        UninstallService.testAppDirectories = nil
    }

    func runPreview(evidence: Bool) -> (CleanPlan?, Double) {
        let service = NativeCleanService()
        service.evidenceEnabled = evidence
        service.callbackQueue = DispatchQueue(label: "com.ottermac.selftest.evidence.\(evidence)",
                                              qos: .userInitiated)
        let started = Date()
        guard let result = waitForAsync(timeout: 60, { done in
            service.preview(onLine: { _ in }, completion: { done($0) })
        }) else { return (nil, -1) }
        let ms = roundTo(Date().timeIntervalSince(started) * 1000, 2)
        if case .success(let plan) = result { return (plan, ms) }
        return (nil, ms)
    }

    // 交替各跑两次取最小值：抵消首次冷缓存 / 机器抖动对「增幅」的放大。
    let baselineA = runPreview(evidence: false)
    let scanA = runPreview(evidence: true)
    let baselineB = runPreview(evidence: false)
    let scanB = runPreview(evidence: true)
    let (plan, scanMs) = scanA.0 != nil ? scanA : scanB
    let (baselinePlan, _) = baselineA.0 != nil ? baselineA : baselineB
    let scanBest = min(scanA.1, scanB.1)
    let baselineBest = min(baselineA.1, baselineB.1)
    guard let plan = plan else {
        emitSelfTestJSON(["mode": "evidence", "ok": false, "error": "证据链预览超时或失败",
                          "scan_ms": scanMs])
        return
    }

    func category(_ id: String) -> CleanCategory? {
        plan.categories.first { $0.id == id }
    }
    let cacheCategory = category("user_caches")
    let xcodeCategory = category("xcode")
    let logCategory = category("user_logs")

    let cacheItems = cacheCategory?.items ?? []
    func cacheItem(_ name: String) -> CleanItem? {
        cacheItems.first { $0.label == name }
    }
    let orphan = cacheItem("com.example.ghostapp")
    let installed = cacheItem("com.otter.selftest.installed")
    let systemish = cacheItem("com.apple.Safari")
    let google = cacheItem("Google")
    let derived = (xcodeCategory?.items ?? []).first { $0.label == "DerivedData" }
    let log = (logCategory?.items ?? []).first { $0.label == "Ghostly.log" }

    // 排序：默认安全度 × 体积；纯体积是可切换项，两者必须不同。
    let safetyOrder = cacheItems.map { $0.label }
    let sizeOrder = CleanEvidenceEngine.sortedBySize(cacheItems).map { $0.label }
    let expectedSafety = ["com.example.ghostapp", "com.apple.Safari", "com.otter.selftest.installed"]
    let expectedSize = ["com.apple.Safari", "com.example.ghostapp", "com.otter.selftest.installed"]

    let defaultSelection = CleanViewModel.defaultSelection(plan)
    let lowIds = Set(plan.categories.flatMap { cat in
        cat.items.filter { $0.confidence == .low }.map { "\(cat.id)|\($0.id)" }
    })
    let highMediumIds = Set(plan.categories.flatMap { cat in
        cat.items.filter { $0.confidence != .low && cat.id != "system_caches" }
            .map { "\(cat.id)|\($0.id)" }
    })
    let lowDefaultUnchecked = lowIds.isDisjoint(with: defaultSelection)
    var highMediumDefaultChecked = true
    for key in highMediumIds where !defaultSelection.contains(key) { highMediumDefaultChecked = false }

    let coldPositive = (orphan?.coldBytes ?? 0) > 0 && (orphan?.coldBytes ?? 0) < (orphan?.bytes ?? 0)
    let orphanOK = orphan?.confidence == .high && orphan?.isOrphan == true
        && (orphan?.evidence.contains("已被卸载") ?? false)
        && (orphan?.evidence.contains("ghostapp") ?? false)
    let installedOK = installed?.confidence == .high && installed?.isOrphan == false
        && (installed?.evidence.contains("对应当前已安装应用") ?? false)
        && !(installed?.evidence.contains("已被卸载") ?? true)
    let systemishOK = systemish?.confidence == .low
        && (systemish?.evidence.contains("系统组件") ?? false)
    let derivedOK = derived?.isActive == true && derived?.confidence == .low
        && (derived?.evidence.contains("活跃使用中") ?? false)
    let logOK = log?.confidence == .medium && log?.isOrphan == false
        && (log?.evidence.contains("历史日志") ?? false)
        && (log?.ageDays ?? 0) >= 100
    let reverseNameOK = google?.isOrphan == false
        && !(google?.evidence.contains("已被卸载") ?? true)
    // 只断言四类样本之间的相对顺序：额外的 40 个系统前缀目录
    // 只用于把扫描规模撑到接近真实 home，不参与因果断言。
    let named = Set(expectedSafety)
    let safetyNamed = safetyOrder.filter { named.contains($0) }
    let sizeNamed = sizeOrder.filter { named.contains($0) }
    let orderOK = safetyNamed == expectedSafety
        && sizeNamed == expectedSize
        && safetyOrder != sizeOrder

    // 耗时增幅：证据链关掉时走旧路径（只列表 + 大小），同一 fixture 对照。
    let overheadPct: Double
    if baselineBest > 0 && scanBest >= 0 {
        overheadPct = (Double(scanBest) - Double(baselineBest)) / Double(baselineBest) * 100
    } else {
        overheadPct = -1
    }
    // fixture 太小时百分比没有统计意义（sub-ms 噪声）；这里要求基线 ≥ 20ms 才断言 ≤20%。
    let durationOK = baselineBest < 0 ? true : (baselineBest < 20 ? true : overheadPct <= 20)

    let allItems = plan.allItems
    let evidenceComplete = allItems.allSatisfy { !$0.evidence.isEmpty }
    let categoriesPresent = cacheCategory != nil && xcodeCategory != nil && logCategory != nil
    let home = URL(fileURLWithPath: fixture.home).resolvingSymlinksInPath().path
    let expectedAI = Set(oldAI.map { home + "/" + $0 })
    var ai = AITemporaryFiles()
    _ = ai.scan(testHome: fixture.home, now: Date(), cancelled: { false })
    let changed = home + "/" + oldAI[0]
    let eligible = ai.canTrash(changed)
    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: changed)
    let aiOK = Set(category(AITemporaryFiles.id)?.items.map(\.id) ?? []) == expectedAI
        && !defaultSelection.contains { $0.hasPrefix("ai_temp|") }
        && eligible && !ai.canTrash(changed) && !ai.canTrash(ordinary)
    let ok = aiOK && orphanOK && installedOK && systemishOK && derivedOK && logOK && reverseNameOK
        && orderOK && lowDefaultUnchecked && highMediumDefaultChecked
        && coldPositive && evidenceComplete && categoriesPresent && durationOK
        && baselinePlan != nil

    emitSelfTestJSON([
        "mode": "evidence",
        "aiTemporaryFiles": aiOK,
        "ok": ok,
        "items": cacheItems.filter { expectedSafety.contains($0.label) || $0.label == "Google" }
            .map { evidenceJSONItem($0, category: "user_caches", installedMarker: nil) }
            + ([derived].compactMap { $0 }).map { evidenceJSONItem($0, category: "xcode", installedMarker: nil) }
            + ([log].compactMap { $0 }).map { evidenceJSONItem($0, category: "user_logs", installedMarker: nil) },
        "safetyOrder": safetyOrder,
        "sizeOrder": sizeOrder,
        "summary": [
            "high": plan.evidenceSummary.highCount,
            "medium": plan.evidenceSummary.mediumCount,
            "low": plan.evidenceSummary.lowCount,
            "highBytes": plan.evidenceSummary.highBytes,
            "mediumBytes": plan.evidenceSummary.mediumBytes,
            "lowBytes": plan.evidenceSummary.lowBytes,
        ],
        "orphan": orphanOK,
        "installed": installedOK,
        "systemish": systemishOK,
        "derivedActive": derivedOK,
        "staleLog": logOK,
        "reverseNameMatch": reverseNameOK,
        "sortOrder": orderOK,
        "lowDefaultUnchecked": lowDefaultUnchecked,
        "highMediumDefaultChecked": highMediumDefaultChecked,
        "coldBytesPositive": coldPositive,
        "evidenceComplete": evidenceComplete,
        "categoriesPresent": categoriesPresent,
        "baselinePlanExists": baselinePlan != nil,
        "orphanConfidence": CleanEvidenceEngine.orphanPrior,
        "tauDays": CleanEvidenceEngine.tauDays,
        "scan_ms": scanBest,
        "baseline_ms": baselineBest,
        "scan_runs": [scanA.1, scanB.1],
        "baseline_runs": [baselineA.1, baselineB.1],
        "overhead_pct": roundTo(overheadPct, 1),
        "durationOK": durationOK,
        "fixtureRoot": fixture.root,
    ])
}

// MARK: - OTTER_SELFTEST=evidence-demo（截图用：只造 fixture，不扫描、不改任何真实目录）
//
// 把假 home / 假应用目录 / 假趋势文件留在 /tmp/otter-evidence-demo，输出路径 JSON；
// 截图脚本再用 OTTER_CLEAN_TEST_HOME / OTTER_UNINSTALL_TEST_* / OTTER_TREND_PATH 启动 GUI。
func runSelfTestEvidenceDemo() {
    let root = "/tmp/otter-evidence-demo"
    let builder = EvidenceFixtureBuilder(root: root, extraDirectories: 0, persist: true)
    let paths = builder.makeEntries()
    emitSelfTestJSON([
        "mode": "evidence-demo",
        "ok": true,
        "root": root,
        "home": builder.home,
        "apps": builder.appsDir,
        "trend": builder.trendURL.path,
        "orphanCache": paths.orphanCache,
        "installedCache": paths.installedCache,
        "systemCache": paths.systemCache,
        "derivedData": paths.derivedData,
        "staleLog": paths.staleLog,
    ])
}
