import Foundation

struct TopProcess: Identifiable, Hashable {
    let id: Int32
    let name: String
    var cpuPercent: Double
    var memBytes: UInt64
}

struct SystemMetrics {
    var cpuPercent: Double = 0
    /// 每核负载（0-100，按核顺序）；采样首次可能为空。
    var cpuCores: [Double] = []
    var memUsedPercent: Double = 0
    var memUsedBytes: UInt64 = 0
    var memTotalBytes: UInt64 = 0
    var diskUsedPercent: Double = 0
    var diskUsedBytes: Int64 = 0
    var diskTotalBytes: Int64 = 0
    var upBytesPerSec: Double = 0
    var downBytesPerSec: Double = 0
    var topProcesses: [TopProcess] = []
    var uptime: TimeInterval = 0
    var coreCount: Int = 0
    var timestamp: Date = .distantPast
    var isReady: Bool = false

    static let zero = SystemMetrics()
}

/// 一次采样要刷新哪些指标（P5 分层采样的输入）。
///
/// 分层动机：`host_statistics64`（内存）是廉价指标，`host_processor_info` / `statfs` /
/// `getifaddrs` 是贵指标；自适应节拍只作用在贵指标上，廉价指标走固定 5s 下限。
struct MetricScope {
    var cpu: Bool = true
    var memory: Bool = true
    var disk: Bool = true
    var network: Bool = false
    var processes: Bool = false

    static let all = MetricScope()
    /// 只刷内存（廉价层）。
    static let memoryOnly = MetricScope(cpu: false, memory: true, disk: false)
    /// 贵指标全刷、跳过内存。
    static let heavyOnly = MetricScope(cpu: true, memory: false, disk: true)
}

protocol MetricsSampling: AnyObject {
    func sample(includeProcesses: Bool, includeNetwork: Bool) -> SystemMetrics
    func sample(scope: MetricScope) -> SystemMetrics
}

extension MetricsSampling {
    /// 默认实现：不支持分层的采样器（如 StubSampler）退化为一次性全采。
    func sample(scope: MetricScope) -> SystemMetrics {
        sample(includeProcesses: scope.processes, includeNetwork: scope.network)
    }

    func sample() -> SystemMetrics {
        sample(includeProcesses: true, includeNetwork: true)
    }
}