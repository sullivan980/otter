import Foundation
import Combine

struct SentinelNotificationGate {
    private var lastProcessNotification: Date?

    mutating func allows(_ alert: SentinelAlert, now: Date) -> Bool {
        guard alert.kind == "proc_baseline" else { return true }
        guard alert.currentCPU >= 30 else { return false }
        if let lastProcessNotification, now.timeIntervalSince(lastProcessNotification) < 30 * 60 { return false }
        lastProcessNotification = now
        return true
    }
}

/// 全局状态：指标 + 窗口联动。所有写操作都在主线程。
///
/// 采样节奏（P5）：
/// - HUD 可见：固定 1s（实时曲线与 TOP 进程优先），每次唤醒刷新全部指标；
/// - HUD 隐藏：自适应 1–30s（`AdaptiveSampling`：novelty / CUSUM 驱动），
///   每次唤醒刷新贵指标，内存这类廉价指标另有 5s 下限，未到期的拍沿用上次值；
/// - 告警开启时 CPU 指标下限 5s（保告警时效）；
/// - 定时器改成**一次性链**：每拍结算后按新间隔安排下一次唤醒，fire 计数才是真实节拍。
///
/// 哨兵定时器（P2）独立于指标定时器：HUD 隐藏态每 `sentinelCadence`（默认 15s）
/// 做一次轻量进程快照；HUD 可见态不发定时器，直接复用采样器的进程快照（零额外 syscall）。
final class AppState: ObservableObject {
    @Published var metrics = SystemMetrics.zero
    @Published var hudVisible = false {
        didSet {
            guard oldValue != hudVisible else { return }
            if hudVisible && !isPaused { tick() }
            rescheduleAll()
        }
    }
    @Published var selectedSection: String = "clean"
    @Published var isPaused = false
    /// C/D · 外部处置请求：通知动作或深链要求「预勾选高置信项」时自增，
    /// MainRootView 转发给清理分区后停在预览态（绝不自动执行）。
    @Published var cleanPreselectToken: Int = 0
    /// D · HUD 聚焦进程（otter://hud?focus=<pid> / 通知「定位进程」）。
    @Published var hudFocusPid: Int32?

    /// 由 AppDelegate 在启动后注入真实采样器。
    var sampler: MetricsSampling = StubSampler()
    var openMainWindow: (() -> Void)?
    var openMainSection: ((String) -> Void)?
    /// D · 打开 HUD（可带聚焦 pid）；由 AppDelegate 装配。
    var openHUD: ((Int32?) -> Void)?

    private var timer: Timer?
    private var sentinelTimer: Timer?
    private var prefsObserver: NSObjectProtocol?

    /// 当前隐藏态间隔（秒），由 `AdaptiveSampling` 每拍结算。
    private var cadenceInterval: Double = AdaptiveCadence.defaultInterval
    /// 分层采样计划器：贵指标跟自适应节拍，廉价指标固定 5s 下限。
    private var planner = MetricScopePlanner()
    private let statsProbeStarted = ProcessInfo.processInfo.systemUptime

    init() {
        prefsObserver = NotificationCenter.default.addObserver(
            forName: ShellPrefs.changedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.rescheduleAll()
        }
    }

    deinit {
        if let o = prefsObserver { NotificationCenter.default.removeObserver(o) }
    }

    func start() {
        SamplingCounters.shared.reset()
        startStatsProbeTimer()
        AdaptiveSampling.shared.reset()
        cadenceInterval = AdaptiveSampling.shared.startInterval
        // 菜单栏表情冷启动：日志里最近 6h 有告警就直接警觉，不必等下一次告警。
        MenuBarMoodController.shared.restoreLastAlert(SentinelLogStore.shared.latestAlertDate())
        tick()
        isPaused = false
        rescheduleAll()
    }

    /// 安排下一次唤醒。隐藏态用自适应间隔，可见态固定 1s。
    private func schedule() {
        guard !isPaused else { return }
        timer?.invalidate()
        let interval: TimeInterval = hudVisible ? 1.0 : max(1.0, cadenceInterval)
        let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in self?.tick() }
        t.tolerance = hudVisible ? 0.1 : min(1.0, interval * 0.2)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 指标定时器与哨兵定时器分开重排：指标每拍都会重排自己（一次性链），
    /// 但不能因此把哨兵定时器一起 invalidate——否则自适应节拍快于哨兵节拍时，
    /// 哨兵定时器永远活不到第一次 fire（实测会把 sentinelPolls 卡在 0）。
    private func rescheduleAll() {
        schedule()
        scheduleSentinel()
    }

    /// 哨兵进程快照定时器：只在「HUD 隐藏 + 哨兵开着」时存在，关掉即零采样开销。
    private func scheduleSentinel() {
        sentinelTimer?.invalidate()
        sentinelTimer = nil
        guard !isPaused, !hudVisible, ProcessSentinel.shared.isActive else { return }
        let interval = max(15.0, Prefs.shared.sentinelCadence)
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self, !self.isPaused, !self.hudVisible else { return }
            guard ProcessSentinel.shared.isActive else { return }
            SamplingCounters.shared.noteSentinelPoll()
            // 快照 ~1ms 级别，放后台队列，不占主线程。
            DispatchQueue.global(qos: .utility).async {
                let alerts = ProcessSentinel.shared.poll()
                guard !alerts.isEmpty else { return }
                DispatchQueue.main.async { self.postSentinelAlerts(alerts) }
            }
        }
        t.tolerance = min(2.0, interval * 0.2)
        RunLoop.main.add(t, forMode: .common)
        sentinelTimer = t
    }

    /// 暂停/恢复采集（菜单栏「暂停采集」用）：暂停时停 timer，恢复立即采样一次。
    func setPaused(_ paused: Bool) {
        if paused {
            timer?.invalidate()
            timer = nil
            sentinelTimer?.invalidate()
            sentinelTimer = nil
            isPaused = true
            MenuBarMoodController.shared.setPaused(true)
        } else {
            isPaused = false
            MenuBarMoodController.shared.setPaused(false)
            start()
        }
    }

    private func checkAlerts(_ m: SystemMetrics) {
        guard Prefs.shared.alertsEnabled else {
            // D3：告警关闭期间不累计「持续时长」，重新打开时不会立刻补发历史告警。
            if AlertMonitor.shared.hasState { AlertMonitor.shared.reset() }
            return
        }
        // D · 上下文只采一次（磁盘趋势文件按需读、5 分钟缓存），随通知一起投递。
        let analysis = AlertContextBuilder.currentTrendAnalysis()
        for event in AlertMonitor.shared.evaluate(m) {
            var context = AlertContextBuilder.context(for: event, metrics: m, analysis: analysis)
            context.logEntryID = SentinelLogStore.shared.append(sentinelLogEntry(for: event))?.id
            Notifications.shared.post(title: event.title, body: event.body, context: context)
            MenuBarMoodController.shared.noteAlert()
            OtterLog.shared.add("告警：\(event.title) \(event.body)｜\(context.jsonString())")
        }
    }

    private var sentinelNotifications = SentinelNotificationGate()

    private func postSentinelAlerts(_ alerts: [SentinelAlert]) {
        let now = Date()
        for alert in alerts.sorted(by: { $0.currentCPU > $1.currentCPU }) {
            var context = AlertContextBuilder.context(for: alert)
            context.logEntryID = SentinelLogStore.shared.append(sentinelLogEntry(for: alert, context: context))?.id
            OtterLog.shared.add("哨兵：\(alert.title) \(alert.body)｜\(context.jsonString())")
            guard sentinelNotifications.allows(alert, now: now) else { continue }
            Notifications.shared.post(title: alert.title, body: alert.body, context: context)
            MenuBarMoodController.shared.noteAlert()
        }
    }

    /// 阈值告警的日志记录：平时值用「阈值」，当前值取本次采样。
    private func sentinelLogEntry(for event: AlertEvent) -> SentinelLogEntry {
        let usual: Double
        let current: Double
        let subject: String
        switch event.kind {
        case "cpu":
            usual = Prefs.shared.alertCPU
            current = metrics.cpuPercent
            subject = L("CPU", "CPU")
        case "mem":
            usual = Prefs.shared.alertMem
            current = metrics.memUsedPercent
            subject = L("内存", "Memory")
        case "disk":
            usual = Prefs.shared.alertDisk
            current = metrics.diskUsedPercent
            subject = L("磁盘", "Disk")
        default:
            usual = 0
            current = 0
            subject = event.kind
        }
        return SentinelLogEntry(kind: event.kind, subject: subject,
                                usual: usual, current: current, unit: "%",
                                detail: event.title)
    }

    /// 哨兵告警的日志记录：进程名/p95/当前值都从既有 AlertContext 读取。
    private func sentinelLogEntry(for alert: SentinelAlert, context: AlertContext) -> SentinelLogEntry {
        let subject: String
        if let name = context.cpu?.processName, !name.isEmpty {
            subject = name
        } else if alert.kind == "system_baseline" {
            subject = L("整机 CPU", "System CPU")
        } else if alert.pid > 0 {
            subject = "PID \(alert.pid)"
        } else {
            subject = alert.title
        }
        return SentinelLogEntry(kind: alert.kind, subject: subject,
                                usual: context.cpu?.usualP95,
                                current: context.cpu?.currentPercent,
                                unit: "%",
                                detail: alert.title)
    }

    // MARK: - 深链 / 通知动作

    /// 统一路由入口（冷启动深链、运行期深链、通知动作都走这里）。
    /// 破坏性动作只在应用内确认弹窗里发生：这里最多切分区 / 预勾选 / 聚焦进程。
    func handleRoute(_ route: OtterRoute) {
        switch route.target {
        case .section(let section):
            if route.preselect == "high" { cleanPreselectToken &+= 1 }
            openMainSection?(section)
            openMainWindow?()
        case .hud:
            hudFocusPid = route.focusPid
            openHUD?(route.focusPid)
        }
    }

    func tick() {
        guard !isPaused else { return }
        let visible = hudVisible
        let now = ProcessInfo.processInfo.systemUptime
        let networkWanted = Prefs.shared.showUp || Prefs.shared.showDown
        guard let scope = planner.plan(now: now, visible: visible,
                                       cadence: cadenceInterval, networkWanted: networkWanted) else {
            schedule()
            return
        }
        let heavyDue = scope.cpu
        SamplingCounters.shared.noteWakeUp(interval: visible ? 1.0 : heavyDue ? max(1.0, cadenceInterval) : 0, at: now)
        if heavyDue && !visible { SamplingCounters.shared.noteHeavySample(visible: false) }
        if scope.memory { SamplingCounters.shared.noteCheapSample() }

        let s = sampler
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let m = s.sample(scope: scope)
            // 整机基线（P2 第二类告警）只在贵指标真正刷新时喂，避免把沿用的旧值当新样本。
            let sysAlerts: [SentinelAlert] = scope.cpu
                ? ProcessSentinel.shared.observeSystem(cpuPercent: m.cpuPercent, now: Date())
                : []
            DispatchQueue.main.async {
                guard let self else { return }
                self.metrics = m
                if scope.cpu { self.updateCadence(with: m) }
                if heavyDue {
                    self.checkAlerts(m)
                    ReminderService.check(metrics: m)
                }
                // 日报：服务内部按「当日首次尝试 + 距上次 ≥20h」节流，平时是一次内存判断。
                DailyReportService.shared.deliverIfDue()
                if !sysAlerts.isEmpty { self.postSentinelAlerts(sysAlerts) }
                self.checkSamplingStatsProbe()
                self.schedule()
            }
        }
    }

    private func updateCadence(with m: SystemMetrics) {
        guard !hudVisible else { return }
        cadenceInterval = AdaptiveSampling.shared.observe(m)
    }

    /// 验收钩子的准点投递：到点就落盘退出，不受自适应节拍的下一次唤醒拖后。
    private func startStatsProbeTimer() {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["OTTER_SAMPLING_STATS"], !path.isEmpty else { return }
        let limit = Double(env["OTTER_SAMPLING_STATS_AFTER"] ?? "") ?? 180
        let t = Timer(timeInterval: max(5, limit), repeats: false) { _ in
            SamplingCounters.shared.writeJSON(to: path, extra: AppState.sentinelStats())
            exit(0)
        }
        RunLoop.main.add(t, forMode: .common)
    }

    /// 验收钩子：`OTTER_SAMPLING_STATS=<path>` + `OTTER_SAMPLING_STATS_AFTER=<秒>`，
    /// 到点把采样计数器写成 JSON 并退出（ps 不接受 powermetrics 的替代口径）。
    private func checkSamplingStatsProbe() {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["OTTER_SAMPLING_STATS"], !path.isEmpty else { return }
        let limit = Double(env["OTTER_SAMPLING_STATS_AFTER"] ?? "") ?? 180
        guard ProcessInfo.processInfo.systemUptime - statsProbeStarted >= limit else { return }
        SamplingCounters.shared.writeJSON(to: path, extra: AppState.sentinelStats())
        exit(0)
    }

    /// 把哨兵的跟踪/轮转状态带进计数器 JSON（仅 `OTTER_SAMPLING_STATS` 钩子使用）。
    private static func sentinelStats() -> [String: Any] {
        let digest = ProcessSentinel.shared.digest()
        return ["sentinel": [
            "tracked": digest.tracked,
            "learningReady": digest.learningReady,
            "sweptSamples": digest.sweptSamples,
            "sweepVisited": digest.sweepVisited,
            "livePids": digest.livePids,
            "discoveryCycleTicks": digest.discoveryCycleTicks,
            "pollCount": digest.pollCount,
            "totalPollMs": (digest.totalPollMs * 100).rounded() / 100,
            "totalProbeMs": (digest.totalProbeMs * 100).rounded() / 100,
            "maxPollMs": (digest.maxPollMs * 100).rounded() / 100,
            "baselineBytes": digest.baselineBytes,
            "deltaRows": digest.deltaRows,
            "deltaBytes": digest.deltaBytes,
        ]]
    }
}
