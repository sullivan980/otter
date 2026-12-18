import Foundation
import Combine

/// 热压力指示（D6）：事件驱动，不轮询。
///
/// `ProcessInfo.thermalState` 只在系统状态变化时发生变化，这里订阅
/// `thermalStateDidChangeNotification`；HUD 打开时开始观察、收起时取消订阅，
/// 空闲期不保留任何通知订阅，也不进采样循环。
final class ThermalMonitor: ObservableObject {
    static let shared = ThermalMonitor()

    @Published private(set) var state: ProcessInfo.ThermalState

    private var observer: NSObjectProtocol?

    private init() {
        state = ProcessInfo.processInfo.thermalState
    }

    /// 截图/验收钩子：OTTER_THERMAL_FAKE=fair|serious|critical 时用假值展示分级样式
    /// （正常使用不设置该环境变量，永远走系统真实值）。
    private var forcedState: ProcessInfo.ThermalState? {
        #if OTTER_TESTING
        switch ProcessInfo.processInfo.environment["OTTER_THERMAL_FAKE"]?.lowercased() {
        case "fair": return .fair
        case "serious": return .serious
        case "critical": return .critical
        default: return nil
        }
        #else
        return nil
        #endif
    }

    /// HUD 出现时调用（幂等）：先读一次当前值，再订阅变化通知。
    func start() {
        state = forcedState ?? ProcessInfo.processInfo.thermalState
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.state = self.forcedState ?? ProcessInfo.processInfo.thermalState
        }
    }

    /// HUD 收起时调用：取消订阅，空闲期零常驻。
    func stop() {
        guard let observer = observer else { return }
        NotificationCenter.default.removeObserver(observer)
        self.observer = nil
    }

    /// 是否需要在 HUD 上提示（nominal 不显示）。
    var isElevated: Bool { state != .nominal }

    enum Severity {
        case fair
        case serious
        case critical

        var label: String {
            switch self {
            case .fair: return L("热压力 轻度", "Thermal Fair")
            case .serious: return L("热压力 偏高", "Thermal High")
            case .critical: return L("热压力 临界", "Thermal Critical")
            }
        }

        /// 标题栏用的短文案（完整文案见 label / tooltip）。
        var shortLabel: String {
            switch self {
            case .fair: return L("轻度", "Fair")
            case .serious: return L("偏高", "High")
            case .critical: return L("临界", "Critical")
            }
        }

        /// serious / critical 用危险色，fair 用警示色。
        var isCritical: Bool { self != .fair }
    }

    /// nominal 返回 nil（HUD 不显示）；其余按 fair/serious/critical 分级。
    var severity: Severity? {
        switch state {
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        case .nominal: return nil
        @unknown default: return nil
        }
    }
}
