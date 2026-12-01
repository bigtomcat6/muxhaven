#if os(macOS)
import MuxHavenCore
import SwiftUI

struct ItemDragPreview: View {
    let title: String
    var symbol: String = "terminal"
    let width: CGFloat
    var harness: HarnessKind? = nil

    var body: some View {
        HStack(spacing: 8) {
            if let harness {
                HarnessMark(kind: harness)
            } else {
                Image(systemName: symbol).foregroundStyle(.secondary)
            }
            Text(title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.body)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: min(max(width, 160), 280), alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }
}
#endif
