import SwiftUI

/// 瞬态结果卡片（清理/退出进程后浮出，8 秒自动消失）。
struct OperationResultCard: View {
    let result: OperationResult

    private var tint: Color {
        switch result.kind {
        case .success: return Color(nsColor: .systemGreen)
        case .warning: return Color(nsColor: .systemOrange)
        case .error: return Color(nsColor: .systemRed)
        }
    }

    private var symbol: String {
        switch result.kind {
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: DS.md) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title).font(.callout.weight(.semibold))
                Text(result.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DS.sm)
            Button {
                OperationResultCenter.shared.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L(L("关闭", "Close"), "Dismiss"))
        }
        .padding(DS.md)
        .frame(width: 320, alignment: .leading)
        .background(.regularMaterial, in: DS.shape(DS.cardRadius))
        .overlay(DS.shape(DS.cardRadius).strokeBorder(tint.opacity(0.28), lineWidth: DS.hairline))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .onTapGesture { OperationResultCenter.shared.dismiss() }
    }
}