import Foundation

// MARK: - P5 · 自适应采样节拍
//
// 正确性语义（任务要求写进代码与报告，这里先写清）：
// 变点驱动间隔会让两次采样之间的窗口被拉长到最多 30s。此时
// **「CPU 差分」等于 30s 窗内的平均负载**，而不是瞬时尖峰：
// - 对「持续偏高」类告警**无损**（告警本来就要求持续 N 秒，30s 平均只会让持续更真实）；
// - 对瞬态毛刺是**低通**：一个 0.2s 的 100% 尖峰摊进 30s 只剩 0.7%，不会误报，也不会被看见。
// 这是特性（省电、减少噪点）也是代价（极端瞬态不可见）；HUD 可见态仍固定 1s，
// 需要看瞬时细节时打开面板即可。

/// 单指标的节拍控制器。
///
/// 公式（任务给定）：`interval ← clamp(interval × (n* / n_t)^0.5, 1s, 30s)`
/// - `n_t` = 该指标的 novelty（EWMA|x−μ|）；
/// - `n*` = 「真实变化」的目标新颖度，这里取 **3σ̂**（该指标自身噪声尺度的 3 倍）：
///   采样噪声在平稳期的 |x−μ| 期望约 0.8σ，比值 >1 → 降频；一旦 |x−μ| 超过 3σ
///   说明不是噪声（概率 <0.3%），比值 <1 → 升频。用 σ 归一也让 CPU% 与 B/s 能共用一条公式。
/// - 单拍最多变 2×（防止一拍抖动直接把节拍打到底/顶到天）；
/// - CUSUM 检出阶跃 → 立即坍缩到 1s，之后每拍 ×1.4 恢复（恢复期不超过公式建议值，
///   持续活跃时不会因为「恢复」而漏采）。
struct AdaptiveCadence {
    static let minInterval: Double = 1.0
    static let maxInterval: Double = 30.0
    static let defaultInterval: Double = 5.0
    /// 自适应开启时的隐藏态起步间隔：冷启动没有 novelty 依据，先按 15s（3× 省）起步，
    /// 安静就继续升到 30s，真阶跃再坍缩 1s。用户设置的「空闲采样间隔」此时是下限。
    static let adaptiveStartInterval: Double = 15.0
    /// n* = targetSigmas × σ̂。
    static let targetSigmas: Float = 3.0
    static let growthCap: Double = 2.0
    static let recoveryGain: Double = 1.4

    private(set) var interval: Double
    /// 恢复期计数；-1 表示不在恢复期。
    private(set) var recoveryTicks: Int = -1
    /// 预热拍数：σ̂ 还没估准之前只允许降频、不允许升频（否则开机头几拍的小抖动
    /// 会被当成「异常活跃」把节拍打到 1s，然后 σ̂ 跟着 1s 噪声漂，正反馈卡在低位）。
    /// 只取 4 拍：每拍本身就有 15s+ 的积分窗，4 拍≈1 分钟足够让节拍起步；
    /// 取更大值会让隐藏态整分钟卡在 15s，空闲降幅反倒不达标。
    var warmupTicks: Int = 4
    private var observedTicks: Int = 0

    init(interval: Double = AdaptiveCadence.defaultInterval) {
        self.interval = min(max(interval, AdaptiveCadence.minInterval), AdaptiveCadence.maxInterval)
    }

    mutating func reset(to value: Double = AdaptiveCadence.defaultInterval) {
        interval = min(max(value, AdaptiveCadence.minInterval), AdaptiveCadence.maxInterval)
        recoveryTicks = -1
        observedTicks = 0
    }

    /// 推进一拍，返回下一次唤醒间隔（秒）。
    /// - Parameters:
    ///   - novelty: 当前指标的 EWMA|x−μ|（与指标同单位）
    ///   - sigma: 该指标自身的 σ̂（平稳期噪声尺度）
    ///   - step: 本拍 CUSUM 是否检出阶跃
    ///   - floor: 下限（告警开启时 CPU 指标 5s；HUD 可见态另有固定 1s，不经过这里）
    mutating func tick(novelty: Float, sigma: Float, step: Bool, floor: Double) -> Double {
        let lower = min(max(max(floor, AdaptiveCadence.minInterval), AdaptiveCadence.minInterval),
                        AdaptiveCadence.maxInterval)
        if step {
            interval = lower
            recoveryTicks = 0
            return interval
        }

        var proposed = interval
        observedTicks += 1
        if sigma > 0.001, novelty > 0.001 {
            let target = AdaptiveCadence.targetSigmas * sigma
            let ratio = Double(target / max(novelty, 0.001))
            let raw = interval * sqrt(max(ratio, 0.01))
            proposed = min(max(raw, interval / AdaptiveCadence.growthCap),
                           interval * AdaptiveCadence.growthCap)
        }
        if observedTicks <= warmupTicks {
            // 预热期：只准降频，不准升频。
            proposed = max(proposed, interval)
        }
        if recoveryTicks >= 0 {
            recoveryTicks += 1
            // 恢复期每拍最多 ×1.4，且不越过公式建议（持续活跃时保持快拍）。
            proposed = min(proposed, interval * AdaptiveCadence.recoveryGain)
        }
        let next = min(max(proposed, lower), AdaptiveCadence.maxInterval)
        interval = next
        if next >= AdaptiveCadence.maxInterval { recoveryTicks = -1 }
        return interval
    }
}

/// 自适应采样的运行时（AppState 每拍驱动，设置页/自测只读）。
///
/// 分层的实现说明：
/// - **贵指标**（processor tick / statfs / getifaddrs）跟随本控制器算出的节拍；
/// - **廉价指标**（host_statistics64 内存）有 5s 下限：唤醒间隔快于 5s 时（阶跃坍缩到 1s、
///   HUD 可见态的 1s）只有到期的拍才真正调用 host_statistics64，其余拍沿用上次值；
/// - HUD 可见态固定 1s（实时曲线优先），自适应只在隐藏态生效；
/// - 告警开启时 CPU 指标下限 5s（保告警时效），由 `floor` 传入。
final class AdaptiveSampling {
    static let shared = AdaptiveSampling()

    private let lock = NSLock()
    private var cadence = AdaptiveCadence()
    private var cpu = MetricNovelty()
    private var disk = MetricNovelty()
    // 采样器的阶跃检测比哨兵的告警判据更保守：k=1.0σ、h=4σ、单拍残差封顶 4σ。
    // 理由：真实空闲机 CPU 的 ±1σ 抖动很常见，k=0.5/h=5 会被日常小活动反复触发，
    // 反过来让采样变快、变快又更吵（正反馈）——实测会把节拍卡在 1–2s。
    // k=1.0 意味着「持续 ≥1σ 的抬升才积累」，白噪声 ARL0≈1500 拍，足够安静。
    private var cpuCusum = CusumDetector(k: 1.0, h: 4, zCap: 4)
    private var diskCusum = CusumDetector(k: 1.0, h: 4, zCap: 4)
    /// 预热拍数：σ̂ 还不可信时不判阶跃，否则开机头几拍会把自己压到 1s 出不来。
    private let cusumWarmup: UInt32 = 10
    private var observations: UInt32 = 0

    /// 自测注入：不读写用户偏好（自测进程不得污染主人设置）。
    var overrideEnabled: Bool?
    var overrideFloor: Double?

    /// 自适应开启时隐藏态从 15s 起步（用户设置是下限）；关掉就退回用户设置。
    var startInterval: Double {
        isEnabled ? max(Prefs.shared.sampleInterval, AdaptiveCadence.adaptiveStartInterval)
                  : Prefs.shared.sampleInterval
    }

    /// 最近一次算出的隐藏态间隔（秒）。AlertConfig 用它推采样空档上限。
    var currentInterval: Double {
        lock.lock()
        defer { lock.unlock() }
        return cadence.interval
    }

    var isEnabled: Bool { overrideEnabled ?? Prefs.shared.adaptiveSampling }

    /// 告警开启时 CPU 指标的下限（保告警时效）。
    var cpuFloor: Double { overrideFloor ?? (Prefs.shared.alertsEnabled ? 5.0 : 1.0) }

    func reset() {
        lock.lock()
        cadence.reset(to: startInterval)
        cpu.reset()
        disk.reset()
        cpuCusum.reset()
        diskCusum.reset()
        observations = 0
        lock.unlock()
    }

    /// 观察一批指标，返回下一次唤醒间隔。
    ///
    /// 只有 CPU tick 与 statfs 驱动节拍；`getifaddrs`（网络）随贵指标节拍一起采，
    /// **不参与 novelty 判定**——网络流量天生 bursty，用它的 novelty 驱动会把节拍永久卡在 1s
    /// （实测：菜单栏开了「下载」时，net 的 novelty/σ ≈1.3 恒大于 3σ 目标）。
    @discardableResult
    func observe(_ m: SystemMetrics) -> Double {
        lock.lock()
        defer { lock.unlock() }
        guard isEnabled else {
            cadence.reset(to: Prefs.shared.sampleInterval)
            return cadence.interval
        }
        observations &+= 1

        // 先判阶跃（用更新前的 μ/σ），再更新新颖度；残差封顶 3σ + 预热，
        // 保证「一拍毛刺」不会把节拍打到 1s（真实空闲机的噪声就靠这个挡）。
        var step = false
        if cpu.count >= cusumWarmup {
            step = cpuCusum.update(value: Float(m.cpuPercent), mean: cpu.mean, sigma: cpu.sigma) != 0
        }
        _ = cpu.observe(Float(m.cpuPercent))

        // 磁盘变化极慢，用使用率百分比即可（bytes 口径在 1GB 粒度上几乎不动）。
        if disk.count >= cusumWarmup {
            step = diskCusum.update(value: Float(m.diskUsedPercent), mean: disk.mean, sigma: disk.sigma) != 0 || step
        }
        _ = disk.observe(Float(m.diskUsedPercent))

        var dominant = cpu
        var dominantName = "cpu"
        // 用「离自己噪声最远」的指标做代表：它才决定要不要快拍。
        if normalized(disk) > normalized(dominant) {
            dominant = disk
            dominantName = "disk"
        }

        let interval = cadence.tick(novelty: dominant.novelty,
                                    sigma: dominant.sigma,
                                    step: step,
                                    floor: cpuFloor)
        SamplingCounters.shared.noteInterval(interval: interval, metric: dominantName)
        if ProcessInfo.processInfo.environment["OTTER_SAMPLING_DEBUG"] != nil {
            let line = String(format: "sampling t=%.2f cpu=%.2f mean=%.2f sigma=%.2f novelty=%.2f step=%d interval=%.2f metric=%@\n",
                              ProcessInfo.processInfo.systemUptime, m.cpuPercent, cpu.mean,
                              cpu.sigma, cpu.novelty, step ? 1 : 0, interval, dominantName)
            FileHandle.standardError.write(line.data(using: .utf8)!)
        }
        return interval
    }

    private func normalized(_ n: MetricNovelty) -> Float {
        n.sigma > 0.001 ? n.novelty / n.sigma : 0
    }
}

/// 采样分层计划器：决定这一次唤醒到底刷新哪些指标。
///
/// 分层规则（任务口径）：
/// - 贵指标（processor tick / statfs / getifaddrs）由自适应节拍驱动；
/// - 廉价指标（host_statistics64 内存）固定 5s 下限：快拍（阶跃坍缩到 1s、HUD 可见态 1s）
///   时只有到期的拍才真的调用 host_statistics64，其余拍沿用上次值；
/// - HUD 可见态：贵指标每拍都刷（实时曲线优先），进程快照每拍都做；
/// - 隐藏态：这次唤醒本身就是「贵指标到期」，廉价指标一起刷（唤醒间隔 ≥5s 时不必再拆）。
struct MetricScopePlanner {
    /// 廉价指标的下限（秒）。
    static let cheapFloor: Double = 4.5
    private var lastHeavy: Double = 0
    private var lastCheap: Double = 0

    mutating func reset(at now: Double = 0) {
        lastHeavy = now
        // 便宜指标也立即到期：首拍就要有内存值，不能等到 4.5s 之后。
        lastCheap = now - MetricScopePlanner.cheapFloor
    }

    /// 返回本拍要刷新的指标；返回 nil 表示这次唤醒什么都不用做（可跳过一次采样）。
    mutating func plan(now: Double, visible: Bool, cadence: Double, networkWanted: Bool) -> MetricScope? {
        let heavyInterval = visible ? 1.0 : max(1.0, cadence)
        let heavyDue = visible || now - lastHeavy >= heavyInterval * 0.8
        let cheapDue = now - lastCheap >= MetricScopePlanner.cheapFloor
        guard heavyDue || cheapDue else { return nil }
        var scope = MetricScope(cpu: heavyDue, memory: cheapDue, disk: heavyDue)
        scope.processes = visible
        scope.network = heavyDue && (visible || networkWanted)
        if heavyDue { lastHeavy = now }
        if cheapDue { lastCheap = now }
        return scope
    }

    var heavySamples: Int = 0
    var cheapSamples: Int = 0
}

/// 采样计数器：验收口径（定时器 fire 计数）与报告数字都从这里读。
///
/// 为什么用它而不是 powermetrics：powermetrics 需要 sudo，DSH 沙箱里被拦；
/// fire 计数 + 每次快照耗时（µs）足以证明「空闲态采样工作量降幅」。
final class SamplingCounters {
    static let shared = SamplingCounters()

    struct Dump: Codable {
        var mode: String
        var startedAt: Double
        var capturedAt: Double
        var adaptive: Bool
        var alertsEnabled: Bool
        var hiddenWakeups: [Double]
        var intervals: [Double]
        var metrics: [String]
        var cheapSamples: Int
        var heavySamples: Int
        var processScans: Int
        var sentinelPolls: Int
        var visibleSeconds: Double
    }

    private let lock = NSLock()
    private var startedAt = Date().timeIntervalSince1970
    private var wakeups: [Double] = []
    private var intervals: [Double] = []
    private var metrics: [String] = []
    private var cheapSamples = 0
    private var heavySamples = 0
    private var processScans = 0
    private var sentinelPolls = 0
    private var visibleSeconds: Double = 0
    private var lastVisibleTick: Double = 0

    func reset() {
        lock.lock()
        startedAt = Date().timeIntervalSince1970
        wakeups.removeAll()
        intervals.removeAll()
        metrics.removeAll()
        cheapSamples = 0
        heavySamples = 0
        processScans = 0
        sentinelPolls = 0
        visibleSeconds = 0
        lastVisibleTick = 0
        lock.unlock()
    }

    func noteWakeUp(interval: Double, at: Double) {
        lock.lock()
        wakeups.append(at)
        intervals.append(interval)
        // 上限保护：可见态 1s 采样跑 1 小时也只有 3600 个点，超过就丢掉最旧的一半。
        if wakeups.count > 4096 {
            wakeups.removeFirst(2048)
            intervals.removeFirst(2048)
        }
        lock.unlock()
    }

    func noteInterval(interval: Double, metric: String) {
        lock.lock()
        metrics.append(metric)
        if metrics.count > 4096 { metrics.removeFirst(2048) }
        lock.unlock()
    }

    func noteCheapSample() {
        lock.lock(); cheapSamples += 1; lock.unlock()
    }

    func noteHeavySample(visible: Bool) {
        lock.lock()
        heavySamples += 1
        if visible { visibleSeconds += 1 }
        lock.unlock()
    }

    func noteProcessScan() {
        lock.lock(); processScans += 1; lock.unlock()
    }

    func noteSentinelPoll() {
        lock.lock(); sentinelPolls += 1; lock.unlock()
    }

    func dump() -> Dump {
        lock.lock()
        defer { lock.unlock() }
        return Dump(mode: "sampling-stats",
                    startedAt: startedAt,
                    capturedAt: Date().timeIntervalSince1970,
                    adaptive: Prefs.shared.adaptiveSampling,
                    alertsEnabled: Prefs.shared.alertsEnabled,
                    hiddenWakeups: wakeups,
                    intervals: intervals,
                    metrics: metrics,
                    cheapSamples: cheapSamples,
                    heavySamples: heavySamples,
                    processScans: processScans,
                    sentinelPolls: sentinelPolls,
                    visibleSeconds: visibleSeconds)
    }

    /// 验收钩子：`OTTER_SAMPLING_STATS=/path.json` 时把计数器落盘供脚本断言。
    /// `extra` 用来把哨兵的跟踪/轮转状态一起带上（方案A 活体验证用）。
    @discardableResult
    func writeJSON(to path: String, extra: [String: Any] = [:]) -> Bool {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(dump()),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        for (key, value) in extra { object[key] = value }
        guard var payload = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return false }
        if !payload.isEmpty, payload[payload.count - 1] != 0x0A { payload.append(0x0A) }
        return (try? payload.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }
}