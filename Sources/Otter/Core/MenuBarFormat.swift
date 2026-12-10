import Foundation

/// 菜单栏标题格式化（纯函数，供 UI 与验收自测共用）。
/// 规范：百分比不补零；速率带单位；模块间单空格；顺序按用户设置。
enum MenuBarFormat {
    /// 菜单栏专用：速率去掉 /s，并按固定 4 字符宽度补空格，避免数值变化时菜单栏左右抖动。
    static func menuBarValue(_ kind: MetricKind, _ m: SystemMetrics) -> String {
        guard m.isReady else { return "  --" }
        if kind.isRate {
            let arrow = (kind == .up) ? "↑" : "↓"
            let compact = Fmt.rate(kind.numericValue(m)).replacingOccurrences(of: "/s", with: "")
            return arrow + padLeft(compact, 4)
        }
        return padLeft(Fmt.percent(kind.numericValue(m)), 4)
    }

    static func padLeft(_ s: String, _ width: Int) -> String {
        let n = max(0, width - s.count)
        return String(repeating: " ", count: n) + s
    }

    // MARK: - 紧凑合并样式（D17 Combined）
    //
    // 多指标合并进单个状态项：「C 42% M 61% D 18%」。
    // 只用单字母/箭头前缀 + 不补零数值，宽度预算与降级链仍走 StatusBarController。

    /// 紧凑前缀：百分比指标用 C/M/D；速率指标的值本身已带 ↑↓，不再加前缀。
    static func compactLabel(_ kind: MetricKind) -> String {
        switch kind {
        case .cpu: return "C"
        case .mem: return "M"
        case .disk: return "D"
        case .up, .down: return ""
        }
    }

    /// 紧凑数值：百分比不补零；速率沿用紧凑单位（已含箭头）。
    static func compactValue(_ kind: MetricKind, _ m: SystemMetrics) -> String {
        guard m.isReady else { return "--" }
        if kind.isRate {
            let arrow = (kind == .up) ? "↑" : "↓"
            return arrow + Fmt.rate(kind.numericValue(m)).replacingOccurrences(of: "/s", with: "")
        }
        return Fmt.percent(kind.numericValue(m))
    }

    /// 紧凑合并标题（纯函数，供菜单栏渲染与自测共用）。
    static func compactTitle(ids: [String], metrics m: SystemMetrics, order: [String],
                             separator: String = " ") -> String {
        let sequence = order.filter { ids.contains($0) } + ids.filter { !order.contains($0) }
        var parts: [String] = []
        for id in sequence {
            guard let kind = MetricKind.parse(id) else { continue }
            let label = compactLabel(kind)
            let value = compactValue(kind, m)
            parts.append(label.isEmpty ? value : label + " " + value)
        }
        return parts.isEmpty ? "Otter" : parts.joined(separator: separator)
    }
    static func plainTitle(ids: [String], metrics m: SystemMetrics, order: [String]) -> String {
        let sequence = order.filter { ids.contains($0) } + ids.filter { !order.contains($0) }
        var parts: [String] = []
        for id in sequence {
            switch id {
            case "cpu": parts.append(Fmt.percent(m.cpuPercent))
            case "mem": parts.append(Fmt.percent(m.memUsedPercent))
            case "disk": parts.append(Fmt.percent(m.diskUsedPercent))
            case "up": parts.append("↑" + Fmt.rate(m.upBytesPerSec))
            case "down": parts.append("↓" + Fmt.rate(m.downBytesPerSec))
            default: break
            }
        }
        return parts.isEmpty ? "Otter" : parts.joined(separator: " ")
    }

    /// 验收自测：边界值与格式断言用的样例。
    static func selfTestJSON() -> String {
        var normal = SystemMetrics.zero
        normal.isReady = true
        normal.cpuPercent = 42.4; normal.memUsedPercent = 61.2
        normal.diskUsedPercent = 17.8
        normal.upBytesPerSec = 1.5 * 1024 * 1024 * 1024
        normal.downBytesPerSec = 820 * 1024

        let zero = SystemMetrics.zero
        var full = SystemMetrics.zero
        full.cpuPercent = 100; full.memUsedPercent = 100; full.diskUsedPercent = 100

        let dual = plainTitle(ids: ["cpu", "mem"], metrics: normal, order: ["cpu", "mem", "disk", "up", "down"])
        let zeroTitle = plainTitle(ids: ["cpu", "mem"], metrics: zero, order: ["cpu", "mem", "disk", "up", "down"])
        let fullTitle = plainTitle(ids: ["cpu", "mem"], metrics: full, order: ["cpu", "mem", "disk", "up", "down"])
        let net = plainTitle(ids: ["up", "down"], metrics: normal, order: ["cpu", "mem", "disk", "up", "down"])
        let reordered = plainTitle(ids: ["cpu", "mem"], metrics: normal, order: ["mem", "cpu", "disk", "up", "down"])
        let empty = plainTitle(ids: [], metrics: normal, order: [])
        // D17 紧凑合并：C 42% M 61%（速率用 ↑↓ 前缀）
        let combined = compactTitle(ids: ["cpu", "mem"], metrics: normal,
                                    order: ["cpu", "mem", "disk", "up", "down"])
        let combinedFull = compactTitle(ids: ["cpu", "mem", "disk"], metrics: normal,
                                        order: ["cpu", "mem", "disk", "up", "down"])
        let combinedNet = compactTitle(ids: ["up", "down"], metrics: normal,
                                       order: ["cpu", "mem", "disk", "up", "down"])

        return String(
            format: "{\"mode\":\"menubar\",\"dual\":\"%@\",\"zero\":\"%@\",\"full\":\"%@\",\"net\":\"%@\",\"reordered\":\"%@\",\"empty\":\"%@\",\"combined\":\"%@\",\"combinedFull\":\"%@\",\"combinedNet\":\"%@\"}",
            dual, zeroTitle, fullTitle, net, reordered, empty, combined, combinedFull, combinedNet)
    }
}