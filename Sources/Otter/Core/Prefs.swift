import Foundation

/// 轻量偏好存储（UserDefaults）。所有键集中在这里，避免散落。
final class Prefs {
    static let shared = Prefs()
    private let d = UserDefaults.standard

    enum Key: String {
        case menuBarPreset        // minimal | dual | single | custom
        case showCPU, showMem, showDisk, showUp, showDown
        case colorByLoad          // 是否按负载着色（默认关）
        case singleMetric         // cpu | mem | disk（保留兼容）
        case menuBarShowIcon       // 菜单栏是否显示獭图标（默认不显示）
        case menuBarStyle          // 菜单栏样式插件 id（默认 value）
        case launchAtLogin
        case menuBarOrder       // CSV: cpu,mem,disk,up,down
        case notificationsEnabled
        case updateFeedURL      // 更新源（https，GitHub API 或自定义 JSON）
        case alertsEnabled, alertCPU, alertMem, alertDisk, alertDuration, alertCooldown, language
        case lowDiskReminderEnabled, cleanReminderDays, lastLowDiskReminderAt, lastCleanReminderAt
        case lastCleanAt        // 上次清理时间（Unix 秒）
        case lastCleanBytes     // 上次清理释放字节数
        case sampleInterval     // 空闲采样间隔（秒，默认 5s）
        case adaptiveSampling   // P5 自适应采样（空闲自动降频，默认开）
        case sentinelEnabled    // P2 海獭哨兵总开关（默认开）
        case sentinelProcessEnabled // 每进程基线告警（默认开）
        case sentinelSystemEnabled  // 整机基线告警（默认开）
        case sentinelCadence    // 哨兵进程快照节拍（秒，默认 15s）
        case dailyReportEnabled // 每日海獭日报（默认开；每天最多一次）
    }

    private func bool(_ k: Key, default def: Bool) -> Bool {
        guard d.object(forKey: k.rawValue) != nil else { return def }
        return d.bool(forKey: k.rawValue)
    }

    var menuBarPreset: String {
        get { d.string(forKey: Key.menuBarPreset.rawValue) ?? "custom" }
        set { d.set(newValue, forKey: Key.menuBarPreset.rawValue) }
    }
    var showCPU: Bool { get { bool(.showCPU, default: true) } set { d.set(newValue, forKey: Key.showCPU.rawValue) } }
    var showMem: Bool { get { bool(.showMem, default: true) } set { d.set(newValue, forKey: Key.showMem.rawValue) } }
    var showDisk: Bool { get { bool(.showDisk, default: false) } set { d.set(newValue, forKey: Key.showDisk.rawValue) } }
    var showUp: Bool { get { bool(.showUp, default: false) } set { d.set(newValue, forKey: Key.showUp.rawValue) } }
    var showDown: Bool { get { bool(.showDown, default: false) } set { d.set(newValue, forKey: Key.showDown.rawValue) } }
    var colorByLoad: Bool { get { bool(.colorByLoad, default: false) } set { d.set(newValue, forKey: Key.colorByLoad.rawValue) } }
    var singleMetric: String {
        get { d.string(forKey: Key.singleMetric.rawValue) ?? "cpu" }
        set { d.set(newValue, forKey: Key.singleMetric.rawValue) }
    }
    var menuBarShowIcon: Bool { get { bool(.menuBarShowIcon, default: false) } set { d.set(newValue, forKey: Key.menuBarShowIcon.rawValue) } }
    var menuBarStyle: String {
        get { d.string(forKey: Key.menuBarStyle.rawValue) ?? "value" }
        set { d.set(newValue, forKey: Key.menuBarStyle.rawValue) }
    }

    var launchAtLogin: Bool { get { bool(.launchAtLogin, default: false) } set { d.set(newValue, forKey: Key.launchAtLogin.rawValue) } }

    var notificationsEnabled: Bool { get { bool(.notificationsEnabled, default: true) } set { d.set(newValue, forKey: Key.notificationsEnabled.rawValue) } }

    var alertsEnabled: Bool { get { bool(.alertsEnabled, default: false) } set { d.set(newValue, forKey: Key.alertsEnabled.rawValue) } }
    var alertCPU: Double { get { d.object(forKey: Key.alertCPU.rawValue) == nil ? 90 : d.double(forKey: Key.alertCPU.rawValue) } set { d.set(newValue, forKey: Key.alertCPU.rawValue) } }
    var alertMem: Double { get { d.object(forKey: Key.alertMem.rawValue) == nil ? 90 : d.double(forKey: Key.alertMem.rawValue) } set { d.set(newValue, forKey: Key.alertMem.rawValue) } }
    var alertDisk: Double { get { d.object(forKey: Key.alertDisk.rawValue) == nil ? 90 : d.double(forKey: Key.alertDisk.rawValue) } set { d.set(newValue, forKey: Key.alertDisk.rawValue) } }
    /// system | zh | en
    var language: String { get { d.string(forKey: Key.language.rawValue) ?? "system" } set { d.set(newValue, forKey: Key.language.rawValue) } }

    var alertDuration: Double { get { d.object(forKey: Key.alertDuration.rawValue) == nil ? 30 : d.double(forKey: Key.alertDuration.rawValue) } set { d.set(newValue, forKey: Key.alertDuration.rawValue) } }
    var lowDiskReminderEnabled: Bool { get { bool(.lowDiskReminderEnabled, default: true) } set { d.set(newValue, forKey: Key.lowDiskReminderEnabled.rawValue) } }
    var cleanReminderDays: Int { get { d.object(forKey: Key.cleanReminderDays.rawValue) == nil ? 7 : d.integer(forKey: Key.cleanReminderDays.rawValue) } set { d.set(newValue, forKey: Key.cleanReminderDays.rawValue) } }
    var lastLowDiskReminderAt: Double { get { d.double(forKey: Key.lastLowDiskReminderAt.rawValue) } set { d.set(newValue, forKey: Key.lastLowDiskReminderAt.rawValue) } }
    var lastCleanReminderAt: Double { get { d.double(forKey: Key.lastCleanReminderAt.rawValue) } set { d.set(newValue, forKey: Key.lastCleanReminderAt.rawValue) } }

    var alertCooldown: Double { get { d.object(forKey: Key.alertCooldown.rawValue) == nil ? 600 : d.double(forKey: Key.alertCooldown.rawValue) } set { d.set(newValue, forKey: Key.alertCooldown.rawValue) } }

    /// 空闲采样间隔（秒）：默认 5s，面板打开期间自动切 1s。
    var sampleInterval: Double {
        get {
            guard d.object(forKey: Key.sampleInterval.rawValue) != nil else { return 5.0 }
            return min(30.0, max(2.0, d.double(forKey: Key.sampleInterval.rawValue)))
        }
        set {
            d.set(min(30.0, max(2.0, newValue)), forKey: Key.sampleInterval.rawValue)
        }
    }

    /// 自适应采样（P5）：隐藏态按 novelty 在 1–30s 之间自动调频。关掉退回固定空闲间隔。
    var adaptiveSampling: Bool { get { bool(.adaptiveSampling, default: true) } set { d.set(newValue, forKey: Key.adaptiveSampling.rawValue) } }

    /// 海獭哨兵（P2）总开关：默认开；单个进程样本不足时静默（学习期）。
    var sentinelEnabled: Bool { get { bool(.sentinelEnabled, default: true) } set { d.set(newValue, forKey: Key.sentinelEnabled.rawValue) } }
    /// 每类告警独立开关：进程基线偏差 / 整机基线偏差。
    var sentinelProcessEnabled: Bool { get { bool(.sentinelProcessEnabled, default: true) } set { d.set(newValue, forKey: Key.sentinelProcessEnabled.rawValue) } }
    var sentinelSystemEnabled: Bool { get { bool(.sentinelSystemEnabled, default: true) } set { d.set(newValue, forKey: Key.sentinelSystemEnabled.rawValue) } }

    /// 哨兵进程快照节拍（秒）：默认 15s（=1 小时学满 240 样本），可选 1/5/15 分钟。
    var sentinelCadence: Double {
        get {
            guard d.object(forKey: Key.sentinelCadence.rawValue) != nil else { return 15 }
            return min(900.0, max(15.0, d.double(forKey: Key.sentinelCadence.rawValue)))
        }
        set { d.set(min(900.0, max(15.0, newValue)), forKey: Key.sentinelCadence.rawValue) }
    }

    /// 每日海獭日报：纯模板生成，每天一条系统通知。默认开。
    var dailyReportEnabled: Bool { get { bool(.dailyReportEnabled, default: true) } set { d.set(newValue, forKey: Key.dailyReportEnabled.rawValue) } }

    var updateFeedURL: String {
        get {
            let v = d.string(forKey: Key.updateFeedURL.rawValue) ?? ""
            return v.isEmpty ? "https://raw.githubusercontent.com/sullivan980/otter/master/update.json" : v
        }
        set { d.set(newValue, forKey: Key.updateFeedURL.rawValue) }
    }

    /// 上次成功清理的时间与释放量（用于清理页展示）。
    var lastCleanAt: Double {
        get { d.double(forKey: Key.lastCleanAt.rawValue) }
        set { d.set(newValue, forKey: Key.lastCleanAt.rawValue) }
    }
    var lastCleanBytes: Int64 {
        get { Int64(d.double(forKey: Key.lastCleanBytes.rawValue)) }
        set { d.set(Double(newValue), forKey: Key.lastCleanBytes.rawValue) }
    }

    /// 自定义菜单栏的指标顺序（CSV 存储，兼容 dev-shell/dev-ui 约定的 "menuBarOrder" 键）。
    var menuBarOrder: [String] {
        get {
            let raw = d.string(forKey: Key.menuBarOrder.rawValue) ?? "cpu,mem,disk,up,down"
            let ids = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            let valid = ids.filter { ["cpu", "mem", "disk", "up", "down"].contains($0) }
            return valid.isEmpty ? ["cpu", "mem", "disk", "up", "down"] : valid
        }
        set {
            let valid = newValue.filter { ["cpu", "mem", "disk", "up", "down"].contains($0) }
            d.set(valid.joined(separator: ","), forKey: Key.menuBarOrder.rawValue)
        }
    }
}