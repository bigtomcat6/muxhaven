#if os(macOS)
import MuxHavenCore
import SwiftUI

/// Identifies the running harness; monochrome keeps color reserved for status.
struct HarnessMark: View {
    let kind: HarnessKind
    var size: CGFloat = 16
    @Environment(\.displayScale) private var displayScale

    init(kind: HarnessKind, size: CGFloat = 16) {
        self.kind = kind
        self.size = size
    }

    var body: some View {
        ZStack {
            if let shape = HarnessMarkShapes.shape(for: kind, displayScale: displayScale) {
                shape.fill(.secondary, style: FillStyle(eoFill: true))
                if kind == .opencode {
                    OpenCodeMarkInset().fill(.secondary.opacity(0.25))
                }
            } else {
                Image(systemName: Self.fallbackSymbol(for: kind))
                    .font(.system(size: size * 0.8))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind.displayName)
    }

    static func fallbackSymbol(for kind: HarnessKind) -> String {
        kind == .shell ? "terminal" : "sparkles"
    }
}
#endif
