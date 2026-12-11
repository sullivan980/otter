import Foundation
import Darwin

// MARK: - OTTER_SELFTEST=action（D · 告警即处置）
//
// 纯逻辑验收，不真发通知、不执行任何处置：
//   1. 合成磁盘告警 → 上下文含 days-left 与 TOP3 增长目录（per-dir delta 归因）；
//   2. 合成哨兵进程告警 → 上下文含「平常 p95 vs 当前 + 持续时长 + pid」；
//   3. 内存类 → 现状快照（占用率 / 已用 / 总量 / TOP 进程）；
//   4. 带参深链解析：otter://clean?preselect=high、otter://hud?focus=<pid>；
//   5. 冷启动守卫：state 未装配时只暂存一条路由，消费一次、重复消费 no-op；
//   6. 通知动作只做导航：安全清理 → 预览态预勾高置信，定位进程 → HUD 聚焦，
//      没有任何 action 直接删除/杀进程（isDestructive 全为 false）。

func runSelfTestAction() {
    let gb = 1024.0 * 1024 * 1024
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    var metrics = SystemMetrics.zero
    metrics.cpuPercent = 91.5
    metrics.memUsedPercent = 88.0
    metrics.memUsedBytes = 13 * 1024 * 1024 * 1024
    metrics.memTotalBytes = 16 * 1024 * 1024 * 1024
    metrics.diskUsedPercent = 92.0
    metrics.topProcesses = [
        TopProcess(id: 4242, name: "Google Chrome", cpuPercent: 18.4, memBytes: 2 * 1024 * 1024 * 1024),
        TopProcess(id: 77, name: "Xcode", cpuPercent: 9.1, memBytes: 1024 * 1024 * 1024),
        TopProcess(id: 9, name: "WindowServer", cpuPercent: 4.2, memBytes: 512 * 1024 * 1024),
    ]
    metrics.isReady = true

    // 1) 磁盘类：days-left + TOP3 增长目录。
    let analysis = DiskTrendAnalysis(
        windowDays: 7, pointCount: 8,
        slopePerDay: -2 * gb, noiseFloor: gb * 0.1, r2: 0.91, stable: false,
        daysToFull: 6.5, daysLow: 4.2, daysHigh: 9.8,
        usedGrowthPerDay: 2 * gb,
        contributions: [
            DiskTrendContribution(path: "~/Library/Caches", deltaBytes: Int64(3 * gb), share: 0.5),
            DiskTrendContribution(path: "~/Library/Developer", deltaBytes: Int64(2 * gb), share: 0.33),
            DiskTrendContribution(path: "~/Downloads", deltaBytes: Int64(1 * gb), share: 0.17),
        ],
        latestFree: Int64(20 * gb), latestTotal: Int64(460 * gb), latestPurgeable: 0,
        latestDate: now, firstSnapshotDate: now.addingTimeInterval(-7 * 86_400),
        curve: [])
    let diskEvent = AlertEvent(kind: "disk",
                               title: L("磁盘空间不足", "Low Disk Space"),
                               body: L("磁盘占用持续高于 90%", "Disk usage has stayed above 90%"))
    let diskContext = AlertContextBuilder.context(for: diskEvent, metrics: metrics,
                                                  analysis: analysis, now: now)
    let diskJSON = diskContext.dictionary()["disk"] as? [String: Any] ?? [:]
    let diskGrowth = diskJSON["topGrowth"] as? [[String: Any]] ?? []
    let diskOK = diskContext.kind == .disk
        && diskContext.disk?.daysLeft == 6.5
        && diskGrowth.count == 3
        && (diskGrowth.first?["path"] as? String) == "~/Library/Caches"
        && diskContext.section == "clean"
        && diskContext.actionCategory == AlertActionPlan.diskCategory
        && diskContext.userInfo()["section"] as? String == "clean"

    // 2) CPU 类：哨兵「平常 p95 vs 当前 + 持续时长 + pid」。
    let procAlert = ProcessSentinel.makeProcessAlert(name: "Google Chrome", pid: 4242,
                                                     instant: 18.4, p95: 1.2, ratio: 15.3,
                                                     sigma: 4.2, step: true, sustained: 34)
    let procContext = AlertContextBuilder.context(for: procAlert)
    let procCPU = procContext.cpu
    let procOK = procContext.kind == .cpu
        && procCPU?.pid == 4242
        && abs((procCPU?.currentPercent ?? 0) - 18.4) < 0.05
        && abs((procCPU?.usualP95 ?? 0) - 1.2) < 0.05
        && abs((procCPU?.sustainedSeconds ?? 0) - 34) < 0.01
        && abs((procCPU?.ratio ?? 0) - 15.3) < 0.05
        && (procCPU?.processName ?? "").contains("Google Chrome")
        && procContext.actionCategory == AlertActionPlan.cpuCategory
        && procContext.userInfo()["focus_pid"] as? Int == 4242

    // 整机 CPU 告警：至少拿到当前 + 持续时长（pid 为空，不冒充进程告警）。
    let cpuEvent = AlertEvent(kind: "cpu", title: L("CPU 持续偏高", "Sustained High CPU"),
                              body: L("CPU 持续高于 90%", "CPU has stayed above 90%"))
    let cpuContext = AlertContextBuilder.context(for: cpuEvent, metrics: metrics, now: now)
    let cpuEventOK = cpuContext.kind == .cpu && (cpuContext.cpu?.currentPercent ?? 0) == 91.5
        && cpuContext.cpu?.pid == nil

    // 3) 内存类：现状快照。
    let memEvent = AlertEvent(kind: "mem", title: L("内存持续偏高", "Sustained High Memory"),
                              body: L("内存持续高于 90%", "Memory has stayed above 90%"))
    let memContext = AlertContextBuilder.context(for: memEvent, metrics: metrics, now: now)
    let memOK = memContext.kind == .memory
        && (memContext.memory?.usedBytes ?? 0) == 13 * 1024 * 1024 * 1024
        && (memContext.memory?.totalBytes ?? 0) == 16 * 1024 * 1024 * 1024
        && (memContext.memory?.topProcesses.count ?? 0) == 3
        && (memContext.memory?.topProcesses.first ?? "") == "Google Chrome"

    // 4) 带参深链。
    func route(_ raw: String) -> OtterRoute? {
        guard let url = URL(string: raw) else { return nil }
        return OtterURLRouter.route(for: url)
    }
    let cleanRoute = route("otter://clean?preselect=high")
    let hudRoute = route("otter://hud?focus=4242")
    let plainRoute = route("otter://disk")
    let badPreselect = route("otter://clean?preselect=low")
    let badPid = route("otter://hud?focus=abc")
    let badScheme = route("https://clean")
    let unknown = route("otter://evil")
    let routesOK = cleanRoute?.section == "clean" && cleanRoute?.preselect == "high"
        && hudRoute?.target == .hud && hudRoute?.focusPid == 4242
        && plainRoute?.section == "disk" && plainRoute?.preselect == nil
        && badPreselect?.preselect == nil
        && badPid?.target == .hud && badPid?.focusPid == nil
        && badScheme == nil && unknown == nil

    // 5) 冷启动守卫：暂存一条、消费一次、第二次 no-op。
    var pending = OtterPendingRoute()
    pending.store(hudRoute!)
    let pendingBefore = !pending.isEmpty
    let firstTake = pending.take()
    let secondTake = pending.take()
    let coldStartOK = pendingBefore && firstTake == hudRoute && secondTake == nil && pending.isEmpty
    // 参数不丢：带参路由经过暂存/消费后仍保留 preselect 与 focus。
    var pendingClean = OtterPendingRoute()
    pendingClean.store(cleanRoute!)
    let cleanAfterTake = pendingClean.take()
    let paramsSurvive = cleanAfterTake?.preselect == "high" && cleanAfterTake?.section == "clean"
        && firstTake?.focusPid == 4242

    // 6) 通知动作只做导航（没有任何直接删除/杀进程的动作选项）。
    let diskInfo = diskContext.userInfo()
    let cpuInfo = procContext.userInfo()
    let viewDisk = AlertActionPlan.route(actionIdentifier: AlertActionKind.view.identifier,
                                         userInfo: diskInfo)
    let safeClean = AlertActionPlan.route(actionIdentifier: AlertActionKind.safeClean.identifier,
                                          userInfo: diskInfo)
    let locate = AlertActionPlan.route(actionIdentifier: AlertActionKind.locate.identifier,
                                       userInfo: cpuInfo)
    let locateNoPid = AlertActionPlan.route(actionIdentifier: AlertActionKind.locate.identifier,
                                            userInfo: ["section": "clean"])
    let viewCPU = AlertActionPlan.route(actionIdentifier: AlertActionKind.view.identifier,
                                        userInfo: cpuInfo)
    let actionsOK = viewDisk?.section == "clean"
        && viewCPU?.target == .hud
        && safeClean?.section == "clean" && safeClean?.preselect == "high"
        && locate?.target == .hud && locate?.focusPid == 4242
        && locateNoPid == nil
        && AlertActionKind.allCases.allSatisfy { !$0.isDestructive }
        && AlertActionPlan.category(for: diskContext) == AlertActionPlan.diskCategory
        && AlertActionPlan.category(for: procContext) == AlertActionPlan.cpuCategory

    // 上下文 JSON 可回读（通知 userInfo 投递的就是这段字符串）。
    let json = diskContext.jsonString()
    var jsonRoundTrip = false
    if let data = json.data(using: .utf8),
       let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        jsonRoundTrip = (object["kind"] as? String) == "disk"
            && (object["disk"] as? [String: Any])?["daysLeft"] != nil
    }
    let contextualBodyHasGrowth = diskContext.contextualBody().contains("TOP 增长")
        && procContext.contextualBody().lowercased().contains("p95")

    let ok = diskOK && procOK && cpuEventOK && memOK && routesOK && coldStartOK
        && paramsSurvive && actionsOK && jsonRoundTrip && contextualBodyHasGrowth

    emitSelfTestJSON([
        "mode": "action",
        "ok": ok,
        "diskContext": diskOK,
        "diskDaysLeft": diskContext.disk?.daysLeft ?? -1,
        "diskTopGrowth": diskGrowth.compactMap { $0["path"] as? String },
        "cpuContext": procOK,
        "cpuCurrent": procContext.cpu?.currentPercent ?? -1,
        "cpuUsualP95": procContext.cpu?.usualP95 ?? -1,
        "cpuPid": Int(procContext.cpu?.pid ?? 0),
        "cpuSustained": procContext.cpu?.sustainedSeconds ?? -1,
        "cpuEventContext": cpuEventOK,
        "cpuSection": procContext.section,
        "memoryContext": memOK,
        "routes": routesOK,
        "coldStartGuard": coldStartOK,
        "paramsSurvive": paramsSurvive,
        "actions": actionsOK,
        "noDestructiveAction": AlertActionKind.allCases.allSatisfy { !$0.isDestructive },
        "jsonRoundTrip": jsonRoundTrip,
        "contextualBody": contextualBodyHasGrowth,
        "cleanRoute": ["section": cleanRoute?.section ?? "", "preselect": cleanRoute?.preselect ?? ""],
        "hudRoute": ["focus": Int(hudRoute?.focusPid ?? 0)],
        "actionCategoryDisk": AlertActionPlan.diskCategory,
        "actionCategoryCPU": AlertActionPlan.cpuCategory,
    ])
}