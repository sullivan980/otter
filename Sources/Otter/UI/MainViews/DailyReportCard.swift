import Combine
import SwiftUI

// MARK: - 海獭日报卡片（磁盘分区 · 空间编年史下方）
//
// 今日三行常驻卡片；「最近 7 天」用 popover 展开，避免把磁盘分区
// 的非滚动主内容撑出窗口（展开列表自己带 ScrollView）。
// 数据来自本地 DailyReportStore；生成由 DailyReportService 在首次采样时完成。

struct DailyReportCard: View {
    @State private var records: [DailyReportRecord] = []
    @State private var showHistory = false

    init() {
        // 同步装载，避免首帧空卡片在 onAppear 后突然变高。
        _records = State(initialValue: DailyReportStore.shared.recent(limit: DailyReportStore.displayCount))
    }

    private var english: Bool { L10n.isEnglish }

    private var todayRecord: DailyReportRecord? {
        records.first { Calendar.current.isDateInToday($0.createdAt) }
    }

    var body: some View {
        PanelCard(padding: DS.md) {
            VStack(alignment: .leading, spacing: DS.sm) {
                header
                if let record = todayRecord {
                    ForEach(Array(record.lines(for: english).enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .top, spacing: 6) {
                            Circle()
                                .fill(Color.accentColor.opacity(0.55))
                                .frame(width: 3, height: 3)
                                .padding(.top, 6)
                            Text(line)
                                .font(.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    Text(L("今天的日报还在路上。第一次采样后，我会把昨天的事写在这里。",
                           "Today's report is on its way. After the first sample, yesterday's story lands here."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear {
            reload()
            // 截图/验收钩子：直接打开历史 popover。
            if ProcessInfo.processInfo.environment["OTTER_DAILY_HISTORY"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showHistory = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .otterDailyReportChanged)) { _ in
            reload()
        }
    }

    private var header: some View {
        HStack(spacing: DS.sm) {
            Image(systemName: "pawprint.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text(L("海獭日报", "Otter Daily"))
                .font(.callout.weight(.semibold))
            Text(L("模板生成 · 不联网", "Templates · offline"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer(minLength: DS.sm)
            Button {
                showHistory.toggle()
            } label: {
                HStack(spacing: 3) {
                    Text(L("最近 7 天", "Last 7 days"))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .popover(isPresented: $showHistory, arrowEdge: .bottom) {
                historyPopover
            }
        }
    }

    private var historyPopover: some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            HStack(spacing: DS.sm) {
                Image(systemName: "book.closed")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(L("最近 7 条日报", "Last 7 daily reports"))
                    .font(.callout.weight(.semibold))
                Spacer(minLength: 0)
                Text(L("只在本机", "Local only"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Divider().overlay(DS.divider)
            if records.isEmpty {
                Text(L("还没有历史日报；明天起会慢慢攒起来。",
                       "No report history yet; it will build up from tomorrow."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: DS.sm) {
                        ForEach(records.prefix(DailyReportStore.displayCount)) { record in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(dateText(record.createdAt))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                    if Calendar.current.isDateInToday(record.createdAt) {
                                        Text(L("今天", "Today"))
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                                    }
                                    Spacer(minLength: 0)
                                }
                                Text(record.body(for: english))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if record.id != records.prefix(DailyReportStore.displayCount).last?.id {
                                Divider().overlay(DS.divider.opacity(0.6))
                            }
                        }
                    }
                    .padding(.trailing, 2)
                }
            }
        }
        .padding(DS.lg)
        .frame(width: 440, height: 380)
    }

    private func reload() {
        records = DailyReportStore.shared.recent(limit: DailyReportStore.displayCount)
    }

    private func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: english ? "en_US_POSIX" : "zh_CN")
        formatter.dateFormat = english ? "MMM d HH:mm" : "M月d日 HH:mm"
        return formatter.string(from: date)
    }
}
