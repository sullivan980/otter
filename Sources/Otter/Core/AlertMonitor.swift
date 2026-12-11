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
        // 采样节拍可能是自适应的（P5：隐藏态 5s→30s），空档上限必须跟着节拍走，
        // 否则 30s 一拍会被误判成「采样空档」而反复重置持续计时，告警永远不发。
        let cadence = max(Prefs.shared.sampleInterval, AdaptiveSampling.shared.currentInterval)
        return AlertConfig(duration: Prefs.shared.alertDuration,
                           cooldown: Prefs.shared.alertCooldown,
                           cpu: Prefs.shared.alertCPU,
                           mem: Prefs.shared.alertMem,
                           disk: Prefs.shared.alertDisk,
                           maxSampleGap: max(15, cadence * 2.5))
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
///
/// 规则类型（`kind`）：
/// - `cpu` / `mem` / `disk`：全局静态阈值（安全下限，保留不变）；
/// - `proc_baseline` / `system_baseline`：P2 哨兵的「基线偏差」规则，走同一个
///   `track(key:active:...)` 通道，因此天然继承上面的持续时长 / 冷却 / 空档保护语义；
///   哨兵用独立实例持有自己的 key，避免和静态阈值抢状态。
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

    /// 通用规则通道：`active` 连续成立 `duration` 秒后返回 true，冷却期内不重复。
    ///
    /// 这是 D3 语义的唯一实现点：静态阈值与哨兵基线规则都走这里，不允许各写一套。
    @discardableResult
    func track(key: String, active: Bool, now: Date, duration: Double,
               cooldown: Double, maxSampleGap: Double) -> Bool {
        // 采样空档保护：超过 maxSampleGap 才来的新样本，之前的持续计时作废。
        if let last = lastSeen[key], now.timeIntervalSince(last) > maxSampleGap {
            since[key] = nil
        }
        lastSeen[key] = now

        guard active else {
            since[key] = nil
            return false
        }
        if since[key] == nil { since[key] = now }
        guard let start = since[key] else { return false }
        guard now.timeIntervalSince(start) >= duration else { return false }
        if let last = lastFired[key], now.timeIntervalSince(last) < cooldown { return false }
        lastFired[key] = now
        return true
    }

    /// 某条规则已经持续了多少秒（通知正文用）；没有计时返回 0。
    func sustained(key: String, now: Date) -> Double {
        guard let start = since[key] else { return 0 }
        return max(0, now.timeIntervalSince(start))
    }

    /// 清掉某前缀的所有计时（进程退场时用，避免 key 永久堆积）。
    func clear(prefix: String) {
        since = since.filter { !$0.key.hasPrefix(prefix) }
        lastFired = lastFired.filter { !$0.key.hasPrefix(prefix) }
        lastSeen = lastSeen.filter { !$0.key.hasPrefix(prefix) }
    }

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
            guard track(key: id, active: value >= threshold, now: now,
                        duration: config.duration, cooldown: config.cooldown,
                        maxSampleGap: config.maxSampleGap) else { continue }
            let sustained = Int(sustained(key: id, now: now).rounded())
            let detail = L("（已持续 \(sustained) 秒，当前 \(Fmt.percent(value))）",
                           " (sustained \(sustained)s, now \(Fmt.percent(value)))")
            events.append(AlertEvent(kind: id, title: title, body: bodyPrefix + detail))
        }
        return events
    }
}