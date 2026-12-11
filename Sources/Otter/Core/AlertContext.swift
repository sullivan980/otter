import Foundation

// MARK: - D · 告警上下文（发现 → 处置的「依据」）
//
// 告警不再只报一个数字，而是随通知带一份结构化上下文：
//   · 磁盘类：DiskTrend 的剩余天数 + TOP3 增长目录（per-dir delta 归因）；
//   · CPU 类：ProcessSentinel 的「平常 p95 vs 当前 + 持续时长 + pid」；
//   · 内存类：当前快照（占用率 / 已用 / 总量 / TOP 进程）。
// 上下文只读已有数据源，不新增常驻 timer、不额外轮询；
// 通知动作永远只打开应用内页面，破坏性操作留在二次确认弹窗后面。

struct AlertGrowth: Equatable {
    var path: String
    var deltaBytes: Int64
    var share: Double
}

struct AlertContext: Equatable {
    enum Kind: String {
        case disk
        case cpu
        case memory
        case generic
    }

    struct DiskInfo: Equatable {
        var daysLeft: Double?
        var daysLow: Double?
        var daysHigh: Double?
        var windowDays: Int
        var latestFree: Int64
        var topGrowth: [AlertGrowth]
    }

    struct CPUInfo: Equatable {
        var currentPercent: Double
        var usualP95: Double
        var sustainedSeconds: Double
        var pid: Int32?
        var processName: String?
        var ratio: Double

        var ratioText: String {
            if ratio >= 10 { return String(format: "%.0f", ratio) }
            return String(format: "%.1f", ratio)
        }
    }

    struct MemoryInfo: Equatable {
        var usedPercent: Double
        var usedBytes: UInt64
        var totalBytes: UInt64
        var topProcesses: [String]
    }

    var kind: Kind
    var title: String
    var body: String
    /// 点「查看」去的分区（磁盘/内存 → clean，CPU → hud 由动作决定）。
    var section: String
    var disk: DiskInfo?
    var cpu: CPUInfo?
    var memory: MemoryInfo?
    /// 对应哨兵日志记录 id：用户点开/操作通知后可回写 handled（默认 nil）。
    var logEntryID: String? = nil

    /// 通知 category：磁盘类带「安全清理…」，CPU 类带「定位进程」。
    var actionCategory: String {
        switch kind {
        case .disk: return AlertActionPlan.diskCategory
        case .cpu: return AlertActionPlan.cpuCategory
        case .memory, .generic: return AlertActionPlan.cpuCategory
        }
    }

    /// 随通知投递的 userInfo（JSON 字符串，跨进程/通知中心都不丢字段）。
    func userInfo() -> [String: Any] {
        var info: [String: Any] = [
            "section": section,
            "kind": kind.rawValue,
            "title": title,
            "body": body,
            "alert_context": jsonString(),
        ]
        if let pid = cpu?.pid, pid > 0 { info["focus_pid"] = Int(pid) }
        if let logEntryID = logEntryID { info["log_entry_id"] = logEntryID }
        return info
    }

    func dictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "kind": kind.rawValue,
            "title": title,
            "body": body,
            "section": section,
        ]
        if let disk = disk {
            dict["disk"] = [
                "daysLeft": disk.daysLeft ?? -1,
                "daysLow": disk.daysLow ?? -1,
                "daysHigh": disk.daysHigh ?? -1,
                "windowDays": disk.windowDays,
                "latestFree": disk.latestFree,
                "topGrowth": disk.topGrowth.map {
                    ["path": $0.path, "deltaBytes": $0.deltaBytes, "share": roundTo($0.share, 3)]
                },
            ]
        }
        if let cpu = cpu {
            var value: [String: Any] = [
                "currentPercent": roundTo(cpu.currentPercent, 1),
                "usualP95": roundTo(cpu.usualP95, 1),
                "sustainedSeconds": cpu.sustainedSeconds.rounded(),
                "ratio": roundTo(cpu.ratio, 1),
            ]
            value["pid"] = Int(cpu.pid ?? 0)
            value["processName"] = cpu.processName ?? ""
            dict["cpu"] = value
        }
        if let memory = memory {
            dict["memory"] = [
                "usedPercent": roundTo(memory.usedPercent, 1),
                "usedBytes": Int64(memory.usedBytes),
                "totalBytes": Int64(memory.totalBytes),
                "topProcesses": memory.topProcesses,
            ]
        }
        if let logEntryID = logEntryID { dict["logEntryID"] = logEntryID }
        return dict
    }

    func jsonString() -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dictionary(), options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// 通知正文附带的「一行归因」：让用户在通知横幅上就能看到为什么。
    func contextualBody() -> String {
        var lines = [body]
        if let disk = disk {
            if let days = disk.daysLeft, days > 0 {
                lines.append(L("按当前趋势约 \(Int(days.rounded())) 天写满；TOP 增长：\(topGrowthText(disk.topGrowth))",
                               "~\(Int(days.rounded())) days left at this rate; top growth: \(topGrowthText(disk.topGrowth))"))
            } else if !disk.topGrowth.isEmpty {
                lines.append(L("TOP 增长：\(topGrowthText(disk.topGrowth))",
                               "Top growth: \(topGrowthText(disk.topGrowth))"))
            }
        }
        if let cpu = cpu {
            var parts: [String] = []
            if cpu.usualP95 > 0 {
                parts.append(L("平常 p95 \(Fmt.percent(cpu.usualP95)) vs 当前 \(Fmt.percent(cpu.currentPercent))",
                               "usual p95 \(Fmt.percent(cpu.usualP95)) vs now \(Fmt.percent(cpu.currentPercent))"))
            } else {
                parts.append(L("当前 \(Fmt.percent(cpu.currentPercent))",
                               "now \(Fmt.percent(cpu.currentPercent))"))
            }
            if let pid = cpu.pid, pid > 0 { parts.append("pid \(pid)") }
            if let name = cpu.processName, !name.isEmpty { parts.append(name) }
            if cpu.sustainedSeconds > 0 {
                parts.append(L("已持续 \(Int(cpu.sustainedSeconds.rounded())) 秒",
                               "sustained \(Int(cpu.sustainedSeconds.rounded()))s"))
            }
            lines.append(parts.joined(separator: " · "))
        }
        if let memory = memory {
            lines.append(L("已用 \(Fmt.bytes(Double(memory.usedBytes))) / \(Fmt.bytes(Double(memory.totalBytes)))",
                           "used \(Fmt.bytes(Double(memory.usedBytes))) / \(Fmt.bytes(Double(memory.totalBytes)))"))
        }
        return lines.joined(separator: "\n")
    }

    private func topGrowthText(_ growth: [AlertGrowth]) -> String {
        growth.prefix(3).map { item in
            "\((item.path as NSString).lastPathComponent) +\(Fmt.bytes(Double(item.deltaBytes)))"
        }.joined(separator: L("、", ", "))
    }
}

// MARK: - 上下文采集（只读复用已有数据源）

enum AlertContextBuilder {
    /// 自测注入：返回固定的 DiskTrend 分析，避免读真实趋势文件。
    static var trendAnalysisOverride: (() -> DiskTrendAnalysis?)?
    private static var cachedAnalysis: DiskTrendAnalysis?
    private static var cachedAt: Date?

    static func currentTrendAnalysis(now: Date = Date()) -> DiskTrendAnalysis? {
        if let override = trendAnalysisOverride { return override() }
        if let cached = cachedAnalysis, let at = cachedAt, now.timeIntervalSince(at) < 300 {
            return cached
        }
        let url = ProcessInfo.processInfo.environment["OTTER_TREND_PATH"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? DiskTrendStore.defaultFileURL()
        let analysis = DiskTrendStore(fileURL: url).analyze(now: now)
        cachedAnalysis = analysis
        cachedAt = now
        return analysis
    }

    static func resetCache() {
        cachedAnalysis = nil
        cachedAt = nil
    }

    static func context(for event: AlertEvent, metrics: SystemMetrics,
                        analysis: DiskTrendAnalysis? = nil, now: Date = Date()) -> AlertContext {
        switch event.kind {
        case "disk":
            return AlertContext(kind: .disk, title: event.title, body: event.body, section: "clean",
                                disk: diskInfo(analysis),
                                cpu: nil, memory: nil)
        case "cpu":
            let sustained = AlertMonitor.shared.sustained(key: "cpu", now: now)
            return AlertContext(kind: .cpu, title: event.title, body: event.body, section: "hud",
                                disk: nil,
                                cpu: AlertContext.CPUInfo(currentPercent: metrics.cpuPercent,
                                             usualP95: Double(ProcessSentinel.shared.systemP95),
                                             sustainedSeconds: sustained,
                                             pid: nil, processName: nil,
                                             ratio: p95Ratio(current: metrics.cpuPercent,
                                                             p95: Double(ProcessSentinel.shared.systemP95))),
                                memory: nil)
        case "mem":
            return AlertContext(kind: .memory, title: event.title, body: event.body, section: "clean",
                                disk: nil, cpu: nil,
                                memory: AlertContext.MemoryInfo(usedPercent: metrics.memUsedPercent,
                                                   usedBytes: metrics.memUsedBytes,
                                                   totalBytes: metrics.memTotalBytes,
                                                   topProcesses: metrics.topProcesses.prefix(3).map { $0.name }))
        default:
            return AlertContext(kind: .generic, title: event.title, body: event.body, section: "clean",
                                disk: nil, cpu: nil, memory: nil)
        }
    }

    /// 哨兵告警（每进程 / 整机基线）：从通知文案里解析「平常 p95 vs 当前」，
    /// 哨兵内部结构一行不改（CPU 降级方案等主人拍板，这里只读它已有的输出）。
    static func context(for alert: SentinelAlert) -> AlertContext {
        let current = percent(in: alert.body, after: "CPU")
        let p95 = percent(in: alert.body, after: "p95")
        let name = processName(in: alert.title)
        let cpu = AlertContext.CPUInfo(currentPercent: current ?? 0,
                          usualP95: p95 ?? 0,
                          sustainedSeconds: alert.sustained,
                          pid: alert.pid > 0 ? alert.pid : nil,
                          processName: name.isEmpty ? nil : name,
                          ratio: alert.ratio)
        return AlertContext(kind: .cpu, title: alert.title, body: alert.body, section: "hud",
                            disk: nil, cpu: cpu, memory: nil)
    }

    private static func diskInfo(_ analysis: DiskTrendAnalysis?) -> AlertContext.DiskInfo? {
        guard let analysis = analysis else { return nil }
        let growth = analysis.contributions.map {
            AlertGrowth(path: $0.path, deltaBytes: $0.deltaBytes, share: $0.share)
        }
        return AlertContext.DiskInfo(daysLeft: analysis.daysToFull,
                        daysLow: analysis.daysLow,
                        daysHigh: analysis.daysHigh,
                        windowDays: analysis.windowDays,
                        latestFree: analysis.latestFree,
                        topGrowth: Array(growth.prefix(3)))
    }

    private static func p95Ratio(current: Double, p95: Double) -> Double {
        let denominator = max(p95, 1.0)
        return current / denominator
    }

    /// 抓出 marker 之后第一个百分数。
    static func percent(in body: String, after marker: String) -> Double? {
        guard let range = body.range(of: marker) else { return nil }
        let tail = body[range.upperBound...]
        var digits = ""
        var seenDigit = false
        for ch in tail {
            if ch.isNumber || ch == "." {
                digits.append(ch)
                seenDigit = true
            } else if seenDigit {
                // 百分号紧跟在数字后（可能隔着空格/全角括号）。
                if ch == "%" || ch == "％" { break }
                if ch == " " || ch == "(" || ch == "（" { continue }
                if ch == ")" || ch == "）" || ch == "," || ch == "，" { break }
                return digits.isEmpty ? nil : Double(digits)
            }
        }
        return digits.isEmpty ? nil : Double(digits)
    }

    private static func processName(in title: String) -> String {
        for marker in [" 的 CPU", " is above", " 的"] {
            if let range = title.range(of: marker) {
                return String(title[title.startIndex..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
    }
}

// MARK: - 通知动作（纯映射，便于自测断言「不会直接删/杀」）

enum AlertActionKind: String, CaseIterable {
    case view
    case safeClean
    case locate

    var identifier: String {
        switch self {
        case .view: return "OTTER_ACTION_VIEW"
        case .safeClean: return "OTTER_ACTION_SAFE_CLEAN"
        case .locate: return "OTTER_ACTION_LOCATE"
        }
    }

    var title: String {
        switch self {
        case .view: return L("查看", "View")
        case .safeClean: return L("安全清理…", "Safe Clean…")
        case .locate: return L("定位进程", "Locate Process")
        }
    }

    /// 破坏性动作永远停在应用内确认弹窗：通知动作只做导航，不做删除/结束进程。
    var isDestructive: Bool { false }
}

enum AlertActionPlan {
    static let diskCategory = "OTTER_CATEGORY_DISK"
    static let cpuCategory = "OTTER_CATEGORY_CPU"

    static func category(for context: AlertContext) -> String {
        context.actionCategory
    }

    /// 动作 → 应用内路由。返回 nil 表示不处理（未知动作 / 缺参数）。
    static func route(actionIdentifier: String, userInfo: [AnyHashable: Any]) -> OtterRoute? {
        switch actionIdentifier {
        case AlertActionKind.view.identifier:
            guard let section = userInfo["section"] as? String,
                  OtterURLRouter.sections.contains(section) || section == "hud" else { return nil }
            if section == "hud" { return OtterRoute(target: .hud) }
            return OtterRoute(target: .section(section))
        case AlertActionKind.safeClean.identifier:
            // 只到预览态并预勾高置信项；不自动执行清理。
            return OtterRoute(target: .section("clean"), preselect: "high")
        case AlertActionKind.locate.identifier:
            let raw = userInfo["focus_pid"]
            let pid: Int32?
            if let value = raw as? Int32 {
                pid = value
            } else if let value = raw as? Int {
                pid = Int32(value)
            } else if let value = raw as? NSNumber {
                pid = value.int32Value
            } else if let value = raw as? String {
                pid = Int32(value)
            } else {
                pid = nil
            }
            guard let focus = pid, focus > 0 else { return nil }
            return OtterRoute(target: .hud, focusPid: focus)
        default:
            return nil
        }
    }
}