import Foundation

struct AlertEvent: Equatable {
    let kind: String
    let title: String
    let body: String
}

/// 告警判定参数（可注入，便于自测用固定时间轴断言）。
struct AlertConfig {
    /// 指标连续超过阈值多少秒才告警。
    var duration: Double
    /// 同一条告警的冷却时间（秒）。
    var cooldown: Double
    var cpu: Double
    var mem: Double
    var disk: Double
    /// 采样空档上限：超过这个间隔才收到新样本时，之前累计的「持续时长」不再可信。
    var maxSampleGap: Double

    static func current() -> AlertConfig {
        AlertConfig(duration: Prefs.shared.alertDuration,
                    cooldown: Prefs.shared.alertCooldown,
                    cpu: Prefs.shared.alertCPU,
                    mem: Prefs.shared.alertMem,
                    disk: Prefs.shared.alertDisk,
                    maxSampleGap: max(15, Prefs.shared.sampleInterval * 3))
    }
}

/// 阈值告警：指标**连续超过阈值 N 秒**才发通知，冷却期内不重复。
///
/// 语义要点（D3 补全）：
/// - `duration` 未满不告警：单次尖峰/短时抖动不打扰；
/// - 指标回落即清零持续计时，下次超阈值重新计时；
/// - 冷却期只影响重复提醒，不影响「持续时长」本身；
/// - 采样空档保护：暂停采集 / 关闭再打开告警后，若距上次观测超过 `maxSampleGap`，
///   重新计时，避免打开开关立刻弹出历史告警；
/// - 通知正文带上「已持续 N 秒」，让用户知道是持续性问题而不是瞬时峰值。
final class AlertMonitor {
    static let shared = AlertMonitor()

    private var since: [String: Date] = [:]
    private var lastFired: [String: Date] = [:]
    private var lastSeen: [String: Date] = [:]

    init() {}

    func reset() {
        since.removeAll()
        lastFired.removeAll()
        lastSeen.removeAll()
    }

    /// 是否还有累计状态（关闭告警时用它判断要不要 reset，避免每 tick 都清表）。
    var hasState: Bool { !since.isEmpty || !lastFired.isEmpty || !lastSeen.isEmpty }

    @discardableResult
    func evaluate(_ m: SystemMetrics, now: Date = Date()) -> [AlertEvent] {
        evaluate(m, now: now, config: .current())
    }

    @discardableResult
    func evaluate(_ m: SystemMetrics, now: Date, config: AlertConfig) -> [AlertEvent] {
        guard m.isReady else { return [] }
        var events: [AlertEvent] = []
        let checks: [(String, Double, Double, String, String)] = [
            ("cpu", m.cpuPercent, config.cpu,
             L("CPU 持续偏高", "Sustained High CPU"),
             L("CPU 持续高于 \(Int(config.cpu))%", "CPU has stayed above \(Int(config.cpu))%")),
            ("mem", m.memUsedPercent, config.mem,
             L("内存持续偏高", "Sustained High Memory"),
             L("内存持续高于 \(Int(config.mem))%", "Memory has stayed above \(Int(config.mem))%")),
            ("disk", m.diskUsedPercent, config.disk,
             L("磁盘空间不足", "Low Disk Space"),
             L("磁盘占用持续高于 \(Int(config.disk))%", "Disk usage has stayed above \(Int(config.disk))%")),
        ]
        for (id, value, threshold, title, bodyPrefix) in checks {
            // 采样空档保护：超过 maxSampleGap 才来的新样本，之前的持续计时作废。
            if let last = lastSeen[id], now.timeIntervalSince(last) > config.maxSampleGap {
                since[id] = nil
            }
            lastSeen[id] = now

            if value >= threshold {
                if since[id] == nil { since[id] = now }
                guard let start = since[id] else { continue }
                guard now.timeIntervalSince(start) >= config.duration else { continue }
                if let last = lastFired[id], now.timeIntervalSince(last) < config.cooldown { continue }
                lastFired[id] = now
                let sustained = max(0, Int(now.timeIntervalSince(start).rounded()))
                let detail = L("（已持续 \(sustained) 秒，当前 \(Fmt.percent(value))）",
                               " (sustained \(sustained)s, now \(Fmt.percent(value)))")
                events.append(AlertEvent(kind: id, title: title, body: bodyPrefix + detail))
            } else {
                since[id] = nil
            }
        }
        return events
    }
}
