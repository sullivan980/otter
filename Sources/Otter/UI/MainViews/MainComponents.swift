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
// MARK: - 首屏骨架
//
// 列表枚举 / 扫描出第一批结果前的占位。静态灰块，不跑动画、不占 timer；
// 骨架比例固定，避免每帧重建。

/// 应用列表骨架行（图标 + 两行文字 + 体积占位）。
struct SkeletonList: View {
    var rows: Int = 6

    var body: some View {
        VStack(spacing: DS.xs) {
            ForEach(0..<rows, id: \.self) { index in
                HStack(spacing: DS.sm) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(DS.track)
                        .frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: 5) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(DS.track)
                            .frame(width: index % 2 == 0 ? 132 : 104, height: 9)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(DS.track.opacity(0.7))
                            .frame(width: index % 3 == 0 ? 188 : 148, height: 7)
                    }
                    Spacer(minLength: DS.sm)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(DS.track)
                        .frame(width: 40, height: 9)
                }
                .padding(.horizontal, DS.sm)
                .frame(height: 38)
            }
        }
        .padding(.horizontal, DS.sm)
        .accessibilityHidden(true)
    }
}

// MARK: - 失败原因的人话与分组
//
// 废纸篓操作失败时引擎带回的是 "路径：系统原文"。直接铺在顶部既吵又难读，
// 这里统一转成「人话原因 + 路径清单」；权限类失败给「完全磁盘访问权限」入口。

/// 按原因分组的失败明细（同一原因只显示一次，路径弱化列出）。
struct TrashFailureGroup: Identifiable {
    let reason: String
    let paths: [String]
    var id: String { reason }
}

enum FailureText {
    /// 系统原文是否属于「没有权限」（TCC / POSIX EACCES 等）。
    static func isPermission(_ raw: String) -> Bool {
        let s = raw.lowercased()
        return raw.contains("权限") || s.contains("permission")
            || s.contains("not permitted") || s.contains("eacces")
            || s.contains("code=13")
    }

    /// 系统原文是否表示目标已不存在。
    static func isMissing(_ raw: String) -> Bool {
        let s = raw.lowercased()
        return raw.contains("不存在") || s.contains("not found")
            || s.contains("no such file") || s.contains("code=2")
    }

    /// 系统原文是否是安全护栏主动跳过。
    static func isProtected(_ raw: String) -> Bool {
        raw.contains("不安全路径") || raw.contains("受保护") || raw.lowercased().contains("unsafe path")
    }

    /// 把一句引擎原文转成人话原因。
    static func humanize(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return L("未知原因", "Unknown reason") }
        if isProtected(s) { return L("受保护的路径，已跳过", "Protected path; skipped") }
        if isMissing(s) { return L("项目已不存在", "Item no longer exists") }
        if isPermission(s) { return L("没有访问权限", "No access permission") }
        // 未知原文不进主文案：统一人话结论，系统原文只放在「技术细节」折叠区。
        return L("系统拒绝了这次操作", "The system refused this operation")
    }

    /// 拆 "路径：原因"（中文冒号优先，英文冒号兜底）。
    static func splitFailure(_ raw: String) -> (path: String, reason: String) {
        for prefix in ["拒绝不安全路径：", "Refusing unsafe path: "] {
            if raw.hasPrefix(prefix) {
                return (String(raw.dropFirst(prefix.count)), L("受保护的路径，已跳过", "Protected path; skipped"))
            }
        }
        for prefix in ["不存在：", "Not found: "] {
            if raw.hasPrefix(prefix) {
                return (String(raw.dropFirst(prefix.count)), L("项目已不存在", "Item no longer exists"))
            }
        }
        if let range = raw.range(of: "：") {
            return (String(raw[..<range.lowerBound]), String(raw[range.upperBound...]))
        }
        if let range = raw.range(of: ": ") {
            return (String(raw[..<range.lowerBound]), String(raw[range.upperBound...]))
        }
        return ("", raw)
    }

    /// 失败明细按人话原因分组；同因合并，顺序按首次出现。
    static func groups(_ failures: [String]) -> [TrashFailureGroup] {
        var order: [String] = []
        var buckets: [String: [String]] = [:]
        for failure in failures {
            let (path, reason) = splitFailure(failure)
            let key = humanize(reason)
            if buckets[key] == nil { order.append(key) }
            if !path.isEmpty { buckets[key, default: []].append(path) }
            else if buckets[key] == nil { buckets[key] = [] }
        }
        return order.map { TrashFailureGroup(reason: $0, paths: buckets[$0] ?? []) }
    }

    /// 是否有权限类失败（决定要不要露「打开设置」入口）。
    static func needsPermissionGuidance(_ failures: [String]) -> Bool {
        failures.contains { isPermission(splitFailure($0).reason) }
    }

    /// 打开「系统设置 → 隐私与安全性 → 完全磁盘访问权限」。
    static func openFullDiskAccessSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    /// 扫描失败时的一句话标题（人话）；原文留给副标题。
    static func scanFailureTitle(_ raw: String) -> String {
        if isPermission(raw) {
            return L("扫描失败：没有读取 ~/Library 的权限",
                     "Scan failed: no permission to read ~/Library")
        }
        if isMissing(raw) {
            return L("扫描失败：部分目录已不存在", "Scan failed: some folders no longer exist")
        }
        return L("扫描失败", "Scan failed")
    }
}

/// 废纸篓失败明细：人话原因分组 + 弱化路径 + 权限设置入口。
struct TrashFailureDetail: View {
    let failures: [String]

    private var groups: [TrashFailureGroup] { FailureText.groups(failures) }
    private var needsGuidance: Bool { FailureText.needsPermissionGuidance(failures) }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.reason)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(group.paths, id: \.self) { path in
                        Text(path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
            }
            TechnicalDetailDisclosure(text: failures.joined(separator: "\n"))
            if needsGuidance {
                Button {
                    FailureText.openFullDiskAccessSettings()
                } label: {
                    Label(L("在系统设置中允许「完全磁盘访问权限」",
                            "Allow Full Disk Access in System Settings"),
                          systemImage: "arrow.up.forward.app")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .padding(DS.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.fill, in: DS.shape(DS.rowRadius))
    }
}

/// 系统原文折叠区：失败横幅主文案只放人话结论，原文收在这里。
struct TechnicalDetailDisclosure: View {
    let text: String
    @State private var expanded = false

    var body: some View {
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                Text(text)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, DS.xs)
            } label: {
                Text(L("技术细节", "Technical details"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, DS.sm)
        }
    }
}


// MARK: - 完全磁盘访问提示条

/// 页头的 FDA 提示：可关闭；两个动作（打开系统设置 / 知道了）。
struct PermissionBanner: View {
    let title: String
    let message: String
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: DS.md) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(nsColor: .systemOrange))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DS.sm)
            HStack(spacing: DS.sm) {
                Button(L("打开系统设置", "Open System Settings"), action: onOpenSettings)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button(L("知道了", "Got it"), action: onDismiss)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, DS.md)
        .padding(.vertical, 10)
        .background(Color(nsColor: .systemOrange).opacity(0.09), in: DS.shape(DS.rowRadius))
        .overlay(DS.shape(DS.rowRadius)
            .strokeBorder(Color(nsColor: .systemOrange).opacity(0.22), lineWidth: DS.hairline))
    }
}

// MARK: - 废纸篓失败横幅（含权限类一键重试）

/// 部分失败横幅：主文案 = 结论 + 影响；权限类失败额外给「重新尝试」。
/// 系统原文只出现在展开后的「技术细节」里。
struct TrashFailureBanner: View {
    let report: TrashReport
    @Binding var showDetails: Bool
    var onRetry: (() -> Void)? = nil

    private var permissionLike: Bool { FailureText.needsPermissionGuidance(report.failures) }

    private var message: String {
        if !showDetails, permissionLike {
            return L("这些项目仍在原处，未被删除。若刚在系统设置里授权，请重开 Otter 后再点「重新尝试」——权限要重开 App 才生效。",
                     "These items are still in place and were not deleted. If you just granted access, reopen Otter before retrying — the permission takes effect after a restart.")
        }
        return L("这些项目仍在原处，未被删除。可以重试；若反复失败，多为缺少「完全磁盘访问权限」。",
                 "These items are still in place and were not deleted. Retry; repeated failures usually mean Full Disk Access is missing.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            HStack(alignment: .top, spacing: DS.md) {
                Image(systemName: BannerKind.warning.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("已移入 \(report.moved) 项，\(report.failures.count) 项未能移动",
                           "Moved \(report.moved), \(report.failures.count) failed"))
                        .font(.callout.weight(.medium))
                    if !showDetails {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: DS.sm)
                HStack(spacing: DS.sm) {
                    if permissionLike, let onRetry = onRetry {
                        Button(L("重新尝试", "Try Again"), action: onRetry)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    Button(showDetails ? L("收起原因", "Hide reasons") : L("查看原因", "Show reasons")) {
                        showDetails.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, DS.md)
            .padding(.vertical, 10)
            .background(Color(nsColor: .systemOrange).opacity(0.09), in: DS.shape(DS.rowRadius))
            .overlay(DS.shape(DS.rowRadius)
                .strokeBorder(Color(nsColor: .systemOrange).opacity(0.22), lineWidth: DS.hairline))

            if showDetails {
                TrashFailureDetail(failures: report.failures)
            }
        }
    }
}
