#if os(macOS)
import SwiftUI

/// One inset notice at the top of the detail column (UI icon spec §8): orange for warnings,
/// accent for information. Session-specific states use the toolbar instead.
struct NoticeBar: View {
    enum Kind { case warning, info }

    let kind: Kind
    let symbol: String
    let text: String
    let actionTitle: String?
    let action: (() -> Void)?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    init(_ kind: Kind, symbol: String, text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.kind = kind
        self.symbol = symbol
        self.text = text
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        HStack(spacing: 8) {
            Label(text, systemImage: symbol)
                .foregroundStyle(opaque ? Color.primary : tint)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(opaque ? Color(nsColor: .controlBackgroundColor) : tint.opacity(0.12))
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private var opaque: Bool { reduceTransparency || contrast == .increased }

    private var tint: Color { kind == .warning ? .orange : .accentColor }
}
#endif
