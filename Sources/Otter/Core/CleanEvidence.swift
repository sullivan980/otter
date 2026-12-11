import Foundation

// MARK: - C · 清理证据链（规则 + 文案模板）
//
// 目标：清理预览从「列表 + 大小」升级为「每项给证据、按安全度排序」，
// 把「删不删」从赌博变成看证据签字。全部是确定性规则 + 文案模板，没有 ML、也不联网。
//
// 判定口径（与产品约定一致）：
//   · 规则先验：废纸篓 1.0 / 用户缓存 0.9 / DerivedData·模拟器·npm·gradle 0.85 / 日志 0.8；
//   · 孤儿：目录/文件名匹配不到 /Applications 与 ~/Applications 的任何已装应用
//     （复用 D4 的 ResidueMatching），置信 0.95，证据写明「所属应用 X 已被卸载」；
//   · 活跃度：DiskTrend 显示该目录仍在单调增长 → 降一档，并标「活跃使用中」；
//   · 冷数据：coldBytes = bytes · e^(−age/τ)，τ = 60 天；age 只取 contentModificationDate
//     （回退 creationDate），**不用 atime**（APFS 上不可靠）。
// 红线：这里只产出「证据 + 建议排序」，不产生任何删除行为。

/// 清理建议的置信档。
enum CleanConfidence: String, Hashable, CaseIterable {
    case high
    case medium
    case low

    /// 排序权重（「安全度 × 可回收字节」里的安全度）。
    var weight: Double {
        switch self {
        case .high: return 1.0
        case .medium: return 0.7
        case .low: return 0.35
        }
    }

    var title: String {
        switch self {
        case .high: return L("高置信", "High")
        case .medium: return L("中置信", "Medium")
        case .low: return L("低置信", "Low")
        }
    }

    /// 活跃使用中：降一档（high → medium，medium → low，low 保持）。
    func downgraded() -> CleanConfidence {
        switch self {
        case .high: return .medium
        case .medium: return .low
        case .low: return .low
        }
    }

    static func from(prior: Double) -> CleanConfidence {
        if prior >= 0.9 { return .high }
        if prior >= 0.8 { return .medium }
        return .low
    }
}

/// 一条清理项的证据（只读、可比较）。
struct CleanEvidence: Hashable {
    var confidence: CleanConfidence
    /// 排序安全度（= confidence.weight；刻意不掺入体积，排序键由调用方乘 bytes）。
    var score: Double
    /// 冷数据字节：Σ bytes·e^(−age/τ)。
    var coldBytes: Int64
    var ageDays: Int
    var isOrphan: Bool
    var isActive: Bool
    var isSystemish: Bool
    /// 用户可读的一行证据。
    var text: String
}

// MARK: - 文案模板引擎（中英双语，占位符替换，非 ML）

struct EvidenceTemplate {
    let zh: String
    let en: String

    func render(_ tokens: [String: String]) -> String {
        var out = L(zh, en)
        for (key, value) in tokens {
            out = out.replacingOccurrences(of: "{\(key)}", with: value)
        }
        return out
    }
}

enum EvidenceTemplates {
    static let orphan = EvidenceTemplate(
        zh: "所属应用「{owner}」已被卸载",
        en: "Owner app “{owner}” is no longer installed")
    static let installed = EvidenceTemplate(
        zh: "对应当前已安装应用",
        en: "Matches an installed app")
    static let systemish = EvidenceTemplate(
        zh: "疑似系统组件（系统前缀），不建议清理",
        en: "Looks like a system component (system prefix); not recommended")
    static let trash = EvidenceTemplate(
        zh: "已在废纸篓，可安全清空",
        en: "Already in Trash; safe to empty")
    static let regenerable = EvidenceTemplate(
        zh: "可再生：{kind} 可重建",
        en: "Regenerable: {kind} can be rebuilt")
    static let log = EvidenceTemplate(
        zh: "历史日志，长期保留价值低",
        en: "Historical logs; little long-term value")
    static let cache = EvidenceTemplate(
        zh: "缓存文件，可按需重建",
        en: "Cache files; rebuilt on demand")
    static let age = EvidenceTemplate(
        zh: "{days} 天未修改（冷数据 {cold} / {bytes}）",
        en: "Not modified for {days} days (cold {cold} / {bytes})")
    static let fresh = EvidenceTemplate(
        zh: "最近 {days} 天内修改过",
        en: "Modified within the last {days} days")
    static let unknownAge = EvidenceTemplate(
        zh: "修改时间不可读",
        en: "Modification time unavailable")
    static let active = EvidenceTemplate(
        zh: "活跃使用中（该目录仍在增长）",
        en: "Actively used (this folder is still growing)")
}

// MARK: - 规则引擎

enum CleanEvidenceEngine {
    /// 冷数据衰减常数：60 天。
    static let tauDays: Double = 60.0
    /// 孤儿置信度。
    static let orphanPrior: Double = 0.95

    /// 分类先验（可再生类整体不低于 0.8）。
    static func prior(categoryID: String) -> Double {
        switch categoryID {
        case "trash": return 1.0
        case "user_caches": return 0.9
        case "xcode", "dev_caches", "system_caches": return 0.85
        case "user_logs": return 0.8
        default: return 0.8
        }
    }

    /// 冷数据字节：bytes · e^(−age/τ)。
    static func coldBytes(bytes: Int64, ageDays: Double) -> Int64 {
        guard bytes > 0 else { return 0 }
        let age = max(0, ageDays)
        return Int64((Double(bytes) * exp(-age / tauDays)).rounded())
    }

    struct Input {
        var categoryID: String
        var name: String
        var path: String
        var bytes: Int64
        var contentModified: Date?
        var created: Date?
        var now: Date = Date()
        /// nil 表示拿不到已装应用清单（此时不判定孤儿，避免误伤）。
        var installed: AppIdentities?
        /// DiskTrend：该目录是否仍在单调增长。
        var isActive: Bool = false
    }

    static func evaluate(_ input: Input) -> CleanEvidence {
        let keys = ResidueMatching.candidateKeys(input.name)
        let kind = input.categoryID == "user_logs" ? "logs" : "cache"
        let systemish = ResidueMatching.isSystemish(name: input.name, keys: keys, kind: kind)
        let owner = ResidueMatching.inferredOwnerName(from: keys)
        let ownerGone: Bool? = input.installed.map { identities in
            !isInstalledOwner(keys: keys, identities: identities)
        }
        let orphan = (ownerGone == true) && !systemish

        // 年龄：只信 contentModificationDate，回退 creationDate；不用 atime。
        let stamp = input.contentModified ?? input.created
        let ageDays: Double = stamp.map { max(0, input.now.timeIntervalSince($0) / 86_400) } ?? 0
        let cold = coldBytes(bytes: input.bytes, ageDays: ageDays)

        var tier: CleanConfidence
        if systemish {
            tier = .low
        } else if orphan {
            tier = .high
        } else {
            tier = .from(prior: prior(categoryID: input.categoryID))
        }
        if input.isActive { tier = tier.downgraded() }
        let score: Double = tier.weight

        var clauses: [String] = []
        if systemish {
            clauses.append(EvidenceTemplates.systemish.render([:]))
        } else if orphan {
            clauses.append(EvidenceTemplates.orphan.render(["owner": owner]))
        } else if ownerGone == false {
            clauses.append(EvidenceTemplates.installed.render([:]))
        }
        if let kindClause = primaryClause(categoryID: input.categoryID, owner: owner) {
            clauses.append(kindClause)
        }
        if input.isActive {
            clauses.append(EvidenceTemplates.active.render([:]))
        }
        if stamp == nil {
            clauses.append(EvidenceTemplates.unknownAge.render([:]))
        } else if ageDays >= 30 {
            clauses.append(EvidenceTemplates.age.render([
                "days": "\(Int(ageDays.rounded()))",
                "cold": Fmt.bytes(Double(cold)),
                "bytes": Fmt.bytes(Double(input.bytes)),
            ]))
        } else if ageDays >= 1 {
            // 未满 30 天也给出修改时间线索（不占用「陈旧」措辞）。
            clauses.append(L("\(Int(ageDays.rounded())) 天前修改过",
                             "Modified \(Int(ageDays.rounded())) days ago"))
        } else {
            clauses.append(EvidenceTemplates.fresh.render(["days": "1"]))
        }

        return CleanEvidence(confidence: tier,
                             score: score,
                             coldBytes: cold,
                             ageDays: Int(ageDays.rounded()),
                             isOrphan: orphan,
                             isActive: input.isActive,
                             isSystemish: systemish,
                             text: clauses.joined(separator: " · "))
    }

    /// 分类专属的「为什么可以清」子句；孤儿/系统判定优先，避免一句话自相矛盾。
    private static func primaryClause(categoryID: String, owner: String) -> String? {
        switch categoryID {
        case "trash":
            return EvidenceTemplates.trash.render([:])
        case "user_logs":
            return EvidenceTemplates.log.render([:])
        case "xcode":
            return EvidenceTemplates.regenerable.render([
                "kind": L("Xcode 构建产物", "Xcode build output"),
            ])
        case "dev_caches":
            return EvidenceTemplates.regenerable.render([
                "kind": L("包管理器缓存", "package manager cache"),
            ])
        case "system_caches":
            return EvidenceTemplates.cache.render([:])
        default:
            return EvidenceTemplates.cache.render([:])
        }
    }

    /// 孤儿判定 = D4 匹配不到 + 反向名称也不包含（保守方向）。
    ///
    /// 为什么加反向包含：`~/Library/Caches/Google` 属于已装的 Google Chrome，
    /// `~/Library/Caches/JetBrains` 属于 JetBrains Toolbox。D4 的正向匹配只看
    /// 「条目名是否包含应用名」，这两个名字是应用名的**子串**，会被误判成孤儿。
    /// 证据链里「已被卸载」是强断言，宁可不报，也不能给用户看错的证据。
    static func isInstalledOwner(keys: [String], identities: AppIdentities) -> Bool {
        if keys.contains(where: { identities.matches($0) }) { return true }
        let normalizedKeys = keys.map { ResidueMatching.normalize($0) }.filter { $0.count >= 3 }
        guard !normalizedKeys.isEmpty else { return false }
        for key in normalizedKeys {
            for app in identities.names where app.count >= 4 {
                if app.contains(key) || key.contains(app) { return true }
            }
        }
        return false
    }

    /// 排序：安全度 × 可回收字节（默认），并列时体积大者优先。
    static func sortedBySafety(_ items: [CleanItem]) -> [CleanItem] {
        items.sorted { lhs, rhs in
            let l = lhs.score * Double(max(0, lhs.bytes))
            let r = rhs.score * Double(max(0, rhs.bytes))
            if abs(l - r) > 0.5 { return l > r }
            if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }
    }

    /// 纯体积排序（保留给习惯按大小看的用户）。
    static func sortedBySize(_ items: [CleanItem]) -> [CleanItem] {
        items.sorted { lhs, rhs in
            if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }
    }
}

// MARK: - 活跃度（只读复用 DiskTrend 快照）

/// 把 DiskTrend 的 90 天快照压成「仍在单调增长的目录」集合。
/// 只读磁盘趋势文件，不写、不改 DiskTrend 内部。
struct CleanActivityIndex {
    private(set) var growing: [(path: String, delta: Int64)] = []
    /// 最近一条快照的日期（趋势太旧就不算「活跃」）。
    private(set) var latestSnapshot: Date?

    static let maxSnapshotAge: TimeInterval = 7 * 86_400

    init(snapshots: [DiskTrendSnapshot], now: Date = Date()) {
        let sorted = snapshots.sorted { $0.date < $1.date }
        latestSnapshot = sorted.last?.date
        guard let latest = sorted.last,
              now.timeIntervalSince(latest.date) <= Self.maxSnapshotAge else { return }
        var series: [String: [Int64]] = [:]
        for snap in sorted.suffix(30) {
            for dir in snap.dirs {
                series[dir.path, default: []].append(dir.bytes)
            }
        }
        var result: [(path: String, delta: Int64)] = []
        for (path, values) in series {
            guard values.count >= 2, let first = values.first, let last = values.last else { continue }
            var monotonic = true
            var previous = values[0]
            for value in values.dropFirst() {
                if value < previous { monotonic = false; break }
                previous = value
            }
            if monotonic && last > first {
                result.append((path, last - first))
            }
        }
        result.sort { $0.delta > $1.delta }
        growing = result
    }

    func isGrowing(_ path: String) -> Bool {
        growing.contains { item in
            path == item.path || path.hasPrefix(item.path.hasSuffix("/") ? item.path : item.path + "/")
        }
    }

    /// 生产路径：显式传趋势文件；没有文件时返回空索引（证据链照常工作，只是没有活跃度）。
    static func load(fileURL: URL?, now: Date = Date()) -> CleanActivityIndex {
        guard let fileURL = fileURL else { return CleanActivityIndex(snapshots: [], now: now) }
        let snapshots = DiskTrendStore(fileURL: fileURL).load()
        return CleanActivityIndex(snapshots: snapshots, now: now)
    }
}

// MARK: - 对话摘要（确认弹窗用）

struct CleanEvidenceSummary {
    var highCount: Int = 0
    var highBytes: Int64 = 0
    var mediumCount: Int = 0
    var mediumBytes: Int64 = 0
    var lowCount: Int = 0
    var lowBytes: Int64 = 0

    init(items: [CleanItem]) {
        for item in items {
            switch item.confidence {
            case .high:
                highCount += 1
                highBytes += item.bytes
            case .medium:
                mediumCount += 1
                mediumBytes += item.bytes
            case .low:
                lowCount += 1
                lowBytes += item.bytes
            }
        }
    }

    var text: String {
        L("高置信 \(highCount) 项 \(Fmt.bytes(Double(highBytes))) / 中置信 \(mediumCount) 项 \(Fmt.bytes(Double(mediumBytes)))，低置信 \(lowCount) 项默认不勾选",
          "High \(highCount) items \(Fmt.bytes(Double(highBytes))) / medium \(mediumCount) items \(Fmt.bytes(Double(mediumBytes))); \(lowCount) low-confidence items are unchecked by default")
    }
}