import Foundation
import Darwin

// MARK: - 进程快照 / 差分 / 名称缓存 / TOP 排序（P2 哨兵与 P5 采样共用）

/// 一次 libproc 快照里的单个进程。
///
/// `cpuNs` 是**累计** CPU 时间（user+system，纳秒），差分由调用方做：
/// 这样同一次快照可以同时服务 HUD 的 1s 差分和哨兵的 15s/30s 差分，不会因为窗口长度不同而口径打架。
struct ProcSample {
    var pid: Int32
    /// 进程启动时刻（秒，来自 `ri_proc_start_abstime`）。与 pid 一起构成身份，防 pid 复用。
    var startSec: UInt32
    var cpuNs: UInt64
    var memBytes: UInt64
}

/// mach 绝对时间 → 纳秒（Apple Silicon 上 timebase 不是 1:1）。
enum MachTime {
    private static let base: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        if mach_timebase_info(&info) == KERN_SUCCESS, info.numer > 0, info.denom > 0 {
            return (UInt64(info.numer), UInt64(info.denom))
        }
        return (1, 1)
    }()

    static func nanos(_ units: UInt64) -> UInt64 {
        let (numer, denom) = base
        if numer == denom { return units }
        let (product, overflow) = units.multipliedReportingOverflow(by: numer)
        if overflow { return (units / denom) * numer }
        return product / denom
    }
}

/// 一轮「跟踪 + 轮转发现」快照（方案A：24 个跟踪进程每拍全采 + 每拍 40 个轮转名额）。
///
/// 为什么不全量扫：全量 400 pid 的 rusage 在负载机上要 ~10ms（空载 0.44ms），
/// 4 拍/分钟 ≈ 0.065pp CPU——超了哨兵的 CPU 预算。方案A 把 syscall 压到 ~4–6×。
/// 发现延迟上限由 `ProcessSentinel.discoveryBoundTicks` 给出并在自测里验证覆盖率。
struct ProcessSweep {
    /// 本拍真正 rusage 到的进程（跟踪集合 + 轮转切片）。
    var samples: [ProcSample]
    /// 当前全部存活 pid（升序），游标就是它的下标。
    var allPids: [Int32]
    /// 跟踪集合里还活着的进程数。
    var trackedLive: Int
    /// 本拍轮转扫到的非跟踪进程数。
    var rotated: Int
    /// 本拍尝试过 rusage 的 pid 数（含读不到权限的），即 syscall 成本口径。
    var visited: Int
    /// 下一拍的轮转起点。
    var nextCursor: Int
    /// 本拍轮转是否跨越了 pid 列表末尾。
    var cursorWrapped: Bool
}

/// libproc 快照：`proc_listallpids` + `proc_pid_rusage(RUSAGE_INFO_V2)`。
///
/// 两种口径：
/// - `snapshot()`：全量（HUD 可见态与自测基准用，进程数 ~400 时 ~0.44ms 空载 / ~10ms 负载）；
/// - `sweep(tracked:rotationLimit:cursor:)`：方案A 的「跟踪全采 + 轮转发现」，哨兵隐藏态用它。
enum ProcessProbe {
    /// 异常环境下的 pid 数上限保护。
    static let maxPIDCount = 8192

    /// 全量快照（HUD 可见态与自测基准）。
    static func snapshot() -> [ProcSample] {
        let pids = livePids()
        guard !pids.isEmpty else { return [] }
        var rows: [ProcSample] = []
        rows.reserveCapacity(pids.count)
        for pid in pids {
            if let sample = rusageSample(pid) { rows.append(sample) }
        }
        return rows
    }

    /// 方案A：跟踪集合每拍全采 + 其余进程按 `rotationLimit` 轮转采样（游标跨拍保留）。
    ///
    /// 轮转策略：存活 pid 升序排好后，从上一拍的游标继续向后扫，跳过跟踪集合，
    /// 取满 `rotationLimit` 个就停，游标停在「下一个未访问的 pid」。
    /// 这样 `ceil(非跟踪 pid 数 / rotationLimit)` 拍就走完一整圈——这就是新进程的发现延迟上限。
    static func sweep(tracked: Set<Int32>, rotationLimit: Int, cursor: Int) -> ProcessSweep {
        let pids = livePids()
        guard !pids.isEmpty else {
            return ProcessSweep(samples: [], allPids: [], trackedLive: 0, rotated: 0,
                                visited: 0, nextCursor: 0, cursorWrapped: false)
        }
        let limit = min(max(rotationLimit, 0), pids.count)
        var samples: [ProcSample] = []
        samples.reserveCapacity(min(pids.count, tracked.count + limit))
        var visited = 0

        // 1) 跟踪集合：每拍全采（只采还活着的；pid 复用由 startSec 在调用方识别）。
        var trackedLive = 0
        for pid in pids where tracked.contains(pid) {
            trackedLive += 1
            visited += 1
            if let sample = rusageSample(pid) { samples.append(sample) }
        }

        // 2) 轮转发现：纯函数选出本拍切片（便于自测验证覆盖率），再逐个 rusage。
        let slice = rotationSlice(pids: pids, tracked: tracked, limit: limit, cursor: cursor)
        for pid in slice.pids {
            visited += 1
            if let sample = rusageSample(pid) { samples.append(sample) }
        }

        return ProcessSweep(samples: samples, allPids: pids, trackedLive: trackedLive,
                            rotated: slice.pids.count, visited: visited, nextCursor: slice.next,
                            cursorWrapped: slice.wrapped)
    }

    /// 轮转切片（纯函数）：从 `cursor` 往后扫，跳过跟踪集合，取满 `limit` 个非跟踪 pid。
    ///
    /// 返回的 `next` 就是下一拍的游标；`pids` 必须升序，游标才稳定。
    /// 自测用它验证「每个非跟踪进程在一个周期内恰好被访问一次」。
    static func rotationSlice(pids: [Int32], tracked: Set<Int32>, limit: Int,
                              cursor: Int) -> (pids: [Int32], next: Int, wrapped: Bool) {
        guard !pids.isEmpty, limit > 0 else { return ([], 0, false) }
        var index = ((cursor % pids.count) + pids.count) % pids.count
        var picked: [Int32] = []
        picked.reserveCapacity(min(limit, pids.count))
        var scanned = 0
        var wrapped = false
        while picked.count < limit && scanned < pids.count {
            let pid = pids[index]
            scanned += 1
            index += 1
            if index >= pids.count {
                index = 0
                wrapped = true
            }
            if tracked.contains(pid) { continue }
            picked.append(pid)
        }
        return (picked, index, wrapped)
    }

    /// 存活 pid 列表（升序；游标稳定性依赖排序）。
    static func livePids() -> [Int32] {
        let rawCount = proc_listallpids(nil, 0)
        guard rawCount > 0 else { return [] }
        let capacity = min(Int(rawCount) + 64, maxPIDCount)
        var pids = [pid_t](repeating: 0, count: capacity)
        let n = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.stride))
        guard n > 0 else { return [] }
        var result: [Int32] = []
        result.reserveCapacity(Int(n))
        for i in 0..<Int(n) where pids[i] > 0 { result.append(pids[i]) }
        result.sort()
        return result
    }

    /// 单进程 rusage（读不到权限就返回 nil，调用方跳过，绝不伪造 0）。
    static func rusageSample(_ pid: Int32) -> ProcSample? {
        var usage = rusage_info_v2()
        let kr = withUnsafeMutablePointer(to: &usage) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { infoPtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V2, infoPtr)
            }
        }
        guard kr == 0 else { return nil }
        return ProcSample(pid: pid,
                          startSec: UInt32(truncatingIfNeeded: MachTime.nanos(usage.ri_proc_start_abstime) / 1_000_000_000),
                          cpuNs: MachTime.nanos(usage.ri_user_time + usage.ri_system_time),
                          memBytes: usage.ri_phys_footprint)
    }
}

/// 进程 CPU 差分表（固定 16B/项，按 pid 排序的连续数组，不用字典）。
///
/// 用数组而不是 `[Int32: UInt64]`：字典每项要 ~32B 桶开销，这里 16B/项；
/// 空闲机 ~450 pid ≈ 7KB，是哨兵唯一的「非基线」常驻结构（报告里有实测/算式）。
final class ProcDeltaTable {
    private struct Row {
        var pid: Int32
        var startSec: UInt32
        var cpuNs: UInt64
    }

    private var rows: [Row] = []
    private(set) var lastWall: Double = 0
    /// 上一轮差分实际跨过的墙钟秒数（TOP 排序的 EWMA 也要按这个窗口折算）。
    private(set) var lastElapsed: Double = 0
    /// 上一轮是否建立了差分基线（首轮没有，调用方应退化为按内存排序）。
    private(set) var hasBaseline = false

    var rowCount: Int { rows.count }
    /// 该结构自己的字节数（16B/行 + 数组容量余量由调用方按 capacity 计）。
    var bytes: Int { rows.capacity * MemoryLayout<Row>.stride }

    /// 返回本拍各 pid 的瞬时 CPU%（单核归一，多线程可 >100）。首轮返回空字典。
    func update(_ snapshot: [ProcSample], wall: Double) -> [Int32: Double] {
        var result: [Int32: Double] = [:]
        let elapsed = lastWall > 0 && wall > lastWall ? wall - lastWall : 0
        lastElapsed = elapsed
        if elapsed > 0 && !rows.isEmpty {
            result.reserveCapacity(rows.count)
            for sample in snapshot {
                guard let old = lookup(sample.pid, startSec: sample.startSec) else { continue }
                guard sample.cpuNs >= old else { continue }  // 计数器回绕/进程重启：丢弃本拍
                result[sample.pid] = Double(sample.cpuNs - old) / (elapsed * 1_000_000_000.0) * 100
            }
            hasBaseline = true
        }

        var next: [Row] = []
        next.reserveCapacity(max(snapshot.count, rows.capacity))
        for sample in snapshot {
            next.append(Row(pid: sample.pid, startSec: sample.startSec, cpuNs: sample.cpuNs))
        }
        next.sort { $0.pid < $1.pid }
        rows = next
        lastWall = wall
        return result
    }

    private func lookup(_ pid: Int32, startSec: UInt32) -> UInt64? {
        var lo = 0
        var hi = rows.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let row = rows[mid]
            if row.pid == pid {
                // pid 复用：启动时刻不一致就当作没有基线。
                return row.startSec == startSec ? row.cpuNs : nil
            }
            if row.pid < pid { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }

    /// 部分更新的结果。
    struct RetainedDelta {
        /// 有差分基线的瞬时 CPU%（真实窗口平均）。
        var instant: [Int32: Double]
        /// 第一次见面的 pid：只有「一生平均 CPU」这个粗略信号，**只用于发现排名**，
        /// 绝不喂基线统计（真实窗口要等它下一圈回来）。
        var approximated: [Int32: Double]
    }

    /// 部分更新（方案A 轮转发现用）：只刷新本次快照里的行，**其余行保留**。
    ///
    /// 轮转下同一 pid 隔几拍才回来一次，如果像全量那样整表替换，
    /// 下一轮它就没有差分基线、永远不会被发现。
    func updateRetaining(_ snapshot: [ProcSample], wall: Double, livePids: Set<Int32>) -> RetainedDelta {
        let elapsed = lastWall > 0 && wall > lastWall ? wall - lastWall : 0
        lastElapsed = elapsed
        var result: [Int32: Double] = [:]
        var approximated: [Int32: Double] = [:]
        if elapsed > 0 {
            result.reserveCapacity(snapshot.count)
            for sample in snapshot {
                guard let old = lookup(sample.pid, startSec: sample.startSec) else {
                    // 第一次见面：用「一生平均」做发现信号（老进程≈0，刚起来的怪兽≈真实值）。
                    // 注意 startSec 是「开机以来秒数」（mach_absolute），不是 epoch，
                    // 所以这里必须用 systemUptime 相减（用墙钟会把 age 算成几十年）。
                    let age = ProcessInfo.processInfo.systemUptime - Double(sample.startSec)
                    if age > 1, sample.cpuNs > 0 {
                        approximated[sample.pid] = min(100, Double(sample.cpuNs) / (age * 1_000_000_000.0) * 100)
                    }
                    continue
                }
                guard sample.cpuNs >= old else { continue }
                result[sample.pid] = Double(sample.cpuNs - old) / (elapsed * 1_000_000_000.0) * 100
            }
            if !result.isEmpty { hasBaseline = true }
        }

        // 有序归并：旧行 ∪ 新行（同 pid 用新值；startSec 变化视为新进程，覆盖）。
        var fresh = snapshot.map { Row(pid: $0.pid, startSec: $0.startSec, cpuNs: $0.cpuNs) }
        fresh.sort { $0.pid < $1.pid }
        var merged: [Row] = []
        merged.reserveCapacity(rows.count + fresh.count)
        var i = 0
        var j = 0
        while i < rows.count || j < fresh.count {
            if j >= fresh.count { merged.append(rows[i]); i += 1; continue }
            if i >= rows.count { merged.append(fresh[j]); j += 1; continue }
            let old = rows[i]
            let new = fresh[j]
            if old.pid < new.pid { merged.append(old); i += 1 }
            else if old.pid > new.pid { merged.append(new); j += 1 }
            else { merged.append(new); i += 1; j += 1 }
        }
        // 已经退出的 pid 释放差分行，避免表随进程生灭无限增长。
        if !livePids.isEmpty {
            merged = merged.filter { livePids.contains($0.pid) }
        }
        rows = merged
        lastWall = wall
        return RetainedDelta(instant: result, approximated: approximated)
    }

    func reset() {
        rows.removeAll(keepingCapacity: false)
        lastWall = 0
        lastElapsed = 0
        hasBaseline = false
    }
}

/// 进程名缓存：key = pid + starttime（防 pid 复用），TTL 60s。
///
/// 名称解析（`proc_name` → `proc_pidpath` basename）是整个进程采样里最贵的部分之一，
/// HUD 可见态每秒采样一次、进程数几百个；缓存后同一进程 60s 内只解析一次。
final class ProcNameCache {
    static let shared = ProcNameCache()

    private struct Entry {
        var name: String
        var startSec: UInt32
        var expires: Double
    }

    private let lock = NSLock()
    private var entries: [Int32: Entry] = [:]
    private(set) var hits = 0
    private(set) var misses = 0
    /// 自测可注入；生产固定 60s。
    var ttl: Double = 60

    func name(pid: Int32, startSec: UInt32, now: Double = Date().timeIntervalSince1970) -> String {
        lock.lock()
        if let entry = entries[pid], entry.startSec == startSec, now < entry.expires {
            hits += 1
            lock.unlock()
            return entry.name
        }
        lock.unlock()

        let resolved = Self.resolveName(pid: pid)
        lock.lock()
        misses += 1
        entries[pid] = Entry(name: resolved, startSec: startSec, expires: now + ttl)
        // 进程数上限保护：缓存不是长期账本，超过 4096 项清一次过期项。
        if entries.count > 4096 {
            let cutoff = now
            entries = entries.filter { $0.value.expires > cutoff }
        }
        lock.unlock()
        return resolved
    }

    /// 命中率统计（自测/报告用）：return (hits, misses)。
    func stats() -> (hits: Int, misses: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (hits, misses)
    }

    func resetStats() {
        lock.lock()
        hits = 0
        misses = 0
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    /// 真正的名称解析（不走缓存）：自测用它度量「缓存前」的成本。
    static func resolveName(pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        let ok = buffer.withUnsafeMutableBufferPointer { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            return proc_name(pid, base, UInt32(ptr.count)) > 0
        }
        if ok {
            let name = String(cString: buffer)
            if !name.isEmpty { return name }
        }
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        let pathOK = pathBuffer.withUnsafeMutableBufferPointer { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            return proc_pidpath(pid, base, UInt32(ptr.count)) > 0
        }
        if pathOK {
            let base = (String(cString: pathBuffer) as NSString).lastPathComponent
            if !base.isEmpty { return base }
        }
        return "pid \(pid)"
    }
}

/// TOP 进程抗抖排序：排序键 = 0.5×瞬时 + 0.5×EWMA(τ≈10s)。
///
/// 动机：只按瞬时 CPU 排序时，两个进程的曲线在 1s 采样下高频交叉，
/// 列表每秒洗牌，用户看不清。混合键保留「谁在领跑」的惯性，阶跃仍会在
/// 1–2 个采样周期内反映出来（30s 窗内 EWMA 权重已过半）。
final class TopProcessRanker {
    var tau: Double = 10
    /// 抗抖迟滞：与上一轮顺序相比，只有挑战者的混合分「明显更高」才允许换位。
    /// 门限 = max(1.0pp, 15%×在位者分数)：低负载进程差 1pp 才换，重负载进程按比例放宽。
    /// 单靠 0.5/0.5 混合键只能把翻转减半（50% 瞬时权重决定了对称抖动仍会换位），
    /// 加这层迟滞后列表才是真的「不再每秒洗牌」；真实阶跃（几十 pp）远大于门限，不会被藏住。
    var stabilityMargin: Double = 1.0
    var stabilityRatio: Double = 0.15
    private var ewma: [Int32: Double] = [:]
    private var previousTop: [Int32] = []

    /// 返回按混合键降序排好的前 `limit` 行；瞬时值原样保留（显示口径不变）。
    func rank(_ rows: [ProcSample], instant: [Int32: Double], elapsed: Double, limit: Int) -> [TopProcess] {
        let alpha: Double
        if elapsed <= 0 {
            alpha = 1
        } else {
            alpha = 1 - exp(-elapsed / max(tau, 0.1))
        }
        var scored: [(score: Double, row: TopProcess)] = []
        scored.reserveCapacity(rows.count)
        for row in rows {
            let cpu = instant[row.pid] ?? 0
            let previous = ewma[row.pid]
            let smoothed = previous.map { $0 + alpha * (cpu - $0) } ?? cpu
            ewma[row.pid] = smoothed
            let score = 0.5 * cpu + 0.5 * smoothed
            scored.append((score, TopProcess(id: row.pid, name: "", cpuPercent: cpu, memBytes: row.memBytes)))
        }
        // 清掉本轮没出现的 pid，避免字典在进程生灭后无限增长。
        if ewma.count > rows.count {
            var kept: [Int32: Double] = [:]
            kept.reserveCapacity(rows.count)
            for row in rows { if let v = ewma[row.pid] { kept[row.pid] = v } }
            ewma = kept
        }
        scored.sort { lhs, rhs in
            if lhs.score == rhs.score { return lhs.row.memBytes > rhs.row.memBytes }
            return lhs.score > rhs.score
        }
        // 迟滞：相邻两名若与上一轮顺序相反、且分差没超过门限，就保持上一轮的相对顺序。
        if !previousTop.isEmpty {
            var rankOf: [Int32: Int] = [:]
            for (index, pid) in previousTop.enumerated() { rankOf[pid] = index }
            for _ in 0..<3 {
                var swapped = false
                for i in 0..<max(0, scored.count - 1) {
                    let a = scored[i]
                    let b = scored[i + 1]
                    guard let ra = rankOf[a.row.id], let rb = rankOf[b.row.id], rb < ra else { continue }
                    let margin = max(stabilityMargin, stabilityRatio * abs(a.score))
                    if a.score - b.score < margin {
                        scored.swapAt(i, i + 1)
                        swapped = true
                    }
                }
                if !swapped { break }
            }
        }
        let result = Array(scored.prefix(limit).map(\.row))
        previousTop = result.map(\.id)
        return result
    }

    func reset() {
        ewma.removeAll()
        previousTop.removeAll()
    }
}