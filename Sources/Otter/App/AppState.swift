import Foundation
import Combine

/// 全局状态：指标 + 窗口联动。所有写操作都在主线程。
final class AppState: ObservableObject {
    @Published var metrics = SystemMetrics.zero
    @Published var hudVisible = false {
        didSet {
            guard oldValue != hudVisible else { return }
            if hudVisible && !isPaused { tick() }
            schedule()
        }
    }
    @Published var selectedSection: String = "clean"
    @Published var isPaused = false

    /// 由 AppDelegate 在启动后注入真实采样器。
    var sampler: MetricsSampling = StubSampler()
    var openMainWindow: (() -> Void)?
    var openMainSection: ((String) -> Void)?

    private var timer: Timer?
    private var prefsObserver: NSObjectProtocol?

    init() {
        prefsObserver = NotificationCenter.default.addObserver(
            forName: ShellPrefs.changedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.schedule()
        }
    }

    deinit {
        if let o = prefsObserver { NotificationCenter.default.removeObserver(o) }
    }

    func start() {
        tick()
        isPaused = false
        schedule()
    }

    /// 采样节奏：面板可见 1s（实时曲线与 TOP 进程），隐藏按用户设定（默认 5s，仅系统级聚合）。
    private func schedule() {
        guard !isPaused else { return }
        timer?.invalidate()
        let interval: TimeInterval = hudVisible ? 1.0 : Prefs.shared.sampleInterval
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = hudVisible ? 0.1 : min(1.0, interval * 0.2)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 暂停/恢复采集（菜单栏「暂停采集」用）：暂停时停 timer，恢复立即采样一次。
    func setPaused(_ paused: Bool) {
        if paused {
            timer?.invalidate()
            timer = nil
            isPaused = true
        } else {
            start()
        }
    }

    private func checkAlerts(_ m: SystemMetrics) {
        guard Prefs.shared.alertsEnabled else {
            // D3：告警关闭期间不累计「持续时长」，重新打开时不会立刻补发历史告警。
            if AlertMonitor.shared.hasState { AlertMonitor.shared.reset() }
            return
        }
        for event in AlertMonitor.shared.evaluate(m) {
            Notifications.shared.post(title: event.title, body: event.body)
            OtterLog.shared.add("告警：\(event.title) \(event.body)")
        }
    }

    func tick() {
        let s = sampler
        let needProcesses = hudVisible
        let needNetwork = hudVisible || Prefs.shared.showUp || Prefs.shared.showDown
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let m = s.sample(includeProcesses: needProcesses, includeNetwork: needNetwork)
            DispatchQueue.main.async {
                self?.metrics = m
                self?.checkAlerts(m)
                ReminderService.check(metrics: m)
            }
        }
    }
}