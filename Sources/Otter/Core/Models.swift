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

protocol MetricsSampling: AnyObject {
    func sample(includeProcesses: Bool, includeNetwork: Bool) -> SystemMetrics
}

extension MetricsSampling {
    func sample() -> SystemMetrics {
        sample(includeProcesses: true, includeNetwork: true)
    }
}
