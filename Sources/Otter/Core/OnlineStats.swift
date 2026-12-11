import Foundation

// MARK: - 在线统计零件（P2 海獭哨兵 / P5 自适应采样共用）
//
// 设计约束（来自任务）：只允许 O(1) 在线统计，**不保存原始时序**；每进程状态 ~120B。
// 因此这里全部是固定大小的值类型：不分配堆内存、不 append 数组、单次更新 O(1)。
// 自测（OTTER_SELFTEST=sentinel）会用 MemoryLayout 实测每个结构的 stride。

/// EWMA 均值 / 方差。
///
/// 更新式：
/// - `μ ← μ + α(x − μ)`
/// - `σ² ← (1 − α)(σ² + α(x − μ)²)`（用更新前的 μ 求残差）
///
/// 默认 α = 2/61 是任务给定的「≈5 分钟视界」：时间常数 = 1/α ≈ 30 拍，
/// 15s 拍下约 7.5 分钟、5s 拍下约 2.5 分钟、30s 拍下约 15 分钟。
/// 视界随节拍变化是 EWMA 的固有性质，报告里已写明实际值。
struct EwmaStats {
    var alpha: Float = 2.0 / 61.0
    private(set) var mean: Float = 0
    private(set) var variance: Float = 0
    private(set) var count: UInt32 = 0

    init(alpha: Float = 2.0 / 61.0) {
        self.alpha = alpha
    }

    /// σ̂（无偏修正不必要：这是噪声尺度估计，不是假设检验）。
    var sigma: Float { variance > 0 ? sqrtf(variance) : 0 }

    mutating func update(_ x: Float) {
        if count == 0 {
            mean = x
            variance = 0
            count = 1
            return
        }
        let diff = x - mean
        mean += alpha * diff
        let next = (1 - alpha) * (variance + alpha * diff * diff)
        variance = next.isFinite && next > 0 ? next : 0
        if count < UInt32.max { count += 1 }
    }

    mutating func reset() {
        mean = 0
        variance = 0
        count = 0
    }

    /// 从持久字段恢复（哨兵把均值/方差存在每进程 120B 状态里，更新时临时借道本结构）。
    mutating func restore(mean: Float, variance: Float, count: UInt32) {
        self.mean = mean
        self.variance = variance
        self.count = count
    }
}

/// 5 个 marker 的定长元组访问器。
///
/// 用元组而不是 `[Float]` 的原因：数组是堆分配的（每进程一份 5 元素数组 = 一次 malloc + 头部开销），
/// 元组是内联存储，正好 5×4 = 20B；`switch` 会被编译器内联成常数偏移，没有额外成本。
@inline(__always)
private func f5get(_ t: (Float, Float, Float, Float, Float), _ i: Int) -> Float {
    switch i {
    case 0: return t.0
    case 1: return t.1
    case 2: return t.2
    case 3: return t.3
    default: return t.4
    }
}

@inline(__always)
private func f5set(_ t: inout (Float, Float, Float, Float, Float), _ i: Int, _ v: Float) {
    switch i {
    case 0: t.0 = v
    case 1: t.1 = v
    case 2: t.2 = v
    case 3: t.3 = v
    default: t.4 = v
    }
}

@inline(__always)
private func u5get(_ t: (UInt32, UInt32, UInt32, UInt32, UInt32), _ i: Int) -> UInt32 {
    switch i {
    case 0: return t.0
    case 1: return t.1
    case 2: return t.2
    case 3: return t.3
    default: return t.4
    }
}

@inline(__always)
private func u5set(_ t: inout (UInt32, UInt32, UInt32, UInt32, UInt32), _ i: Int, _ v: UInt32) {
    switch i {
    case 0: t.0 = v
    case 1: t.1 = v
    case 2: t.2 = v
    case 3: t.3 = v
    default: t.4 = v
    }
}

/// P²（Jain & Chlamtac 1985）在线分位数估计器，固定 5 个 marker、单次更新 O(1)。
///
/// 只用 p95（哨兵告警口径），所以 p 是编译期常量，不占存储：
/// - `q[5]`  marker 的分位数值（Float ×5 = 20B）
/// - `np[5]` marker 的期望位置（20B）
/// - `dn[5]` 每次样本后期望位置的增量（20B）
/// - `n[5]`  marker 的实际位置（UInt32 ×5 = 20B）
/// - `count` 累计样本数（4B）
/// 合计 84B，与任务给的「5 marker ≈80B」一致。
struct P2Quantile {
    static let p: Float = 0.95

    var q: (Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0)
    var np: (Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0)
    var dn: (Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0)
    var n: (UInt32, UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
    private(set) var count: UInt32 = 0

    init() {}

    /// 当前 p95 估计 = 中间那个 marker（5 个 marker 分别盯 0 / p/2 / p / (1+p)/2 / 1 分位）。
    /// 样本不足 5 个时退化为已有样本的最大值（哨兵此阶段本就静默）。
    var value: Float {
        if count >= 5 { return f5get(q, 2) }
        if count == 0 { return 0 }
        var m: Float = 0
        for i in 0..<Int(count) { m = max(m, f5get(q, i)) }
        return m
    }

    mutating func reset() {
        q = (0, 0, 0, 0, 0)
        np = (0, 0, 0, 0, 0)
        dn = (0, 0, 0, 0, 0)
        n = (0, 0, 0, 0, 0)
        count = 0
    }

    /// 单拍更新（P² 原意：marker 位置只增不减地逼近期望位置，值用三点抛物线插值）。
    ///
    /// 位置口径：`n_i` = 「≤ q_i 的样本数」，所以落在 x 上方的 marker（下标 > k）位置 +1；
    /// 首尾 marker 就是样本的最小/最大值。期望位置 `np_i` 每拍按 `dn_i` 前进，
    /// 偏差超过 1 个位置时把 marker 挪一格，值在三个相邻 marker 上做抛物线插值（不会越界）。
    mutating func update(_ x: Float) {
        if count < 5 {
            // 前 5 个样本直接攒在 q 里（未排序），攒满后一次排序并初始化 marker。
            f5set(&q, Int(count), x)
            count += 1
            if count == 5 { initialize() }
            return
        }
        count = count == UInt32.max ? count : count + 1

        // 1) 极值 + 落点格（k = x 所在区间的下界下标）。
        var k = 3
        if x < f5get(q, 0) {
            f5set(&q, 0, x)
            k = 0
        } else if x < f5get(q, 1) {
            k = 0
        } else if x < f5get(q, 2) {
            k = 1
        } else if x < f5get(q, 3) {
            k = 2
        } else if x < f5get(q, 4) {
            k = 3
        } else {
            f5set(&q, 4, x)
            k = 3
        }

        // 2) x 上方的 marker 位置 +1（最大 marker 每拍都 +1，最小 marker 恒为 1）。
        for j in (k + 1)..<5 { u5set(&n, j, u5get(n, j) + 1) }

        // 3) 期望位置前进；偏差超过 1 时挪一格并插值。
        for j in 0..<5 { f5set(&np, j, f5get(np, j) + f5get(dn, j)) }
        for j in 1..<4 {
            let d = f5get(np, j) - Float(u5get(n, j))
            let up = d >= 1 && u5get(n, j + 1) - u5get(n, j) > 1
            let down = d <= -1 && intDiff(u5get(n, j - 1), u5get(n, j)) < -1
            guard up || down else { continue }
            let sign: Float = up ? 1 : -1
            let nCur = Float(u5get(n, j))
            let nPrev = Float(u5get(n, j - 1))
            let nNext = Float(u5get(n, j + 1))
            let qCur = f5get(q, j)
            let qPrev = f5get(q, j - 1)
            let qNext = f5get(q, j + 1)
            var qNew = qCur
            if nNext > nCur && nCur > nPrev {
                // 三点抛物线（拉格朗日）：过 (nPrev,qPrev)、(nCur,qCur)、(nNext,qNext)，取 x = nCur ± 1。
                let xp = nCur + sign
                let t1 = qPrev * (xp - nCur) * (xp - nNext) / ((nPrev - nCur) * (nPrev - nNext))
                let t2 = qCur * (xp - nPrev) * (xp - nNext) / ((nCur - nPrev) * (nCur - nNext))
                let t3 = qNext * (xp - nPrev) * (xp - nCur) / ((nNext - nPrev) * (nNext - nCur))
                qNew = t1 + t2 + t3
            }
            if !qNew.isFinite || qNew <= qPrev || qNew >= qNext {
                // 抛物线越界时退化成一格线性插值（仍保证落在两个邻居之间）。
                if sign > 0, nNext > nCur {
                    qNew = qCur + (qNext - qCur) / (nNext - nCur)
                } else if sign < 0, nCur > nPrev {
                    qNew = qCur - (qCur - qPrev) / (nCur - nPrev)
                } else {
                    qNew = qCur
                }
            }
            qNew = min(max(qNew, qPrev), qNext)
            f5set(&q, j, qNew)
            u5set(&n, j, up ? u5get(n, j) + 1 : u5get(n, j) - 1)
        }
    }

    @inline(__always)
    private func intDiff(_ a: UInt32, _ b: UInt32) -> Int {
        Int(a) - Int(b)
    }

    /// 攒满 5 个样本：排序后按 Jain & Chlamtac 的初始位置/增量建 marker。
    private mutating func initialize() {
        var values = [Float](repeating: 0, count: 5)
        for i in 0..<5 { values[i] = f5get(q, i) }
        values.sort()
        for i in 0..<5 {
            f5set(&q, i, values[i])
            u5set(&n, i, UInt32(i + 1))
        }
        let p = Self.p
        f5set(&np, 0, 1)
        f5set(&np, 1, 1 + 2 * p)
        f5set(&np, 2, 1 + 4 * p)
        f5set(&np, 3, 3 + 2 * p)
        f5set(&np, 4, 5)
        f5set(&dn, 0, 0)
        f5set(&dn, 1, p / 2)
        f5set(&dn, 2, p)
        f5set(&dn, 3, (1 + p) / 2)
        f5set(&dn, 4, 1)
    }
}

/// 双侧 CUSUM 变点检测（标准化残差口径）。
///
/// - `k`：松弛量（σ 倍数），默认 0.5 — 小于 0.5σ/拍的慢漂移不会积累；
/// - `h`：判决门限（σ 倍数），默认 5 — 累计偏差超过 5σ 判为阶跃。
/// 触发后两侧归零（一次阶跃只报一次，基线由调用方冻结）。
struct CusumDetector {
    var k: Float = 0.5
    var h: Float = 5
    /// 单拍残差封顶（0 = 不封顶）。封顶后单拍离群值最多贡献 `zCap − k`，
    /// 凑不满 h 就不会被一个尖峰误判成阶跃；这是「宁少报不错报」的结构性保证。
    var zCap: Float = 0
    private(set) var up: Float = 0
    private(set) var down: Float = 0

    mutating func update(value: Float, mean: Float, sigma: Float) -> Int8 {
        let s = max(sigma, 1e-3)
        var z = (value - mean) / s
        if zCap > 0 { z = min(z, zCap) }
        up = max(0, up + z - k)
        down = max(0, down - z - k)
        if up > h {
            up = 0
            down = 0
            return 1
        }
        if down > h {
            up = 0
            down = 0
            return -1
        }
        return 0
    }

    var isElevated: Bool { up > 0 || down > 0 }

    mutating func reset() {
        up = 0
        down = 0
    }
}

/// 单指标新颖度（P5 自适应采样的输入）。
///
/// `novelty = EWMA|x − μ|`（任务原文口径），单位与指标本身一致；
/// 采样调度器同时需要 σ̂ 才能把「多少算变化」变成无量纲判断（目标 n* = 3σ̂）。
struct MetricNovelty {
    private var stats = EwmaStats()
    private(set) var novelty: Float = 0
    private(set) var mean: Float = 0
    private(set) var sigma: Float = 0
    private(set) var count: UInt32 = 0

    mutating func observe(_ x: Float) -> Float {
        let preMean = stats.mean
        stats.update(x)
        mean = stats.mean
        sigma = stats.sigma
        count = stats.count
        if count <= 1 {
            novelty = 0
        } else {
            let dev = abs(x - preMean)
            novelty = novelty <= 0 ? dev : novelty + (2.0 / 61.0) * (dev - novelty)
        }
        return novelty
    }

    mutating func reset() {
        stats.reset()
        novelty = 0
        mean = 0
        sigma = 0
        count = 0
    }
}
