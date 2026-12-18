import Foundation
import Darwin

// MARK: - OTTER_SELFTEST=sentinel
//
// P2「海獭哨兵」回放验收（纯逻辑，不读用户偏好、不发通知、不起 GUI）：
// 1. 在线统计件精度（P² p95 / EWMA）；
// 2. 每进程状态字节数（stride 精确值 + footprint 差分实测）；
// 3. 学习期静默、基线冻结、top-K 滞回、pid 复用、跟踪上限；
// 4. 合成序列回放：平稳 / ±3σ 阶跃 / 单拍尖峰 / 慢漂移；
// 5. 与「全局静态阈值」方案在同一序列上的召回/误报对比（长跑 20 万拍 + 阶跃试验）；
// 6. libproc 快照耗时（空闲态成本预算）、关闭开关后的零采样。

/// 确定性随机源（xorshift64），保证自测可复现。
struct SentinelRand {
    private var state: UInt64
    init(seed: UInt64) {
        state = seed &* 6364136223846793005 &+ 1442695040888963407
        if state == 0 { state = 0x9E3779B97F4A7C15 }
    }
    mutating func nextUnit() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(state % 10_000_000) / 10_000_000.0
    }
    mutating func gaussian() -> Double {
        var u1 = nextUnit()
        if u1 < 1e-12 { u1 = 1e-12 }
        let u2 = nextUnit()
        return sqrt(-2 * log(u1)) * cos(2 * Double.pi * u2)
    }
}

enum SentinelScenarioKind {
    case stationary
    case stepUp
    case stepDown
    case spike
    case drift
}

struct SentinelScenario {
    var kind: SentinelScenarioKind
    var values: [Double]
    var stepTick: Int
    var mu: Double
    var sigma: Double
}

func makeSentinelScenario(kind: SentinelScenarioKind, seed: UInt64, ticks: Int = 600,
                          stepTick: Int = 300, stepSigmas: Double = 3.0,
                          mu: Double = 5.0, sigma: Double = 1.0,
                          driftPerTick: Double = 0.004) -> SentinelScenario {
    var rnd = SentinelRand(seed: seed)
    var values: [Double] = []
    values.reserveCapacity(ticks)
    for t in 0..<ticks {
        var m = mu
        switch kind {
        case .stationary: break
        case .stepUp: if t >= stepTick { m = mu + stepSigmas * sigma }
        case .stepDown: if t >= stepTick { m = mu - stepSigmas * sigma }
        case .drift: m = mu + driftPerTick * Double(t)
        case .spike: break
        }
        var v = rnd.gaussian() * sigma + m
        if kind == .spike && t == stepTick { v = 45.0 }
        values.append(max(0, v))
    }
    return SentinelScenario(kind: kind, values: values, stepTick: stepTick, mu: mu, sigma: sigma)
}

/// 用哨兵自己的判定链跑一条合成序列，返回告警拍下标。
func runSentinelScenario(_ scenario: SentinelScenario, config: SentinelConfig) -> [Int] {
    let sentinel = ProcessSentinel()
    sentinel.testOverrides = ProcessSentinel.TestOverrides(active: true, processAlerts: true,
                                                           systemAlerts: false, cadence: 15)
    sentinel.publishStatus = false
    sentinel.configure(config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    var alertTicks: [Int] = []
    for (t, v) in scenario.values.enumerated() {
        let now = base.addingTimeInterval(Double(t) * 15)
        let alerts = sentinel.ingestPercents([ProcPercentSample(pid: 4242, startSec: 77, cpuPercent: v)], now: now)
        if !alerts.isEmpty { alertTicks.append(t) }
    }
    return alertTicks
}

/// 全局静态阈值方案（现有 AlertMonitor 语义）：学习期用前 240 拍拟合 μ+kσ，
/// 之后连续 2 拍超阈值 → 告警一次（冷却 600s = 40 拍）。
func runStaticScenario(_ scenario: SentinelScenario, k: Double, learning: Int = 240) -> [Int] {
    let head = scenario.values.prefix(learning)
    guard head.count >= 10 else { return [] }
    let mean = head.reduce(0, +) / Double(head.count)
    let variance = head.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(head.count)
    let sd = sqrt(max(variance, 1e-6))
    let threshold = mean + k * sd
    var alertTicks: [Int] = []
    var aboveRun = 0
    var lastFire = -10_000
    for (t, v) in scenario.values.enumerated() {
        if t < learning { continue }
        if v >= threshold {
            aboveRun += 1
        } else {
            aboveRun = 0
        }
        if aboveRun >= 2 && t - lastFire >= 40 {
            alertTicks.append(t)
            lastFire = t
            aboveRun = 0
        }
    }
    return alertTicks
}

private func physFootprintBytes() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    return Int(info.phys_footprint)
}

/// 每进程状态实测：建 N 个哨兵、每个跟踪 24 个进程各 40 拍，用进程 footprint 差分
/// 除以 (N×24) 得到「含字典桶/结构头开销」的每进程字节数。
///
/// footprint 的最小分配粒度是页（16KB）：逐轮无关分配会把 delta 整体抬高一页，
/// 换算到每进程约 5.3B，二进制布局不同会出现 256 → 264/266.7 的整页跳变。
/// 用 1024 个实例 + 16 个预热实例把「整页噪声」摊薄到每进程 0.65B 量级，
/// 阈值 272B 仍按严格测试口径断言；结构体 stride（≤160B）与 state24（≤10KB）不变。
private func measurePerProcessBytes() -> (perProcess: Double, instances: Int, processes: Int) {
    let instances = 1024
    let processes = 24
    let ticks = 40
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    var rows: [ProcPercentSample] = []

    func feed(_ s: ProcessSentinel) {
        for t in 0..<ticks {
            rows.removeAll(keepingCapacity: true)
            for p in 0..<processes {
                // 平稳小值：不触发告警，只建立统计状态。
                let v = 2.0 + 0.1 * Double(p % 3)
                rows.append(ProcPercentSample(pid: Int32(10_000 + p), startSec: 55, cpuPercent: v))
            }
            _ = s.ingestPercents(rows, now: base.addingTimeInterval(Double(t) * 15))
        }
    }

    // 预热：先在测量窗口之外建 16 个同构实例并保持存活。首次大分配会整页
    // 落进 footprint 差分（经典 256 → 266.7 B 跳变）；把这批页算进 before，
    // 后面 128 个实例的差分就只反映状态本身，不受二进制布局/分配器页缓存影响。
    var warmKeep: [ProcessSentinel] = []
    for _ in 0..<16 {
        let s = ProcessSentinel()
        s.testOverrides = ProcessSentinel.TestOverrides(active: true, processAlerts: true,
                                                        systemAlerts: false, cadence: 15)
        s.publishStatus = false
        feed(s)
        warmKeep.append(s)
    }

    let before = physFootprintBytes()
    var keep: [ProcessSentinel] = []
    keep.reserveCapacity(instances)
    for _ in 0..<instances {
        let s = ProcessSentinel()
        s.testOverrides = ProcessSentinel.TestOverrides(active: true, processAlerts: true,
                                                        systemAlerts: false, cadence: 15)
        s.publishStatus = false
        feed(s)
        keep.append(s)
    }
    let after = physFootprintBytes()
    let delta = max(0, after - before)
    let perProcess = Double(delta) / Double(instances * processes)
    withExtendedLifetime(warmKeep) {}
    withExtendedLifetime(keep) {}
    return (perProcess, instances, processes)
}

/// 方案A 覆盖率验证（纯逻辑，合成 pid 列表）：一个轮转周期内每个非跟踪 pid 恰好被访问一次，
/// 并且任意 pid 两次被访问的最大间隔 ≤ 周期拍数。
private func simulateRotation(totalPids: Int, trackedCount: Int, batch: Int) -> (cycle: Int, covered: Int,
                                                                                maxGap: Int, untracked: Int) {
    let pids = (0..<totalPids).map { Int32(1000 + $0) }
    let tracked = Set(pids.prefix(trackedCount))
    var cursor = 0
    var lastSeen: [Int32: Int] = [:]
    var visits: [Int32: Int] = [:]
    var tick = 0
    var maxGap = 0
    while tick < totalPids * 2 + batch {
        let slice = ProcessProbe.rotationSlice(pids: pids, tracked: tracked, limit: batch, cursor: cursor)
        for pid in slice.pids {
            if let previous = lastSeen[pid] { maxGap = max(maxGap, tick - previous) }
            lastSeen[pid] = tick
            visits[pid, default: 0] += 1
        }
        cursor = slice.next
        tick += 1
        let untracked = totalPids - trackedCount
        if visits.count == untracked && tick >= (untracked + batch - 1) / batch { break }
    }
    let untracked = totalPids - trackedCount
    let cycle = batch > 0 ? (untracked + batch - 1) / batch : 0
    return (cycle, visits.count, maxGap, untracked)
}

/// 方案A 成本：24 跟踪 + 40 轮转 与 全量快照 的实测对比。
private func measureSweepCost() -> (sweepMs: Double, fullMs: Double, visited: Int, samples: Int, pids: Int) {
    let live = ProcessProbe.livePids()
    guard !live.isEmpty else { return (0, 0, 0, 0, 0) }
    let tracked = Set(live.prefix(24))
    var sweepSamples: [Double] = []
    var visited = 0
    var sampleCount = 0
    for i in 0..<20 {
        let begin = DispatchTime.now().uptimeNanoseconds
        let sweep = ProcessProbe.sweep(tracked: tracked, rotationLimit: 40, cursor: i * 40)
        let end = DispatchTime.now().uptimeNanoseconds
        sweepSamples.append(Double(end - begin) / 1_000_000.0)
        visited = sweep.visited
        sampleCount = sweep.samples.count
    }
    sweepSamples.sort()
    let full = measureSnapshotCost()
    return (sweepSamples[sweepSamples.count / 2], full.ms, visited, sampleCount, live.count)
}

private func measureSnapshotCost() -> (ms: Double, pids: Int) {
    var samples: [Double] = []
    var pidCount = 0
    for _ in 0..<20 {
        let begin = DispatchTime.now().uptimeNanoseconds
        let rows = ProcessProbe.snapshot()
        let end = DispatchTime.now().uptimeNanoseconds
        pidCount = max(pidCount, rows.count)
        samples.append(Double(end - begin) / 1_000_000.0)
    }
    samples.sort()
    return (samples.isEmpty ? 0 : samples[samples.count / 2], pidCount)
}

// MARK: - 主入口

func runSelfTestSentinel() {
    var baseConfig = SentinelConfig()
    baseConfig.duration = 30
    baseConfig.cooldown = 600
    baseConfig.maxSampleGap = 45
    baseConfig.learningSamples = 240
    let learning = Int(baseConfig.learningSamples)
    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    var failures: [String] = []
    func expect(_ cond: Bool, _ name: String) {
        if !cond { failures.append(name) }
    }

    var gate = SentinelNotificationGate()
    func processAlert(_ pid: Int32, _ cpu: Float) -> SentinelAlert {
        ProcessSentinel.makeProcessAlert(name: "Chrome", pid: pid, instant: cpu, p95: 9.3,
                                        ratio: Double(cpu / 9.3), sigma: 3.8, step: true, sustained: 30)
    }
    expect(!gate.allows(processAlert(1, 14.6), now: baseDate), "quietLowCPU")
    expect(gate.allows(processAlert(1, 30), now: baseDate), "notifyHighCPU")
    expect(!gate.allows(processAlert(2, 70), now: baseDate.addingTimeInterval(1799)), "sharedCooldown")
    expect(gate.allows(processAlert(2, 70), now: baseDate.addingTimeInterval(1800)), "cooldownExpired")

    // 1) 状态尺寸
    let stride = MemoryLayout<ProcessBaseline>.stride
    let p95Stride = MemoryLayout<P2Quantile>.stride
    let state24 = stride * 24
    let measured = measurePerProcessBytes()
    let measured24 = Int(measured.perProcess.rounded()) * 24

    // 2) P² p95 精度（2 万拍已知分布，与精确 p95 比较）
    var p2 = P2Quantile()
    var dist: [Double] = []
    dist.reserveCapacity(20_000)
    var rnd = SentinelRand(seed: 2024)
    for i in 0..<20_000 {
        // 偶发重尾：每 50 拍一个尖峰，检验 P² 不被离群值带跑。
        let x = max(0, 5.0 + 1.2 * rnd.gaussian() + (i % 50 == 0 ? 6.0 : 0))
        dist.append(x)
        p2.update(Float(x))
    }
    let sorted = dist.sorted()
    let exactP95 = sorted[Int(Double(sorted.count) * 0.95)]
    let approxP95 = Double(p2.value)
    let p95Error = exactP95 > 0 ? abs(approxP95 - exactP95) / exactP95 : 0

    // 3) EWMA 均值/方差
    var ewma = EwmaStats()
    var rnd2 = SentinelRand(seed: 99)
    var sum = 0.0
    var sumSq = 0.0
    let n = 5000
    for _ in 0..<n {
        let x = 10 + 2 * rnd2.gaussian()
        ewma.update(Float(x))
        sum += x
        sumSq += x * x
    }
    let trueMean = sum / Double(n)
    let trueSd = sqrt(max(0, sumSq / Double(n) - trueMean * trueMean))
    let meanError = abs(Double(ewma.mean) - trueMean) / max(trueMean, 0.001)
    let sdError = trueSd > 0 ? abs(Double(ewma.sigma) - trueSd) / trueSd : 0

    // 4) 学习期静默：239 拍平稳 → 0 告警；学满后用同样的尖峰做正对照。
    let learnSentinel = ProcessSentinel()
    learnSentinel.testOverrides = ProcessSentinel.TestOverrides(active: true, processAlerts: true,
                                                               systemAlerts: false, cadence: 15)
    learnSentinel.publishStatus = false
    learnSentinel.configure(baseConfig)
    var learningAlerts = 0
    for t in 0..<239 {
        let v = 5.0 + 0.8 * sin(Double(t) * 0.7)
        learningAlerts += learnSentinel.ingestPercents(
            [ProcPercentSample(pid: 7, startSec: 1, cpuPercent: v)],
            now: baseDate.addingTimeInterval(Double(t) * 15)).count
    }
    let learningSilent = learningAlerts == 0
    var afterLearningAlerts = 0
    for t in 239..<250 {
        afterLearningAlerts += learnSentinel.ingestPercents(
            [ProcPercentSample(pid: 7, startSec: 1, cpuPercent: 60)],
            now: baseDate.addingTimeInterval(Double(t) * 15)).count
    }
    let learningGateOpens = afterLearningAlerts > 0

    // 5) 冻结：触发阶跃后 5 分钟内，基线均值不被 30% 的异常拽走。
    var freezeBaseline = ProcessBaseline(pid: 9, startSec: 2, lastSeen: 0)
    var fr = SentinelRand(seed: 5)
    for t in 0..<300 {
        let v = Float(max(0, 5 + 1 * fr.gaussian()))
        _ = ProcessSentinel.observe(&freezeBaseline, cpu: v, now: UInt32(t * 15), config: baseConfig)
    }
    let meanBefore = freezeBaseline.ewma
    var stepSeen = false
    for t in 300..<320 {
        let outcome = ProcessSentinel.observe(&freezeBaseline, cpu: 30, now: UInt32(t * 15), config: baseConfig)
        if outcome.step { stepSeen = true }
    }
    let meanDuringFreeze = freezeBaseline.ewma
    let freezeHeld = stepSeen && abs(meanDuringFreeze - meanBefore) < 1.5

    // 6) top-K 滞回：最热进程掉榜后保留 10 分钟，再退场。
    let trackSentinel = ProcessSentinel()
    trackSentinel.testOverrides = ProcessSentinel.TestOverrides(active: true, processAlerts: true,
                                                                systemAlerts: false, cadence: 15)
    trackSentinel.publishStatus = false
    trackSentinel.configure(baseConfig)
    var rows: [ProcPercentSample] = []
    func feedTracking(_ from: Int, _ to: Int, hotUntil: Int) {
        for t in from..<to {
            rows.removeAll(keepingCapacity: true)
            for p in 0..<40 {
                let hot = (p == 0 && t < hotUntil)
                rows.append(ProcPercentSample(pid: Int32(100 + p), startSec: 9,
                                              cpuPercent: hot ? 40 : Double(p % 5)))
            }
            _ = trackSentinel.ingestPercents(rows, now: baseDate.addingTimeInterval(Double(t) * 15))
        }
    }
    feedTracking(0, 150, hotUntil: 150)
    feedTracking(150, 189, hotUntil: 150)   // 掉榜后 39 拍（585s）仍在保留期
    let digestKept = trackSentinel.digest()
    feedTracking(189, 240, hotUntil: 150)   // 超过 10 分钟 → 退场
    let digestExpired = trackSentinel.digest()
    let hysteresisKept = digestKept.tracked >= 25 && digestKept.tracked <= 48
    let hysteresisExpired = digestExpired.tracked == 24

    // pid 复用：同一 pid 换了启动时刻（startSec）→ 基线必须清零重学。
    let reuseSentinel = ProcessSentinel()
    reuseSentinel.testOverrides = ProcessSentinel.TestOverrides(active: true, processAlerts: true,
                                                                systemAlerts: false, cadence: 15)
    reuseSentinel.publishStatus = false
    reuseSentinel.configure(baseConfig)
    for t in 0..<300 {
        _ = reuseSentinel.ingestPercents([ProcPercentSample(pid: 123, startSec: 1000, cpuPercent: 20)],
                                         now: baseDate.addingTimeInterval(Double(t) * 15))
    }
    let beforeReuse = reuseSentinel.digest().maxSamples
    _ = reuseSentinel.ingestPercents([ProcPercentSample(pid: 123, startSec: 2000, cpuPercent: 20)],
                                     now: baseDate.addingTimeInterval(300 * 15))
    let afterReuse = reuseSentinel.digest()
    let pidReuseReset = beforeReuse >= 240 && afterReuse.maxSamples <= 2 && afterReuse.tracked == 1

    // 7) 合成序列回放（固定种子，可复现）
    var stepDetected = 0
    var stepTrials = 0
    var detectLatency: [Int] = []
    var stationaryFP = 0
    var stationaryTicks = 0
    var stepPreFP = 0
    var downFP = 0
    var spikeFP = 0
    var driftFP = 0
    var recall2 = 0
    var trials2 = 0
    var recall4 = 0
    var trials4 = 0

    for seed in 0..<6 {
        let stationary = makeSentinelScenario(kind: .stationary, seed: UInt64(1000 + seed))
        stationaryFP += runSentinelScenario(stationary, config: baseConfig).filter { $0 >= learning }.count
        stationaryTicks += stationary.values.count - learning

        let spike = makeSentinelScenario(kind: .spike, seed: UInt64(2000 + seed))
        spikeFP += runSentinelScenario(spike, config: baseConfig).filter { $0 >= 260 }.count

        let down = makeSentinelScenario(kind: .stepDown, seed: UInt64(3000 + seed), stepSigmas: 3)
        downFP += runSentinelScenario(down, config: baseConfig).filter { $0 >= 260 }.count

        let drift = makeSentinelScenario(kind: .drift, seed: UInt64(4000 + seed))
        driftFP += runSentinelScenario(drift, config: baseConfig).filter { $0 >= 260 }.count
    }

    for trial in 0..<12 {
        let seed = UInt64(5000 + trial)
        let stepTick = 280 + (trial % 5) * 8
        let scenario = makeSentinelScenario(kind: .stepUp, seed: seed, stepTick: stepTick, stepSigmas: 3)
        let alerts = runSentinelScenario(scenario, config: baseConfig)
        stepTrials += 1
        stepPreFP += alerts.filter { $0 < stepTick && $0 >= learning }.count
        if let hit = alerts.first(where: { $0 >= stepTick && $0 <= stepTick + 4 }) {
            stepDetected += 1
            detectLatency.append((hit - stepTick) * 15)
        }
    }
    for trial in 0..<6 {
        let seed = UInt64(6000 + trial)
        let scenario = makeSentinelScenario(kind: .stepUp, seed: seed, stepTick: 300, stepSigmas: 2)
        trials2 += 1
        if runSentinelScenario(scenario, config: baseConfig).contains(where: { $0 >= 300 && $0 <= 304 }) {
            recall2 += 1
        }
    }
    for trial in 0..<6 {
        let seed = UInt64(7000 + trial)
        let scenario = makeSentinelScenario(kind: .stepUp, seed: seed, stepTick: 300, stepSigmas: 4)
        trials4 += 1
        if runSentinelScenario(scenario, config: baseConfig).contains(where: { $0 >= 300 && $0 <= 304 }) {
            recall4 += 1
        }
    }

    let recall = stepTrials > 0 ? Double(stepDetected) / Double(stepTrials) : 0
    let recall2Rate = trials2 > 0 ? Double(recall2) / Double(trials2) : 0
    let recall4Rate = trials4 > 0 ? Double(recall4) / Double(trials4) : 0
    let latencyMedian = detectLatency.isEmpty ? 0 : detectLatency.sorted()[detectLatency.count / 2]

    // 8) 长跑统计：4×5 万拍平稳序列 → 哨兵 vs 静态阈值（同等召回）
    let longTicks = 50_000
    let longRuns = (0..<4).map {
        makeSentinelScenario(kind: .stationary, seed: UInt64(9000 + $0), ticks: longTicks)
    }
    var longSentinelFP = 0
    for run in longRuns {
        longSentinelFP += runSentinelScenario(run, config: baseConfig).filter { $0 >= learning }.count
    }
    let longTicksTotal = 4 * (longTicks - learning)

    var staticSweep: [(k: Double, recall: Double, fp: Int)] = []
    for k in [3.0, 2.5, 2.0, 1.5, 1.0] {
        var hit = 0
        for trial in 0..<12 {
            let seed = UInt64(5000 + trial)
            let stepTick = 280 + (trial % 5) * 8
            let scenario = makeSentinelScenario(kind: .stepUp, seed: seed, stepTick: stepTick, stepSigmas: 3)
            if runStaticScenario(scenario, k: k).contains(where: { $0 >= stepTick && $0 <= stepTick + 4 }) {
                hit += 1
            }
        }
        var fp = 0
        for run in longRuns {
            fp += runStaticScenario(run, k: k).filter { $0 >= learning }.count
        }
        staticSweep.append((k, Double(hit) / 12.0, fp))
    }
    // 同等召回：优先取「召回 ≥ 哨兵召回」里最保守（k 最大）的静态配置；
    // 静态方案若做不到同召回（3σ 阶跃正好压在 μ+3σ 阈值线上），就取它自己的最高召回点来比误报。
    let matched = staticSweep.first { $0.recall >= recall - 1e-9 }
        ?? staticSweep.sorted { a, b in
            a.recall == b.recall ? a.fp < b.fp : a.recall > b.recall
        }.first ?? staticSweep[staticSweep.count - 1]
    let fpRequirementMet = longSentinelFP * 5 <= max(matched.fp, 1)
    let fpRatio = matched.fp > 0 ? Double(longSentinelFP) / Double(matched.fp) : 0
    let sentinelRate = Double(longSentinelFP) / Double(max(1, longTicksTotal))
    let staticRate = Double(matched.fp) / Double(max(1, longTicksTotal))

    // 9) 快照成本 / 方案A 覆盖率与成本 / 关闭开关零采样
    let cost = measureSnapshotCost()
    let planA = measureSweepCost()
    let rotation = simulateRotation(totalPids: 450, trackedCount: 24, batch: 40)
    let boundSteady = ProcessSentinel.discoveryBoundTicks(totalPids: 450, trackedPids: 24,
                                                          batch: 40, coldStart: false)
    let boundCold = ProcessSentinel.discoveryBoundTicks(totalPids: 450, trackedPids: 24,
                                                        batch: 40, coldStart: true)
    let rotationOK = rotation.covered == rotation.untracked
        && rotation.maxGap <= rotation.cycle
        && rotation.cycle == boundSteady
    let sweepCheaper = planA.visited > 0 && planA.visited <= 24 + 40 + 4
        && planA.sweepMs <= max(planA.fullMs, 0.05)
    let off = ProcessSentinel()
    off.testOverrides = ProcessSentinel.TestOverrides(active: false, processAlerts: true,
                                                      systemAlerts: true, cadence: 15)
    off.publishStatus = false
    let beforeOff = off.snapshotCount
    _ = off.poll()
    _ = off.ingestPercents([ProcPercentSample(pid: 1, startSec: 1, cpuPercent: 90)], now: baseDate)
    let disabledNoWork = off.snapshotCount == beforeOff && off.digest().tracked == 0

    expect(stride <= 160, "stride<=160")
    expect(state24 <= 10_240, "state24<=10KB")
    expect(measured.perProcess <= 272, "measuredPerProcess<=272")
    expect(p95Error <= 0.05, "p95Error<=5%")
    expect(meanError <= 0.05, "ewmaMean<=5%")
    expect(sdError <= 0.20, "ewmaSd<=20%")
    expect(learningSilent, "learningSilent")
    expect(learningGateOpens, "learningGateOpens")
    expect(freezeHeld, "freezeHeld")
    expect(hysteresisKept, "hysteresisKept")
    expect(hysteresisExpired, "hysteresisExpired")
    expect(pidReuseReset, "pidReuseReset")
    expect(recall >= 0.9, "recall3sigma>=0.9")
    expect(stationaryFP == 0, "stationaryFP==0")
    expect(stepPreFP == 0, "stepPreFP==0")
    expect(spikeFP == 0, "spikeFP==0")
    expect(downFP == 0, "downFP==0")
    // 慢漂移不是「平稳段」：基线会跟随，只有漂移快到接近阶跃量级时才会报告一次（特性，见报告）。
    expect(driftFP <= 1, "driftFP<=1")
    expect(fpRequirementMet, "fp<=static/5")
    expect(cost.ms <= 5.0, "snapshot<=5ms")
    expect(rotationOK, "rotationCoversAll")
    expect(sweepCheaper, "sweepCheaperThanFull")
    expect(planA.visited <= 68, "sweepVisited<=68")
    expect(disabledNoWork, "disabledNoWork")

    let status = SentinelStatusModel.shared
    emitSelfTestJSON([
        "mode": "sentinel",
        "ok": failures.isEmpty,
        "failures": failures,
        "baselineStride": stride,
        "p95Stride": p95Stride,
        "stateBytesPerProcessMeasured": (measured.perProcess * 10).rounded() / 10,
        "measureInstances": measured.instances,
        "measureProcesses": measured.processes,
        "state24Bytes": state24,
        "state24BytesMeasured": measured24,
        "p95": ["exact": (exactP95 * 1000).rounded() / 1000,
                "estimated": (approxP95 * 1000).rounded() / 1000,
                "error": (p95Error * 10000).rounded() / 10000],
        "ewma": ["meanError": (meanError * 10000).rounded() / 10000,
                 "sdError": (sdError * 10000).rounded() / 10000],
        "learningSilent": learningSilent,
        "learningAlerts": learningAlerts,
        "afterLearningAlerts": afterLearningAlerts,
        "learningGateOpens": learningGateOpens,
        "freezeHeld": freezeHeld,
        "freezeMeanBefore": (Double(meanBefore) * 100).rounded() / 100,
        "freezeMeanDuring": (Double(meanDuringFreeze) * 100).rounded() / 100,
        "hysteresisKept": hysteresisKept,
        "hysteresisTracked": digestKept.tracked,
        "hysteresisExpired": hysteresisExpired,
        "hysteresisTrackedAfter": digestExpired.tracked,
        "pidReuseReset": pidReuseReset,
        "recall": (recall * 1000).rounded() / 1000,
        "recallTrials": stepTrials,
        "recall2sigma": (recall2Rate * 1000).rounded() / 1000,
        "recall4sigma": (recall4Rate * 1000).rounded() / 1000,
        "detectLatencySeconds": latencyMedian,
        "stationaryFP": stationaryFP,
        "stationaryTicks": stationaryTicks,
        "stepPreFP": stepPreFP,
        "spikeFP": spikeFP,
        "downStepFP": downFP,
        "driftFP": driftFP,
        "driftPerTick": 0.004,
        "longRunTicks": longTicksTotal,
        "longRunSentinelFP": longSentinelFP,
        "longRunSentinelRate": (sentinelRate * 1_000_000).rounded() / 1_000_000,
        "staticK": matched.k,
        "staticRecall": (matched.recall * 1000).rounded() / 1000,
        "staticFP": matched.fp,
        "staticRate": (staticRate * 1_000_000).rounded() / 1_000_000,
        "fpRatio": (fpRatio * 1000).rounded() / 1000,
        "fpRequirementMet": fpRequirementMet,
        "staticSweep": staticSweep.map { ["k": $0.k, "recall": ($0.recall * 1000).rounded() / 1000, "fp": $0.fp] },
        "snapshotMs": (cost.ms * 1000).rounded() / 1000,
        "snapshotPids": cost.pids,
        "planA": [
            "sweepMs": (planA.sweepMs * 1000).rounded() / 1000,
            "fullMs": (planA.fullMs * 1000).rounded() / 1000,
            "visitedPerTick": planA.visited,
            "samplesPerTick": planA.samples,
            "livePids": planA.pids,
            "ratio": planA.sweepMs > 0 ? ((planA.fullMs / planA.sweepMs) * 10).rounded() / 10 : 0,
            "cycleTicks": rotation.cycle,
            "covered": rotation.covered,
            "untracked": rotation.untracked,
            "maxGapTicks": rotation.maxGap,
            "discoveryBoundSteadySeconds": Double(boundSteady) * 15.0,
            "discoveryBoundColdSeconds": Double(boundCold) * 15.0,
            "discoveryBatch": 40,
        ],
        "disabledNoWork": disabledNoWork,
        "statusSummary": status.summary,
        "statusDetail": status.detail,
        "sentinelActive": ProcessSentinel().isActive,
        "processAlertsEnabled": ProcessSentinel().processAlertsEnabled,
        "systemAlertsEnabled": ProcessSentinel().systemAlertsEnabled,
        "cadenceSeconds": ProcessSentinel().cadenceSeconds,
    ])
}
