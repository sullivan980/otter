import SwiftUI

// MARK: - 空间编年史卡片（P3 UI）
//
// 磁盘分区顶部：30 天用量曲线 + 增长最快 TOP3 目录 + 一句人话结论。
// 只用 DesignSystem 令牌与语义色，深浅色自动适配；双语走 L()。

struct ChronicleCard: View {
    let analysis: DiskTrendAnalysis
    let verifiedAt: Date?
    let indexReady: Bool

    private var timeText: String {
        guard let verifiedAt = verifiedAt else { return "" }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: verifiedAt)
    }

    private var margin: Int {
        guard let low = analysis.daysLow, let high = analysis.daysHigh else { return 0 }
        return max(1, Int(((high - low) / 2).rounded()))
    }

    var body: some View {
        PanelCard(padding: DS.md) {
            VStack(alignment: .leading, spacing: DS.sm) {
                header
                UsageCurveView(points: analysis.curve)
                    .frame(height: 62)
                conclusion
                if !analysis.contributions.isEmpty {
                    Divider().overlay(DS.divider)
                    contributionRows
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: DS.sm) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.accentColor)
            Text(L("空间编年史", "Space Chronicle"))
                .font(.callout.weight(.semibold))
            Text(L("近 30 天", "Last 30 days"))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.sm)
            if analysis.latestPurgeable > 0 {
                Text(L("可清除 \(Fmt.bytes(Double(analysis.latestPurgeable)))",
                       "Purgeable \(Fmt.bytes(Double(analysis.latestPurgeable)))"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .help(L("APFS 可清除空间已计入「可用」，避免把系统回收误判成用户增长。",
                            "APFS purgeable space is included in available capacity so system reclaim is not mistaken for user growth."))
            }
            if indexReady, !timeText.isEmpty {
                Text(L("索引校验于 \(timeText)", "Index verified \(timeText)"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
    }

    @ViewBuilder
    private var conclusion: some View {
        if analysis.stable {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("趋势平稳", "Trend is stable"))
                    .font(.callout.weight(.medium))
                Text(L("近 \(analysis.windowDays) 天可用空间变化在噪声范围内（噪声地板 \(Fmt.bytes(analysis.noiseFloor))/天），不做外推。",
                       "Available space over the last \(analysis.windowDays) days is within the noise floor (\(Fmt.bytes(analysis.noiseFloor))/day); no projection."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if let days = analysis.daysToFull {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("近 \(analysis.windowDays) 天净增 ", "Up "))
                    .font(.callout)
                    + Text("\(Fmt.bytes(analysis.usedGrowthPerDay))" + L("/天", "/day"))
                    .font(.callout.weight(.semibold))
                    + Text(L(" → 约 \(Int(days.rounded()))±\(margin) 天后满", " → full in about \(Int(days.rounded()))±\(margin) days"))
                    .font(.callout.weight(.medium))
                if let top = analysis.contributions.first {
                    Text(L("\(Int((top.share * 100).rounded()))% 来自 \(shortPath(top.path))",
                           "\(Int((top.share * 100).rounded()))% from \(shortPath(top.path))"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Text(L("近 \(analysis.windowDays) 天净增 \(Fmt.bytes(analysis.usedGrowthPerDay))/天，但可用空间不足以拟合剩余天数。",
                   "Up \(Fmt.bytes(analysis.usedGrowthPerDay))/day over \(analysis.windowDays) days, but not enough free space to project."))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var contributionRows: some View {
        HStack(alignment: .top, spacing: DS.lg) {
            ForEach(Array(analysis.contributions.enumerated()), id: \.offset) { index, item in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text("\(index + 1)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.tertiary)
                        Text(shortPath(item.path))
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 2)
                        Text("+" + Fmt.bytes(Double(item.deltaBytes)))
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    ZStack(alignment: .leading) {
                        Capsule().fill(DS.track).frame(height: 3)
                        Capsule()
                            .fill(Color.accentColor.opacity(0.55))
                            .frame(width: max(2, CGFloat(max(0, min(1, item.share))) * 92), height: 3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
    }

    private func shortPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

/// 顶部 30 天用量曲线：折线 + 极淡面积，首尾日期与峰谷值只在图下用小字标注。
struct UsageCurveView: View {
    let points: [DiskTrendCurvePoint]

    var body: some View {
        GeometryReader { geo in
            let used = points.map { Double($0.usedBytes) }
            let minimum = used.min() ?? 0
            let maximum = used.max() ?? 1
            let span = max(1, maximum - minimum)
            let width = max(1, geo.size.width)
            let height = max(1, geo.size.height)
            ZStack(alignment: .topLeading) {
                // 两条参考线（不是重网格，只是给出量级感）。
                Path { p in
                    for fraction in [0.25, 0.75] {
                        let y = height * fraction
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addLine(to: CGPoint(x: width, y: y))
                    }
                }
                .stroke(DS.divider.opacity(0.55), lineWidth: DS.hairline)

                if points.count >= 2 {
                    let first = points[0].date.timeIntervalSince1970
                    let last = points[points.count - 1].date.timeIntervalSince1970
                    let timeSpan = max(1, last - first)
                    let coords: [CGPoint] = points.map { point in
                        let x = (point.date.timeIntervalSince1970 - first) / timeSpan * width
                        let normalized = (Double(point.usedBytes) - minimum) / span
                        let y = height - CGFloat(normalized) * (height - 8) - 4
                        return CGPoint(x: x, y: y)
                    }
                    Path { p in
                        p.move(to: CGPoint(x: coords[0].x, y: height))
                        for point in coords { p.addLine(to: point) }
                        p.addLine(to: CGPoint(x: coords[coords.count - 1].x, y: height))
                        p.closeSubpath()
                    }
                    .fill(
                        LinearGradient(colors: [Color.accentColor.opacity(0.18), Color.accentColor.opacity(0.01)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                    Path { p in
                        p.move(to: coords[0])
                        for point in coords.dropFirst() { p.addLine(to: point) }
                    }
                    .stroke(Color.accentColor.opacity(0.85), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    if let last = coords.last {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 5, height: 5)
                            .position(x: last.x, y: last.y)
                    }
                } else {
                    Text(L("正在积累曲线…", "Building the curve…"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

/// 空态：还没攒够两天快照。
struct ChronicleEmptyCard: View {
    let snapshotCount: Int

    var body: some View {
        PanelCard(padding: DS.md) {
            HStack(spacing: DS.md) {
                ZStack {
                    Circle().fill(DS.fill).frame(width: 36, height: 36)
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("空间编年史", "Space Chronicle"))
                        .font(.callout.weight(.semibold))
                    Text(snapshotCount == 0
                         ? L("正在积累时间线，明天见。", "Building your timeline — see you tomorrow.")
                         : L("今天已记录，明天起给出趋势。", "Today is recorded — trends start tomorrow."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if snapshotCount > 0 {
                        Text(L("已记录 \(snapshotCount) 天，至少 2 天后才能画曲线。",
                               "\(snapshotCount) day(s) recorded; at least 2 days are needed for a curve."))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text(L("每天记录一次可用空间与占用增长；数据只在本机，不上传。",
                               "One local snapshot per day; nothing leaves this Mac."))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }
}