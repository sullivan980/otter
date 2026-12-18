import Foundation
import Combine

// MARK: - P2 · 海獭哨兵：每进程行为基线告警
//
// 产品语义：告警不再是「整机 CPU 超过 90%」这种全局静态尺，而是
// 「这台机器上，这个进程平时什么样；现在它偏离了多少」。
//
// 统计设计（每进程固定 120B，见下方字段注释；实测由 OTTER_SELFTEST=sentinel 输出）：
// - EWMA 均值 / 方差（α=2/61）做「平时」基准；
// - P²（5 marker）在线估计自身 p95，报警文案里的「N 倍」用它；
// - CUSUM（k=0.5σ、h=5σ）检测阶跃；触发后基线冻结 5 分钟，避免把异常吸进基线；
// - 冷启动学习期：每进程 <240 样本静默（15s 拍 ≈1 小时）。

/// 每进程基线状态。字段顺序/类型刻意控制到 **132B**：
/// `pid4 + sampleCount4 + startSec4 + ewma4 + ewmaVar4 + cusumUp4 + deviationStart4`
/// `+ deviationEwma4 + prevZ4 + gateStreak1(+pad3) + p95(P²)84 + lastSeen4 + freezeUntil4 = 132`。
/// 24 个跟踪槽位 = 3,168B，硬上限 48 槽 = 6,336B，都在 10KB 预算内（自测实测 stride）。
struct ProcessBaseline {
    var pid: Int32 = 0
    /// 已进入基线的样本数（学习期判断，冻结期不涨）。
    var sampleCount: UInt32 = 0
    /// 进程启动时刻（秒）：pid 复用检测，变了就当新进程重学。
    var startSec: UInt32 = 0
    /// EWMA 均值（CPU %，单核归一口径）。
    var ewma: Float = 0
    /// EWMA 方差（σ̂²）。
    var ewmaVar: Float = 0
    /// CUSUM 上偏累计量（标准化残差口径）。
    var cusumUp: Float = 0
    /// 本次偏离的起点（秒）：CUSUM 从上偏 0 开始累积的时刻，用于「已持续 M 秒」。
    var deviationStart: UInt32 = 0
    /// 快照电平统计：`(1-β)·zf + β·z`（β=0.5，≈2 拍均值），告警门限用它别「干净阶跃」和「噪声游走」。
    var deviationEwma: Float = 0
    /// 上一拍的标准化残差：要求「上一拍也在高位」，单拍毛刺过不了门限。
    var prevZ: Float = 0
    /// 弱门限连续通过次数（强门限立即触发；弱门限要连续两拍）。
    var gateStreak: UInt8 = 0
    /// 在线 p95（5 marker ≈84B）。
    var p95: P2Quantile = P2Quantile()
    /// 最近一次被观测到（秒），用于「退榜后保留 10 分钟」。
    var lastSeen: UInt32 = 0
    /// 基线冻结截止（秒）。
    var freezeUntil: UInt32 = 0

    var sigma: Float { ewmaVar > 0 ? sqrtf(ewmaVar) : 0 }
    var p95Value: Float { p95.value }

    mutating func resetStats(startSec: UInt32) {
        sampleCount = 0
        self.startSec = startSec
        ewma = 0
        ewmaVar = 0
        cusumUp = 0
        deviationStart = 0
        deviationEwma = 0
        prevZ = 0
        gateStreak = 0
        p95.reset()
        freezeUntil = 0
    }
}

/// 单拍观测结果（供告警判定，不落盘）。
struct BaselineOutcome {
    var step: Bool = false
    var stepSigma: Float = 0
    var instant: Float = 0
    var mean: Float = 0
    var sigma: Float = 0
    var p95: Float = 0
    var learning: Bool = true
    var frozen: Bool = false
    var deviationSeconds: Double = 0
}

struct SentinelConfig {
    /// 跟踪集合大小（滚动 top-K by CPU）。
    var topK: Int = 24
    /// 退榜后保留时长（秒）。
    var retentionSeconds: Double = 600
    /// 报警后基线冻结时长（秒）。
    var freezeSeconds: Double = 300
    /// 每进程学习期样本数。
    var learningSamples: UInt32 = 240
    /// 比率规则：「现在 ≥ N × 自己 p95」。
    var ratioTrigger: Float = 3.0
    /// p95 的地板：进程平时几乎不用 CPU 时（p95 < 1%）用 1% 做分母，避免 0.1%→0.5% 也报。
    var ratioP95Floor: Float = 1.0
    /// 比率规则的绝对地板：低于这个 CPU%（单核归一）一律不报，宁少报不错报。
    var minAbsCPU: Float = 8.0
    /// 阶跃规则的绝对地板（比比率规则低：3σ 阶跃的绝对值可能只有 8%）。
    var stepMinAbsCPU: Float = 4.0
    var cusumK: Float = 0.5
    var cusumH: Float = 5
    /// CUSUM 残差封顶：单拍毛刺最多贡献 (zCap−k)=2.5σ，凑不满 h=5σ，
    /// 从结构上保证「一拍尖峰不可能触发阶跃规则」。
    var cusumZCap: Float = 3.0
    /// 阶跃门限（实测调参，见报告「回放验收」）。强门限立即判阶跃；
    /// 弱门限要连续 `gateStreakNeeded` 拍（区分「电平真抬起来」与「白噪声游走刚好顶过 CUSUM」）。
    /// 这组参数在 20 万拍白噪声上误报约 1/23000 拍，同时 3σ 阶跃 60s 内召回 ≈92%。
    var gateZf: Float = 2.2
    var gateZ: Float = 1.8
    var gateWeakZf: Float = 1.5
    var gateWeakZ: Float = 1.2
    var gatePrevZ: Float = 1.0
    var gateStreakNeeded: UInt8 = 2
    var gateBeta: Float = 0.5
    /// 比率规则的持续时长（秒）。
    var duration: Double = 30
    /// 同进程同规则的冷却（秒）。
    var cooldown: Double = 600
    /// 采样空档上限：超过就重新计时（D3 语义）。
    var maxSampleGap: Double = 90
    /// 跟踪集合硬上限（top-K + 10 分钟保留，防止极端 churn 撑爆内存）。
    var maxTracked: Int = 48
    /// 方案A：每拍轮转发现的非跟踪进程数（主人拍板 40；越大发现越快、syscall 越多）。
    var discoveryBatch: Int = 40
    /// 整机基线的最小绝对 CPU% 地板。
    var systemMinAbsCPU: Float = 25.0
    /// 整机基线的学习样本数（30s 拍 ≈ 1 小时）。
    var systemLearningSamples: UInt32 = 120

    static func current(cadence: Double = 15) -> SentinelConfig {
        var c = SentinelConfig()
        c.duration = Prefs.shared.alertDuration
        c.cooldown = max(600, Prefs.shared.alertCooldown)
        c.maxSampleGap = max(60, cadence * 2.5)
        return c
    }
}

struct SentinelAlert {
    /// "proc_baseline" | "system_baseline"
    let kind: String
    let title: String
    let body: String
    let pid: Int32
    let currentCPU: Float
    let ratio: Double
    let sigma: Double
    let sustained: Double
}

/// 一次快照里某进程的瞬时 CPU%（哨兵口径：两次快照的 CPU 时间差 / 墙钟差）。
struct ProcPercentSample {
    var pid: Int32
    var startSec: UInt32
    var cpuPercent: Double
    /// 轮转发现的「第一次见面」样本：只有一生平均，只用于排名入列，不进基线统计。
    var approximate: Bool = false
}

/// 整机指标的基线（只有 CPU 一条，复用同一套统计件）。
struct SystemBaseline {
    var stats = EwmaStats()
    var p95 = P2Quantile()
    var cusum = CusumDetector()
    var sampleCount: UInt32 = 0
    var freezeUntil: UInt32 = 0
    var deviationStart: UInt32 = 0
}

/// 设置页读的学习状态（哨兵在后台线程跑，这里只放已发布快照）。
final class SentinelStatusModel: ObservableObject {
    static let shared = SentinelStatusModel()

    @Published private(set) var tracked: Int = 0
    @Published private(set) var learningReady: Int = 0
    @Published private(set) var maxSamples: UInt32 = 0
    @Published private(set) var learningTarget: UInt32 = 240
    @Published private(set) var lastSnapshot: Date?

    var isLearning: Bool { learningReady < tracked }

    /// 设置页那一行文案：`哨兵学习中 12/24`。
    var summary: String {
        if tracked == 0 {
            return L("哨兵学习中 · 等待首个进程快照", "Sentinel learning · waiting for first snapshot")
        }
        if learningReady >= tracked {
            return L("哨兵已就绪 · 正在看 \(tracked) 个进程",
                     "Sentinel ready · watching \(tracked) processes")
        }
        return L("哨兵学习中 \(learningReady)/\(tracked)",
                 "Sentinel learning \(learningReady)/\(tracked)")
    }

    var detail: String {
        if tracked == 0 { return L("每进程 240 样本（15s 拍约 1 小时）后开始告警",
                                   "Silent until each process has 240 samples (~1h at 15s)") }
        return L("每个进程 \(learningTarget) 样本（最快的一个 \(maxSamples)）",
                 "\(learningTarget) samples per process (best \(maxSamples))")
    }

    fileprivate func publish(tracked: Int, ready: Int, maxSamples: UInt32, target: UInt32, at: Date) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.tracked != tracked { self.tracked = tracked }
            if self.learningReady != ready { self.learningReady = ready }
            if self.maxSamples != maxSamples { self.maxSamples = maxSamples }
            if self.learningTarget != target { self.learningTarget = target }
            self.lastSnapshot = at
        }
    }
}

/// 海獭哨兵：滚动 top-K 跟踪 + 每进程 O(1) 基线 + 基线偏差告警。
///
/// 线程安全：内部状态由一把锁保护，可被采样线程（HUD 可见态顺手更新）与哨兵定时器
/// （HUD 隐藏态）同时调用。告警判定复用 `AlertMonitor` 的 D3 语义（持续时长 / 冷却 /
/// 采样空档），但用**独立实例**，避免和主线程的静态阈值规则抢状态。
final class ProcessSentinel {
    static let shared = ProcessSentinel()

    private let lock = NSLock()
    private var config = SentinelConfig()
    private var baselines: [Int32: ProcessBaseline] = [:]
    private var deltas = ProcDeltaTable()
    private var system = SystemBaseline()
    private var monitor = AlertMonitor()
    private var lastIngestAt: Double = 0
    private var lastSystemAt: Double = 0
    private var lastStatusPublish: Double = 0
    /// 方案A 的轮转游标（跨拍保留）与最近一轮的覆盖信息。
    private var sweepCursor: Int = 0
    private(set) var lastSweptSamples: Int = 0
    private(set) var lastSweepVisited: Int = 0
    private(set) var lastTrackedLive: Int = 0
    private(set) var discoveryCycleTicks: Int = 0
    private(set) var lastLivePidCount: Int = 0

    /// 代码内计数器（自测/报告口径）：实际做过快照的次数、见过的最大 pid 数等。
    private(set) var snapshotCount = 0
    /// 每拍全流程耗时累计（扫描 + 统计 + 告警判定），用于「哨兵实际占用多少 CPU」的证据口径。
    private(set) var totalPollMs: Double = 0
    /// 其中花在 libproc（probe/sweep）上的部分；差值就是统计/记账/告警判定。
    private(set) var totalProbeMs: Double = 0
    private(set) var maxPollMs: Double = 0
    private(set) var pollCount = 0
    private(set) var ingestCount = 0
    private(set) var alertCount = 0
    private(set) var lastSnapshotPidCount = 0
    /// 整机基线的最新 p95（设置页/自测只读展示用）。
    private(set) var systemP95: Float = 0
    private(set) var systemMean: Float = 0
    private(set) var systemSamples: UInt32 = 0

    /// 自测注入：自测进程不得读写用户偏好（否则会污染主人的设置，也会被用户设置干扰）。
    struct TestOverrides {
        var active: Bool = true
        var processAlerts: Bool = true
        var systemAlerts: Bool = true
        var cadence: Double = 15
    }

    var testOverrides: TestOverrides?
    /// 自测/量测时可以关掉设置页状态发布（避免成千上万个 main-async 块干扰内存量测）。
    var publishStatus = true

    init() {}

    // MARK: - 开关

    /// 总开关 + 每类告警开关都开时才算「活跃」；任何一个关掉都零采样开销。
    var isActive: Bool {
        if let o = testOverrides { return o.active && (o.processAlerts || o.systemAlerts) }
        return Prefs.shared.sentinelEnabled
            && (Prefs.shared.sentinelProcessEnabled || Prefs.shared.sentinelSystemEnabled)
    }

    var processAlertsEnabled: Bool {
        testOverrides.map(\.processAlerts) ?? Prefs.shared.sentinelProcessEnabled
    }

    var systemAlertsEnabled: Bool {
        testOverrides.map(\.systemAlerts) ?? Prefs.shared.sentinelSystemEnabled
    }

    /// 采样节拍（秒）：生产读设置项，自测用注入值。
    var cadenceSeconds: Double {
        testOverrides.map(\.cadence) ?? Prefs.shared.sentinelCadence
    }

    /// 关掉总开关时清空所有状态（内存回到零，重新打开从学习期开始）。
    func reset() {
        lock.lock()
        baselines.removeAll(keepingCapacity: false)
        deltas.reset()
        system = SystemBaseline()
        monitor.reset()
        lastIngestAt = 0
        lastSystemAt = 0
        lock.unlock()
        guard publishStatus else { return }
        SentinelStatusModel.shared.publish(tracked: 0, ready: 0, maxSamples: 0,
                                           target: config.learningSamples, at: Date())
    }

    /// 只读快照（自测/报告用）：跟踪数、已学满数、最大样本数、当前状态字节。
    struct StateDigest {
        var tracked: Int
        var learningReady: Int
        var maxSamples: UInt32
        var baselineBytes: Int
        var deltaRows: Int
        var deltaBytes: Int
        var stride: Int
        var systemSamples: UInt32
        var sweptSamples: Int
        var sweepVisited: Int
        var livePids: Int
        var discoveryCycleTicks: Int
        var pollCount: Int
        var totalPollMs: Double
        var totalProbeMs: Double
        var maxPollMs: Double
    }

    func digest() -> StateDigest {
        lock.lock()
        defer { lock.unlock() }
        var ready = 0
        var maxSamples: UInt32 = 0
        for b in baselines.values {
            if b.sampleCount >= config.learningSamples { ready += 1 }
            maxSamples = max(maxSamples, b.sampleCount)
        }
        return StateDigest(tracked: baselines.count,
                           learningReady: ready,
                           maxSamples: maxSamples,
                           baselineBytes: baselines.count * MemoryLayout<ProcessBaseline>.stride,
                           deltaRows: deltas.rowCount,
                           deltaBytes: deltas.bytes,
                           stride: MemoryLayout<ProcessBaseline>.stride,
                           systemSamples: system.sampleCount,
                           sweptSamples: lastSweptSamples,
                           sweepVisited: lastSweepVisited,
                           livePids: lastLivePidCount,
                           discoveryCycleTicks: discoveryCycleTicks,
                           pollCount: pollCount,
                           totalPollMs: totalPollMs,
                           totalProbeMs: totalProbeMs,
                           maxPollMs: maxPollMs)
    }

    // MARK: - 采样入口

    /// 生产入口：做一轮「跟踪全采 + 轮转发现」快照并更新基线（方案A）。
    ///
    /// 只在 HUD 隐藏态由哨兵定时器调用；HUD 可见态走 `ingest(_:now:)`（采样器顺手喂全量，零额外 syscall）。
    /// 轮转游标跨拍保留，`discoveryCycleTicks` 就是「走完一圈要几拍」——
    /// 即**新进程最迟被扫到的拍数**（不知道它是不是怪兽之前，只能等轮到它）。
    @discardableResult
    func poll(now: Date = Date()) -> [SentinelAlert] {
        guard isActive else { return [] }
        let begin = DispatchTime.now().uptimeNanoseconds
        defer {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000.0
            lock.lock()
            pollCount += 1
            totalPollMs += ms
            if ms > maxPollMs { maxPollMs = ms }
            lock.unlock()
        }
        lock.lock()
        let tracked = Set(baselines.keys)
        let cursor = sweepCursor
        let batch = config.discoveryBatch
        let coldStart = baselines.isEmpty
        lock.unlock()

        // 冷启动首拍全量：把全表的差分行一次种下，之后轮转切片才有「上一圈」可比。
        // 不然每拍扫到的都是没基线的新 pid，要等一整圈才有人被算出来。
        if coldStart {
            let probeBegin = DispatchTime.now().uptimeNanoseconds
            let samples = ProcessProbe.snapshot()
            let probeMs = Double(DispatchTime.now().uptimeNanoseconds - probeBegin) / 1_000_000.0
            lock.lock()
            totalProbeMs += probeMs
            snapshotCount += 1
            lastSnapshotPidCount = samples.count
            lastLivePidCount = samples.count
            lastSweptSamples = samples.count
            lastSweepVisited = samples.count
            lastTrackedLive = 0
            lock.unlock()
            return ingest(samples, now: now, retainingDeltas: true, livePids: samples.map(\.pid))
        }

        let probeBegin = DispatchTime.now().uptimeNanoseconds
        let sweep = ProcessProbe.sweep(tracked: tracked, rotationLimit: batch, cursor: cursor)
        let probeMs = Double(DispatchTime.now().uptimeNanoseconds - probeBegin) / 1_000_000.0

        lock.lock()
        totalProbeMs += probeMs
        snapshotCount += 1
        lastSnapshotPidCount = sweep.allPids.count
        lastLivePidCount = sweep.allPids.count
        lastSweptSamples = sweep.samples.count
        lastSweepVisited = sweep.visited
        lastTrackedLive = sweep.trackedLive
        sweepCursor = sweep.nextCursor
        let untracked = max(0, sweep.allPids.count - sweep.trackedLive)
        discoveryCycleTicks = batch > 0 ? (untracked + batch - 1) / batch : 0
        lock.unlock()

        return ingest(sweep.samples, now: now, retainingDeltas: true, livePids: sweep.allPids)
    }

    /// 发现延迟上限（拍）：`ceil(非跟踪 pid 数 / 每拍轮转名额)`。
    /// 冷启动（进程第一次被扫到、还没有差分基线）要再等一圈才能算出窗口平均，所以是 2 个周期。
    static func discoveryBoundTicks(totalPids: Int, trackedPids: Int, batch: Int, coldStart: Bool) -> Int {
        guard batch > 0 else { return 0 }
        let untracked = max(0, totalPids - trackedPids)
        let cycle = (untracked + batch - 1) / batch
        return coldStart ? cycle * 2 : cycle
    }

    /// 采样器（HUD 可见态）顺手喂数据的入口：不再额外调用任何 syscall。
    @discardableResult
    func ingest(_ samples: [ProcSample], now: Date) -> [SentinelAlert] {
        ingest(samples, now: now, retainingDeltas: false, livePids: nil)
    }

    /// `retainingDeltas=true` 时只刷新本拍扫到的进程，其余差分行保留（方案A 轮转发现必需），
    /// 并按当前存活 pid 释放已退出进程的行。
    @discardableResult
    private func ingest(_ samples: [ProcSample], now: Date,
                        retainingDeltas: Bool, livePids: [Int32]?) -> [SentinelAlert] {
        guard isActive, !samples.isEmpty else { return [] }
        let wall = now.timeIntervalSince1970
        lock.lock()
        // 节拍抽稀：HUD 可见态被 1s 采样驱动，这里按哨兵自己的节拍取点，
        // 保证每进程统计窗口一致（否则基线会被 1s 窗口的低噪声污染）。
        let cadence = cadenceSeconds
        if lastIngestAt > 0 && wall - lastIngestAt < cadence * 0.75 {
            lock.unlock()
            return []
        }
        var approximated: [Int32: Double] = [:]
        let instant: [Int32: Double]
        if retainingDeltas {
            let delta = deltas.updateRetaining(samples, wall: wall, livePids: Set(livePids ?? []))
            instant = delta.instant
            approximated = delta.approximated
        } else {
            instant = deltas.update(samples, wall: wall)
        }
        lastIngestAt = wall
        let hasBaseline = deltas.hasBaseline
        lock.unlock()
        guard hasBaseline, !instant.isEmpty else { return [] }

        var rows: [ProcPercentSample] = []
        rows.reserveCapacity(instant.count + approximated.count)
        for sample in samples {
            if let cpu = instant[sample.pid] {
                rows.append(ProcPercentSample(pid: sample.pid, startSec: sample.startSec, cpuPercent: cpu))
            } else if let rough = approximated[sample.pid] {
                rows.append(ProcPercentSample(pid: sample.pid, startSec: sample.startSec,
                                              cpuPercent: rough, approximate: true))
            }
        }
        return ingestPercents(rows, now: now)
    }

    /// 核心：用「已算好的瞬时 CPU%」更新基线并评估告警。
    /// 自测（OTTER_SELFTEST=sentinel）直接注入合成序列走这条路。
    @discardableResult
    func ingestPercents(_ rows: [ProcPercentSample], now: Date) -> [SentinelAlert] {
        guard isActive else { return [] }
        let nowSec = UInt32(max(0, min(Double(UInt32.max - 1), now.timeIntervalSince1970.rounded())))

        lock.lock()
        defer { lock.unlock() }
        ingestCount += 1

        let cfg = config
        let ranked = rows.sorted { $0.cpuPercent > $1.cpuPercent }
        var members = Set<Int32>()
        for row in ranked.prefix(cfg.topK) { members.insert(row.pid) }

        // 1) 跟踪集合 = 本轮 top-K ∪ 近 10 分钟退榜者（滞回），硬上限 maxTracked。
        var tracking: [Int32] = []
        tracking.append(contentsOf: members)
        if cfg.retentionSeconds > 0 {
            var retained: [(pid: Int32, lastSeen: UInt32)] = []
            for (pid, b) in baselines where !members.contains(pid) {
                let age = Double(nowSec) - Double(b.lastSeen)
                if age <= cfg.retentionSeconds { retained.append((pid, b.lastSeen)) }
            }
            retained.sort { $0.lastSeen > $1.lastSeen }
            let room = max(0, cfg.maxTracked - tracking.count)
            tracking.append(contentsOf: retained.prefix(room).map(\.pid))
        }

        var alerts: [SentinelAlert] = []
        var byPid: [Int32: ProcPercentSample] = [:]
        byPid.reserveCapacity(rows.count)
        for row in rows { byPid[row.pid] = row }

        for pid in tracking {
            guard let row = byPid[pid] else { continue }
            var baseline = baselines[pid] ?? ProcessBaseline(pid: pid, startSec: row.startSec, lastSeen: nowSec)
            if baseline.startSec != row.startSec {
                // pid 复用：当作新进程重学，绝不把旧进程的基线套上去。
                baseline.resetStats(startSec: row.startSec)
            }
            if row.approximate && baseline.sampleCount == 0 {
                // 轮转「第一次见面」：只入列（下一拍有真实差分后再开始学），不进基线统计。
                baseline.lastSeen = nowSec
                baselines[pid] = baseline
                continue
            }
            let outcome = Self.observe(&baseline, cpu: Float(row.cpuPercent), now: nowSec, config: cfg)
            // 滞回只对「本轮还在 top-K」的进程续期；掉榜后保留 10 分钟（lastSeen 停住）再退场。
            if members.contains(pid) { baseline.lastSeen = nowSec }
            baselines[pid] = baseline

            guard processAlertsEnabled, !outcome.learning else { continue }
            let p95 = max(outcome.p95, cfg.ratioP95Floor)
            let ratio = outcome.instant / p95
            let ratioActive = outcome.instant >= cfg.minAbsCPU && ratio >= cfg.ratioTrigger
            let ratioFire = monitor.track(key: "sentinel.ratio.\(pid)",
                                          active: ratioActive,
                                          now: now,
                                          duration: cfg.duration,
                                          cooldown: cfg.cooldown,
                                          maxSampleGap: cfg.maxSampleGap)
            // CUSUM 阶跃：h=5σ 已经把「连续多拍偏离」积分进去了，这里不再叠加 duration。
            let stepFire = outcome.step
                && monitor.track(key: "sentinel.step.\(pid)",
                                 active: true, now: now,
                                 duration: 0,
                                 cooldown: cfg.cooldown,
                                 maxSampleGap: cfg.maxSampleGap)
            guard ratioFire || stepFire else { continue }

            let name = ProcNameCache.shared.name(pid: pid, startSec: baseline.startSec, now: now.timeIntervalSince1970)
            let sustained = outcome.step
                ? max(0, Double(nowSec) - Double(baseline.deviationStart))
                : monitor.sustained(key: "sentinel.ratio.\(pid)", now: now)
            alerts.append(Self.makeProcessAlert(name: name, pid: pid,
                                                instant: outcome.instant, p95: outcome.p95,
                                                ratio: Double(ratio), sigma: Double(outcome.stepSigma),
                                                step: stepFire, sustained: sustained))
        }

        // 2) 退场：10 分钟没再被观测到的进程释放状态与告警计时。
        var expired: [Int32] = []
        for (pid, b) in baselines where Double(nowSec) - Double(b.lastSeen) > cfg.retentionSeconds {
            expired.append(pid)
        }
        for pid in expired {
            baselines.removeValue(forKey: pid)
            monitor.clear(prefix: "sentinel.ratio.\(pid)")
            monitor.clear(prefix: "sentinel.step.\(pid)")
        }

        if !alerts.isEmpty { alertCount += alerts.count }
        publishStatusLocked(now: now, nowSec: nowSec)
        return alerts
    }

    /// 单进程单拍更新（纯函数式，便于自测复现）。
    ///
    /// 告警判定 = **CUSUM 检出 + 干净阶跃门限**：
    /// 1. CUSUM（k=0.5σ、h=5σ、单拍残差封顶 3σ）发现「最近累计偏离」；
    /// 2. 门限（`deviationEwma ≥ 1.8σ`、`本拍 ≥ 1.5σ`、`上一拍 ≥ 1.0σ`、`绝对 CPU ≥ 4%`）
    ///    区分「电平真的抬上去了」与「噪声游走刚好把 CUSUM 顶过线」；
    /// 3. 未过门限时保留 CUSUM 状态，下一拍照样复核（阶跃会持续在高位，能补上确认）。
    /// 触发后：基线冻结 5 分钟（均值/方差/p95 都不吃这次异常），CUSUM 与门限统计归零。
    static func observe(_ baseline: inout ProcessBaseline,
                        cpu: Float, now: UInt32, config: SentinelConfig) -> BaselineOutcome {
        var outcome = BaselineOutcome()
        outcome.instant = cpu
        let frozen = Double(now) < Double(baseline.freezeUntil)
        outcome.frozen = frozen
        let preMean = baseline.ewma
        let preSigma = max(baseline.ewmaVar > 0 ? sqrtf(baseline.ewmaVar) : 0, 0.05)
        let preP95 = baseline.p95Value
        outcome.mean = preMean
        outcome.sigma = preSigma
        outcome.p95 = preP95
        outcome.learning = baseline.sampleCount < config.learningSamples
        outcome.deviationSeconds = baseline.deviationStart > 0 ? Double(now) - Double(baseline.deviationStart) : 0

        // 标准化残差 + 快照电平（冻结期也更新：它描述「当前电平 vs 旧基线」）。
        let z = (cpu - preMean) / preSigma
        let beta = min(max(config.gateBeta, 0.05), 1)
        baseline.deviationEwma = (1 - beta) * baseline.deviationEwma + beta * z
        let zf = baseline.deviationEwma
        let prevZ = baseline.prevZ
        baseline.prevZ = z

        if !frozen && !outcome.learning {
            let preUp = baseline.cusumUp
            baseline.cusumUp = max(0, baseline.cusumUp + min(z, config.cusumZCap) - config.cusumK)
            if preUp == 0 && baseline.cusumUp > 0 {
                baseline.deviationStart = now
            }
            if baseline.cusumUp > config.cusumH {
                let strong = zf >= config.gateZf && z >= config.gateZ && cpu >= config.stepMinAbsCPU
                let weak = zf >= config.gateWeakZf && z >= config.gateWeakZ
                    && prevZ >= config.gatePrevZ && cpu >= config.stepMinAbsCPU
                var gate = false
                if strong {
                    gate = true
                } else if weak {
                    baseline.gateStreak = baseline.gateStreak &+ 1
                    gate = baseline.gateStreak >= max(1, config.gateStreakNeeded)
                } else {
                    baseline.gateStreak = 0
                }
                if gate {
                    baseline.gateStreak = 0
                    baseline.cusumUp = 0
                    baseline.deviationEwma = 0
                    baseline.freezeUntil = now &+ UInt32(max(0, config.freezeSeconds))
                    if baseline.deviationStart == 0 { baseline.deviationStart = now }
                    outcome.step = true
                    outcome.stepSigma = z
                    outcome.deviationSeconds = Double(now) - Double(baseline.deviationStart)
                    return outcome
                }
                // 未过门限：保留 CUSUM 状态，下一拍继续复核（阶跃会持续在高位，弱门限能补上确认）。
            } else if baseline.cusumUp == 0 {
                baseline.deviationStart = 0
            }
        }

        guard !frozen else {
            // 冻结期：基线不动（不让异常吸进「平时」），但比率规则仍可基于冻结基线告警。
            return outcome
        }

        var stats = EwmaStats()
        stats.alpha = 2.0 / 61.0
        // 复用存量的均值/方差，避免每拍重建结构（EWMA 的 update 需要 count>0 才不会重置基准）。
        stats.restore(mean: baseline.ewma, variance: baseline.ewmaVar, count: baseline.sampleCount)
        stats.update(cpu)
        baseline.ewma = stats.mean
        baseline.ewmaVar = stats.variance
        baseline.p95.update(cpu)
        baseline.sampleCount = stats.count
        outcome.mean = baseline.ewma
        outcome.sigma = baseline.sigma
        outcome.p95 = baseline.p95Value
        outcome.learning = baseline.sampleCount < config.learningSamples
        return outcome
    }

    /// 整机基线：CPU 指标的单指标版本（HUD 隐藏态每拍喂一次，内部按 15s 抽稀）。
    @discardableResult
    func observeSystem(cpuPercent: Double, now: Date) -> [SentinelAlert] {
        guard isActive, systemAlertsEnabled else { return [] }
        let wall = now.timeIntervalSince1970
        lock.lock()
        defer { lock.unlock() }
        if lastSystemAt > 0 && wall - lastSystemAt < 14.0 { return [] }
        lastSystemAt = wall
        let nowSec = UInt32(max(0, min(Double(UInt32.max - 1), wall.rounded())))
        let cfg = config
        let frozen = Double(nowSec) < Double(system.freezeUntil)

        let instant = Float(cpuPercent)
        let preMean = system.stats.mean
        let preSigma = max(system.stats.sigma, 0.05)
        let preP95 = system.p95.value
        let learning = system.sampleCount < cfg.systemLearningSamples

        var step = false
        if !frozen {
            let preUp = system.cusum.up
            let dir = system.cusum.update(value: instant, mean: preMean, sigma: preSigma)
            if preUp == 0 && system.cusum.up > 0 { system.deviationStart = nowSec }
            if dir != 0 {
                step = true
                system.freezeUntil = nowSec &+ UInt32(max(0, cfg.freezeSeconds))
                if system.deviationStart == 0 { system.deviationStart = nowSec }
            } else {
                system.stats.update(instant)
                system.p95.update(instant)
                system.sampleCount = system.stats.count
                if system.cusum.up == 0 { system.deviationStart = 0 }
            }
        }

        systemP95 = system.p95.value
        systemMean = system.stats.mean
        systemSamples = system.sampleCount
        guard !learning else { return [] }

        let p95 = max(preP95, 2.0)
        let ratio = instant / p95
        let ratioActive = instant >= cfg.systemMinAbsCPU && ratio >= cfg.ratioTrigger
        let ratioFire = monitor.track(key: "sentinel.system.ratio", active: ratioActive, now: now,
                                      duration: cfg.duration, cooldown: cfg.cooldown,
                                      maxSampleGap: cfg.maxSampleGap)
        let stepFire = step && monitor.track(key: "sentinel.system.step", active: true, now: now,
                                             duration: 0, cooldown: cfg.cooldown,
                                             maxSampleGap: cfg.maxSampleGap)
        guard ratioFire || stepFire else { return [] }

        let sustained = step
            ? max(0, Double(nowSec) - Double(system.deviationStart))
            : monitor.sustained(key: "sentinel.system.ratio", now: now)
        let alert = SentinelAlert(
            kind: "system_baseline",
            title: L("整机 CPU 偏离了它自己的基线", "System CPU moved away from its own baseline"),
            body: L("整机 CPU 现在 \(Self.pct(instant))，平时 p95 \(Self.pct(preP95))（\(Self.ratioText(ratio, step: stepFire)) 倍），已持续 \(Int(sustained.rounded())) 秒。",
                    "System CPU now \(Self.pct(instant)), own p95 \(Self.pct(preP95)) (\(Self.ratioText(ratio, step: stepFire))×), sustained \(Int(sustained.rounded()))s."),
            pid: 0, currentCPU: instant, ratio: Double(ratio),
            sigma: Double((instant - preMean) / preSigma), sustained: sustained)
        alertCount += 1
        return [alert]
    }

    static func makeProcessAlert(name: String, pid: Int32, instant: Float, p95: Float,
                                         ratio: Double, sigma: Double, step: Bool,
                                         sustained: Double) -> SentinelAlert {
        let seconds = Int(max(0, sustained.rounded()))
        let prefix = step ? L("基线阶跃 +\(String(format: "%.1f", max(0, sigma)))σ，", "baseline step +\(String(format: "%.1f", max(0, sigma)))σ, ") : ""
        return SentinelAlert(
            kind: "proc_baseline",
            title: L("\(name) 的 CPU 超出自己的平常水平", "\(name) is above its own usual CPU"),
            body: L("\(prefix)\(name) 当前 CPU \(pct(instant))，是它自己平时 p95（\(pct(p95))）的 \(ratioText(Float(ratio), step: step)) 倍，已持续 \(seconds) 秒。",
                    "\(prefix)\(name) CPU now \(pct(instant)), \(ratioText(Float(ratio), step: step))× its own p95 (\(pct(p95))), sustained \(seconds)s."),
            pid: pid, currentCPU: instant, ratio: ratio, sigma: sigma, sustained: sustained)
    }

    private static func pct(_ v: Float) -> String {
        v >= 100 ? String(format: "%.0f%%", v) : String(format: "%.1f%%", v)
    }

    private static func ratioText(_ ratio: Float, step: Bool) -> String {
        if ratio >= 10 { return String(format: "%.0f", ratio) }
        return String(format: "%.1f", ratio)
    }

    private func publishStatusLocked(now: Date, nowSec: UInt32) {
        guard publishStatus else { return }
        // 1s 节流：设置页不需要每一拍都刷新。
        let wall = now.timeIntervalSince1970
        guard wall - lastStatusPublish >= 1 || lastStatusPublish == 0 else { return }
        lastStatusPublish = wall
        var ready = 0
        var maxSamples: UInt32 = 0
        for b in baselines.values {
            if b.sampleCount >= config.learningSamples { ready += 1 }
            maxSamples = max(maxSamples, b.sampleCount)
        }
        SentinelStatusModel.shared.publish(tracked: baselines.count, ready: ready,
                                           maxSamples: maxSamples,
                                           target: config.learningSamples, at: now)
    }

    /// 自测可注入的配置/节拍（生产保持默认）。
    func configure(_ cfg: SentinelConfig) {
        lock.lock()
        config = cfg
        lock.unlock()
    }

    func currentConfig() -> SentinelConfig {
        lock.lock()
        defer { lock.unlock() }
        return config
    }

    func clearAllStateForTest() {
        reset()
    }
}
