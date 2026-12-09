import SwiftUI
import AppKit

// MARK: - 主界面通用视觉组件
//
// 全部基于 DesignSystem 的令牌：统一卡片、标题、空态、错误态、日志控制台。
// 颜色只用语义色/材质，深浅色外观自动适配。

/// 分区标题行：大标题 + 说明 + 右侧操作。
struct SectionHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    private let trailing: Trailing

    init(title: String, subtitle: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.md) {
            VStack(alignment: .leading, spacing: DS.xs) {
                Text(title).font(.title.weight(.semibold))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DS.md)
            trailing
        }
        .padding(.horizontal, DS.pageInset)
        .padding(.top, 26)
        .padding(.bottom, DS.lg)
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(title: String, subtitle: String) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

/// 卡片容器（语义色面 + 1px 描边，无重阴影）。
struct PanelCard<Content: View>: View {
    var padding: CGFloat = DS.lg
    private let content: Content

    init(padding: CGFloat = DS.lg, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(padding: padding)
    }
}

/// 小标题（卡片内的分组标题）。
struct SubHeader: View {
    let text: String
    var trailing: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(.callout.weight(.semibold))
            Spacer()
            if let trailing = trailing {
                Text(trailing)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }
}

/// 状态横幅：info / success / warning / error。
enum BannerKind {
    case info, success, warning, error

    var color: Color {
        switch self {
        case .info: return .accentColor
        case .success: return Color(nsColor: .systemGreen)
        case .warning: return Color(nsColor: .systemOrange)
        case .error: return Color(nsColor: .systemRed)
        }
    }

    var icon: String {
        switch self {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }
}

struct StatusBanner: View {
    let kind: BannerKind
    let title: String
    var message: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: DS.md) {
            Image(systemName: kind.icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(kind.color)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                if let message = message, !message.isEmpty {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DS.sm)
            if let actionTitle = actionTitle, let action = action {
                Button(actionTitle, action: action).buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(.horizontal, DS.md)
        .padding(.vertical, 10)
        .background(kind.color.opacity(0.09), in: DS.shape(DS.rowRadius))
        .overlay(DS.shape(DS.rowRadius).strokeBorder(kind.color.opacity(0.22), lineWidth: DS.hairline))
    }
}

/// 空态：图标 + 一句话 + 主操作。
struct EmptyStateView: View {
    let icon: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: DS.md) {
            ZStack {
                Circle().fill(DS.fill).frame(width: 56, height: 56)
                Image(systemName: icon)
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 2)
            Text(title).font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle = actionTitle, let action = action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.top, DS.xs)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(DS.xl)
    }
}

/// 服务未就绪占位（数据层未注入时显示，不崩溃、可重试）。
struct ServiceUnavailableView: View {
    let section: String
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: DS.md) {
            ZStack {
                Circle().fill(DS.fill).frame(width: 56, height: 56)
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 2)
            Text(L("\(section)服务未就绪", "\(section) Service Not Ready")).font(.headline)
            Text(L("服务正在初始化，点「重试」重新连接。指标、菜单栏与 HUD 不受影响。",
                   "The service is still initializing. Press Retry to reconnect. Metrics, the menu bar and the HUD are unaffected."))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Button(L("重试", "Retry"), action: onRetry)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.top, DS.xs)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(DS.xl)
    }
}

/// 流式日志控制台：只保留最后若干行，自动滚到底部。
struct ConsoleView: View {
    let lines: [String]
    var height: CGFloat = 132
    var title: String = L("执行日志", "Log")

    var body: some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            HStack {
                Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Text(LC(lines.count, "行", "line", "lines"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        Color.clear.frame(height: 1).id("console-bottom")
                    }
                    .padding(10)
                }
                .frame(height: height)
                .background(DS.fill, in: DS.shape(DS.rowRadius))
                .overlay(DS.shape(DS.rowRadius).strokeBorder(DS.stroke, lineWidth: DS.hairline))
                .onChange(of: lines.count) { _ in
                    proxy.scrollTo("console-bottom", anchor: .bottom)
                }
            }
        }
    }
}

/// 小型统计指标（标签在上、数值在下）。
struct StatChip: View {
    let title: String
    let value: String
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .monospacedDigit()
                .lineLimit(1)
        }
    }
}

/// 左侧主界面侧栏指标小行。
struct SidebarMetricRow: View {
    let label: String
    let value: String
    let fraction: Double
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: DS.xs) {
            HStack(spacing: DS.sm) {
                Text(label).font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text(value)
                    .font(.caption2)
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(DS.track)
                    Capsule().fill(tint)
                        .frame(width: max(2, geo.size.width * min(max(fraction, 0), 1)))
                }
            }
            .frame(height: 3)
        }
    }
}

/// 分区底部操作条（固定不随滚动）。
struct BottomBar<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: DS.md) {
            content
        }
        .padding(.horizontal, DS.pageInset)
        .padding(.vertical, DS.md)
        .background(.bar)
        .overlay(alignment: .top) {
            Rectangle().fill(DS.divider).frame(height: DS.hairline)
        }
    }
}