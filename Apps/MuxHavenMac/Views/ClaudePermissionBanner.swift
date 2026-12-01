#if os(macOS)
import MuxHavenCore
import SwiftUI

/// Non-modal permission panel above the terminal. It complements the existing toolbar waiting
/// badge; it never answers by itself, writes a rule, or sends terminal keystrokes.
struct ClaudePermissionBanner: View {
    let model: ClaudePermissionModel
    /// A fixed scroll region keeps a long command from consuming the terminal's usable height.
    /// The text stays complete and selectable; only the viewport is bounded.
    static let summaryViewportHeight: CGFloat = 104
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if let presentation = model.presentation {
            let requestID = presentation.id
            let watchToken = presentation.watchToken
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundStyle(.orange)
                    Text(presentation.title)
                        .font(.callout.weight(.semibold))
                    Spacer(minLength: 8)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(presentation.toolLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(presentation.toolName)
                            .font(.system(.callout, design: .monospaced).weight(.medium))
                    }
                }
                // Keep the exact Host summary selectable and available to accessibility, but
                // bound its viewport so the TUI below remains usable at the minimum window size.
                ScrollView(.vertical) {
                    Text(presentation.summary)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(presentation.summary)
                        .accessibilityLabel("\(presentation.toolLabel): \(presentation.toolName)\n\(presentation.summary)")
                        .accessibilityIdentifier("claude-permission-summary")
                }
                .frame(height: Self.summaryViewportHeight)
                .scrollIndicators(.automatic)
                HStack(spacing: 8) {
                    Button(presentation.allowTitle) {
                        model.submit(.allow, for: requestID, watchToken: watchToken)
                    }
                    .disabled(presentation.isSubmitting)
                    .accessibilityIdentifier("claude-permission-allow")
                    Button(presentation.denyTitle, role: .destructive) {
                        model.submit(.deny, for: requestID, watchToken: watchToken)
                    }
                    .disabled(presentation.isSubmitting)
                    .accessibilityIdentifier("claude-permission-deny")
                    if presentation.isSubmitting {
                        ProgressView().controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(reduceTransparency || contrast == .increased
                          ? Color(nsColor: .controlBackgroundColor) : Color.orange.opacity(0.12))
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("claude-permission")
        }
    }
}
#endif
