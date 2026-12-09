import AppKit
import SwiftUI

// MARK: - 设计令牌
//
// 全站唯一样式来源：
//   · 间距只用 8pt 栅格（4 / 8 / 12 / 16 / 24）；
//   · 圆角三档：卡片 12、行内 8、控件 7；
//   · 颜色只用语义色 / 系统材质，深浅色外观自动适配，不写死黑或白。
// 目标是「留白 + 对齐 + 材质」带来的质感，不靠阴影、发光或渐变特效。

enum DS {
    // 间距栅格
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24

    // 页面与圆角
    static let pageInset: CGFloat = 24
    static let cardRadius: CGFloat = 12
    static let rowRadius: CGFloat = 8
    static let controlRadius: CGFloat = 7
    static let rowHeight: CGFloat = 30
    static let hairline: CGFloat = 1

    /// 页面底色（浅色 #F6F6F6 / 深色 #282828，随外观切换）。
    static let page = Color(nsColor: .underPageBackgroundColor)

    /// 内容卡片面：浅色为白，深色为比页面略亮的抬升面。
    static let surface = Color(nsColor: NSColor(name: "OtterSurface") { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 0.184, green: 0.184, blue: 0.192, alpha: 1)
            : .white
    })

    /// 极淡的分组面 / 悬停面（比卡片再低一层）。
    static let fill = Color.primary.opacity(0.05)

    /// 进度轨道 / 占位块。
    static let track = Color.primary.opacity(0.10)

    /// 1px 描边与分隔线（自适应深浅色，不用重边框）。
    static let stroke = Color.primary.opacity(0.10)
    static let divider = Color(nsColor: .separatorColor)

    static func shape(_ radius: CGFloat = cardRadius) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }
}

// MARK: - 系统材质底板

/// NSVisualEffectView 的 SwiftUI 包装：侧栏用 .sidebar，面板用 .popover。
struct MaterialBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blending: NSVisualEffectView.BlendingMode = .behindWindow
    var active: Bool = true

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = active ? .active : .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blending
        view.state = active ? .active : .followsWindowActiveState
    }
}

// MARK: - 卡片面

/// 统一卡片外观：内容面 + 1px 描边；无阴影、无发光。
private struct CardSurface: ViewModifier {
    var radius: CGFloat
    var padding: CGFloat?

    func body(content: Content) -> some View {
        content
            .padding(padding ?? 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.surface)
            .clipShape(DS.shape(radius))
            .overlay(DS.shape(radius).strokeBorder(DS.stroke, lineWidth: DS.hairline))
    }
}

extension View {
    /// 统一卡片面。padding 传 nil 时由内容自己控制内边距（例如列表行）。
    func cardSurface(radius: CGFloat = DS.cardRadius, padding: CGFloat? = DS.lg) -> some View {
        modifier(CardSurface(radius: radius, padding: padding))
    }

    /// 只画 1px 描边（用于自绘背景的卡片）。
    func hairlineBorder(radius: CGFloat = DS.cardRadius) -> some View {
        overlay(DS.shape(radius).strokeBorder(DS.stroke, lineWidth: DS.hairline))
    }
}

// MARK: - 指标数值

/// 大数值 + 小单位：数值主导、单位弱化，等宽数字防跳动。
struct MetricValue: View {
    let text: String
    var size: CGFloat = 20
    var tint: Color = .primary

    var body: some View {
        let parts = Self.split(text)
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text(parts.0)
                .font(.system(size: size, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(tint)
            if !parts.1.isEmpty {
                Text(parts.1)
                    .font(.system(size: max(9, size * 0.5), weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// "1.2M/s" → ("1.2", "M/s")；"37%" → ("37", "%")；"--" → ("--", "")
    static func split(_ raw: String) -> (String, String) {
        let body = raw.trimmingCharacters(in: .whitespaces)
        var number = ""
        for ch in body {
            if ch.isNumber || ch == "." || ch == "-" { number.append(ch) } else { break }
        }
        guard !number.isEmpty else { return (body, "") }
        let unit = String(body.dropFirst(number.count))
        return (number, unit)
    }
}
