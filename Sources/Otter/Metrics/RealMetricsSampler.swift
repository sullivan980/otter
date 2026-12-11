import Foundation
import Darwin

/// 真实系统指标采样器。
///
/// 采样内容：
/// - CPU：`host_processor_info(PROCESSOR_CPU_LOAD_INFO)` 逐核 tick 差分，汇总为用户+系统+nice 占比（0-100，已按全部核心归一）。
/// - 内存：`host_statistics64(HOST_VM_INFO64)` + `hw.memsize`（经 ProcessInfo.physicalMemory），
///   used ≈ App 内存（internal - purgeable）+ wired + compressed，贴近活动监视器口径。
/// - 磁盘：`statfs("/")`。
/// - 网络：`getifaddrs` 读取各网卡 `if_data`（排除 lo0），逐网卡差分后求和，单位 B/s。
/// - TOP3 进程：libproc `proc_listallpids` + `proc_pid_rusage`（`ProcessProbe`），
///   排序键 0.5×瞬时 + 0.5×EWMA(τ≈10s) 抗抖，进程名走 60s 缓存。
/// - 核数 / 开机时长。
///
/// 分层采样（P5）：`sample(scope:)` 允许只刷一部分指标——自适应节拍把贵指标（CPU tick /
/// statfs / getifaddrs）拉长到 30s 时，内存（廉价）仍按 5s 下限刷新；未刷新的指标沿用上次值。
///
/// 线程安全：所有可变差分状态都由同一把锁保护，`sample()` 可被任意队列调用。
/// 采样过程不持有任何长生命周期资源：host_processor_info 的缓冲区用 vm_deallocate 释放，
/// getifaddrs 用 freeifaddrs 释放，进程差分表按轮复用，避免内存增长。
final class RealMetricsSampler: MetricsSampling {

    // MARK: - 差分状态

    private let lock = NSLock()

    /// 上一次各核 tick（每核 [user, system, idle, nice]）。
    private var prevCoreTicks: [[UInt64]]?

    /// 上一次各网卡收发字节数。按网卡名保存，网卡增减/计数重置时不会污染合计。
    private var prevNet: [String: (rx: UInt64, tx: UInt64)] = [:]
    /// 上一次网络采样时间（单调时钟，纳秒）。
    private var prevNetTime: UInt64 = 0

    /// 进程 CPU 时间差分表（固定 16B/行，按 pid 排序的连续数组）。
    private let procDeltas = ProcDeltaTable()
    /// TOP 排序器（瞬时 + EWMA 混合键）。
    private let ranker = TopProcessRanker()

    /// 上一次完整采样的结果：分层采样时未刷新的字段沿用这里的值。
    private var cached = SystemMetrics()
    private var hasCached = false

    // MARK: - 常量

    private let hostPort: mach_port_t
    private let coreCount: Int
    private let memTotal: UInt64
    private let pageSize: UInt64

    /// 单进程名称缓冲不再需要（`ProcNameCache` 自己管）。

    init() {
        hostPort = mach_host_self()
        coreCount = ProcessInfo.processInfo.activeProcessorCount
        memTotal = ProcessInfo.processInfo.physicalMemory
        var size: vm_size_t = 0
        if host_page_size(hostPort, &size) == KERN_SUCCESS, size > 0 {
            pageSize = UInt64(size)
        } else {
            pageSize = 4096
        }
    }

    deinit {
        mach_port_deallocate(mach_task_self_, hostPort)
    }

    // MARK: - MetricsSampling

    func sample(includeProcesses: Bool, includeNetwork: Bool) -> SystemMetrics {
        sample(scope: MetricScope(cpu: true, memory: true, disk: true,
                                  network: includeNetwork, processes: includeProcesses))
    }

    func sample(scope: MetricScope) -> SystemMetrics {
        lock.lock()
        defer { lock.unlock() }

        var m = hasCached ? cached : SystemMetrics()
        m.timestamp = Date()
        m.coreCount = coreCount
        m.uptime = ProcessInfo.processInfo.systemUptime

        if scope.cpu {
            let cpu = sampleCPU()
            m.cpuPercent = cpu.total
            m.cpuCores = cpu.cores
        }

        if scope.memory {
            let mem = sampleMemory()
            m.memUsedBytes = mem.used
            m.memTotalBytes = mem.total
            m.memUsedPercent = mem.total > 0 ? min(100, max(0, Double(mem.used) / Double(mem.total) * 100)) : 0
        }

        if scope.disk {
            let disk = sampleDisk()
            m.diskTotalBytes = disk.total
            m.diskUsedBytes = disk.used
            m.diskUsedPercent = disk.total > 0 ? min(100, max(0, Double(disk.used) / Double(disk.total) * 100)) : 0
        }

        if scope.network {
            let net = sampleNetwork()
            m.downBytesPerSec = net.rxPerSec
            m.upBytesPerSec = net.txPerSec
        } else if !prevNet.isEmpty && !scope.cpu {
            // 只在「明确不关心网络」的轻量拍清空差分基线，避免下次真正采样时算出跨小时平均。
            prevNet.removeAll(keepingCapacity: false)
            prevNetTime = 0
        }

        if scope.processes {
            m.topProcesses = sampleProcesses()
        }

        m.isReady = true
        cached = m
        hasCached = true
        return m
    }

    // MARK: - CPU

    /// 返回总负载与每核负载；首次采样按「开机以来」计算。
    private func sampleCPU() -> (total: Double, cores: [Double]) {
        var cpuInfo: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        var cpuCount: natural_t = 0

        let kr = host_processor_info(hostPort, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &cpuInfo, &infoCount)
        guard kr == KERN_SUCCESS, let info = cpuInfo, cpuCount > 0 else { return (0, []) }

        defer {
            let bytes = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), bytes)
        }

        var perCore: [[UInt64]] = []
        perCore.reserveCapacity(Int(cpuCount))
        info.withMemoryRebound(to: processor_cpu_load_info.self, capacity: Int(cpuCount)) { loads in
            for i in 0..<Int(cpuCount) {
                let ticks = loads[i].cpu_ticks
                perCore.append([UInt64(ticks.0), UInt64(ticks.1), UInt64(ticks.2), UInt64(ticks.3)])
            }
        }

        let prev = prevCoreTicks
        prevCoreTicks = perCore

        var cores: [Double] = []
        var busyAll: UInt64 = 0
        var totalAll: UInt64 = 0
        for i in 0..<perCore.count {
            let now = perCore[i]
            let before: [UInt64] = (prev != nil && prev!.count == perCore.count) ? prev![i] : [0, 0, 0, 0]
            var delta = [UInt64](repeating: 0, count: 4)
            for k in 0..<4 { delta[k] = now[k] >= before[k] ? now[k] - before[k] : 0 }
            let busy = delta[0] + delta[1] + delta[3]
            let total = busy + delta[2]
            cores.append(total > 0 ? min(100, max(0, Double(busy) / Double(total) * 100)) : 0)
            busyAll += busy
            totalAll += total
        }
        let total = totalAll > 0 ? min(100, max(0, Double(busyAll) / Double(totalAll) * 100)) : 0
        return (total, cores)
    }

    // MARK: - 内存

    private func sampleMemory() -> (used: UInt64, total: UInt64) {
        let total = memTotal > 0 ? memTotal : ProcessInfo.processInfo.physicalMemory

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, total) }

        // App 内存 = internal 页 - 可清除页（purgeable）；wired/compressed 单独相加。
        let internalPages = Int64(stats.internal_page_count)
        let purgeablePages = Int64(stats.purgeable_count)
        let appPages = max(0, internalPages - purgeablePages)
        let usedPages = UInt64(appPages) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        var used = usedPages * pageSize
        if used > total { used = total }
        return (used, total)
    }

    // MARK: - 磁盘

    private func sampleDisk() -> (used: Int64, total: Int64) {
        var fs = statfs()
        guard statfs("/", &fs) == 0 else { return (0, 0) }
        let blockSize = Int64(fs.f_bsize)
        let total = Int64(fs.f_blocks) * blockSize
        let free = Int64(fs.f_bfree) * blockSize
        let used = max(0, total - free)
        return (used, total)
    }

    // MARK: - 网络

    private func sampleNetwork() -> (rxPerSec: Double, txPerSec: Double) {
        var current: [String: (rx: UInt64, tx: UInt64)] = [:]

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return (0, 0) }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cursor {
            let ifa = ptr.pointee
            cursor = ifa.ifa_next

            guard let addr = ifa.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_LINK),
                  let dataPtr = ifa.ifa_data else { continue }

            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_LOOPBACK) == 0 else { continue }

            let name = String(cString: ifa.ifa_name)
            // 只统计有真实收发计数的接口。
            let data = dataPtr.assumingMemoryBound(to: if_data.self).pointee
            current[name] = (rx: UInt64(data.ifi_ibytes), tx: UInt64(data.ifi_obytes))
        }

        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = prevNetTime > 0 && now > prevNetTime ? Double(now - prevNetTime) / 1_000_000_000.0 : 0

        var rxDelta: UInt64 = 0
        var txDelta: UInt64 = 0
        if elapsed > 0 {
            for (name, cur) in current {
                guard let old = prevNet[name] else { continue }
                // if_data 的 ifi_ibytes/ifi_obytes 是 32 位计数器：回绕或接口重置时丢弃本轮数据，避免数值爆冲。
                if cur.rx >= old.rx { rxDelta += cur.rx - old.rx }
                if cur.tx >= old.tx { txDelta += cur.tx - old.tx }
            }
        }

        prevNet = current
        prevNetTime = now

        guard elapsed > 0 else { return (0, 0) }
        return (Double(rxDelta) / elapsed, Double(txDelta) / elapsed)
    }

    // MARK: - TOP 进程

    /// 进程快照 → 瞬时 CPU → 混合键排序 → 只给上榜的 3 个解析名字。
    ///
    /// 成本拆分（P5）：快照是唯一不可省的 syscall 部分；名字解析曾经是每拍几百次
    /// `proc_name`，现在只解析上榜的 3 个且 60s 缓存，HUD 可见态进程采样成本预期省 30–50%。
    private func sampleProcesses() -> [TopProcess] {
        let rows = ProcessProbe.snapshot()
        guard !rows.isEmpty else { return [] }
        SamplingCounters.shared.noteProcessScan()

        let wall = Date().timeIntervalSince1970
        var instant = procDeltas.update(rows, wall: wall)
        // 长时间没采样（例如 HUD 关闭一小时后再打开）：不拿「一小时平均值」冒充瞬时值。
        let elapsed = procDeltas.lastElapsed
        if elapsed > 60 { instant = [:] }

        var startById: [Int32: UInt32] = [:]
        startById.reserveCapacity(rows.count)
        for row in rows { startById[row.pid] = row.startSec }

        var tops: [TopProcess]
        if !procDeltas.hasBaseline || instant.isEmpty {
            // 首轮没有 CPU 基线：按内存排序，避免 TOP3 全是 0 造成误解。
            tops = rows.sorted { $0.memBytes > $1.memBytes }.prefix(3).map {
                TopProcess(id: $0.pid, name: "", cpuPercent: 0, memBytes: $0.memBytes)
            }
        } else {
            tops = ranker.rank(rows, instant: instant, elapsed: elapsed, limit: 3)
        }
        tops = tops.map { row in
            let start = startById[row.id] ?? 0
            let name = ProcNameCache.shared.name(pid: row.id, startSec: start, now: wall)
            return TopProcess(id: row.id, name: name, cpuPercent: row.cpuPercent, memBytes: row.memBytes)
        }

        // 哨兵（P2）顺手更新每进程基线：HUD 可见态零额外 syscall（复用这次快照）。
        ProcessSentinel.shared.ingest(rows, now: Date())
        return tops
    }
}