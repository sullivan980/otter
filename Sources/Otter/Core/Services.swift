import Foundation

// MARK: - 清理

struct CleanItem: Identifiable, Hashable {
    let id: String
    let label: String
    let bytes: Int64

    // MARK: C · 证据链（默认值让旧构造点保持可用）
    /// 置信档：高 / 中 / 低（低置信默认不勾选）。
    var confidence: CleanConfidence = .high
    /// 排序安全度（0…1），排序键 = score × bytes。
    var score: Double = CleanConfidence.high.weight
    /// 冷数据字节：Σ bytes·e^(−age/60 天)。
    var coldBytes: Int64 = 0
    /// 距最近一次内容修改的天数（不用 atime）。
    var ageDays: Int = 0
    /// 名称/bundleId 匹配不到任何已装应用（D4 同一套规则）。
    var isOrphan: Bool = false
    /// DiskTrend 显示该目录仍在增长（降一档并标注）。
    var isActive: Bool = false
    /// 一行证据文案（模板渲染，中英双语）。
    var evidence: String = ""
}

struct CleanCategory: Identifiable, Hashable {
    let id: String
    let title: String
    let bytes: Int64
    let items: [CleanItem]
}

struct CleanPlan {
    let categories: [CleanCategory]
    /// 各大类求和（可能因 mole 输出跨分类重复而偏高，仅用于分类展示）。
    var totalBytes: Int64 { categories.reduce(0) { $0 + $1.bytes } }
    /// mole 摘要里的「可释放空间」（与 mole 自己的 Potential space 一致，优先用于对外展示）。
    var potentialBytes: Int64?
    /// mole 摘要里的条目数（可空）。
    var summaryItems: Int?
    let rawText: String

    /// C · 证据链：全部条目（摘要/排序用）。
    var allItems: [CleanItem] { categories.flatMap { $0.items } }
    /// 高/中/低置信的项数与体积（确认弹窗证据摘要用）。
    var evidenceSummary: CleanEvidenceSummary { CleanEvidenceSummary(items: allItems) }
}

struct CleanProgress {
    let phase: String
    let line: String
}

struct CleanResult {
    let success: Bool
    let freedBytes: Int64
    let output: String
    /// 移入系统废纸篓的字节数（清空废纸篓后才真正释放）。
    var trashedBytes: Int64 = 0
}

// MARK: - 卸载

struct AppItem: Identifiable, Hashable {
    let id: String
    let name: String
    let path: String
    let bundleId: String?
}

struct LeftoverItem: Identifiable, Hashable {
    let id: String
    let path: String
    let kind: String     // cache / prefs / data / logs / state
    let bytes: Int64
}

struct UninstallScan {
    let app: AppItem
    let leftovers: [LeftoverItem]
    var totalBytes: Int64 { leftovers.reduce(0) { $0 + $1.bytes } }
}

// MARK: - 服务协议（数据层实现，UI 层消费）

protocol CleanServicing: AnyObject {
    func preview(onLine: @escaping (String) -> Void, completion: @escaping (Result<CleanPlan, Error>) -> Void)
    func run(onProgress: @escaping (CleanProgress) -> Void, completion: @escaping (Result<CleanResult, Error>) -> Void)
    /// 按勾选项执行（key 格式 "分类id|条目id"）；默认实现忽略勾选，跑完整计划。
    func run(selected: Set<String>, onProgress: @escaping (CleanProgress) -> Void, completion: @escaping (Result<CleanResult, Error>) -> Void)
    func cancel()
}

extension CleanServicing {
    func run(selected: Set<String>, onProgress: @escaping (CleanProgress) -> Void, completion: @escaping (Result<CleanResult, Error>) -> Void) {
        run(onProgress: onProgress, completion: completion)
    }
}

protocol UninstallServicing: AnyObject {
    func listApps(completion: @escaping (Result<[AppItem], Error>) -> Void)
    func scan(_ app: AppItem, completion: @escaping (Result<UninstallScan, Error>) -> Void)
    func trash(_ items: [LeftoverItem], completion: @escaping (Result<Int, Error>) -> Void)
    /// 带逐项失败原因的移入废纸篓（≥1 项成功即 success，failures 不再丢弃）。
    func trashDetailed(_ items: [LeftoverItem], completion: @escaping (Result<TrashReport, Error>) -> Void)
}

/// 卸载「移入废纸篓」的结果：成功项数与逐项失败原因（部分失败时仍算完成）。
struct TrashReport {
    var moved: Int
    var failures: [String]
}

extension UninstallServicing {
    /// 默认实现：旧接口拿不到失败原因时退化为「0 失败」，不改变既有行为。
    func trashDetailed(_ items: [LeftoverItem], completion: @escaping (Result<TrashReport, Error>) -> Void) {
        trash(items) { result in
            switch result {
            case .success(let moved): completion(.success(TrashReport(moved: moved, failures: [])))
            case .failure(let error): completion(.failure(error))
            }
        }
    }
}

/// 服务容器：数据层在 bootstrap() 注入真实实现。
final class Services {
    static let shared = Services()
    var clean: CleanServicing?
    var uninstall: UninstallServicing?
    private init() {}
}