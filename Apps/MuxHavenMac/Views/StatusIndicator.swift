#if os(macOS)
import SwiftUI

extension StatusIndicatorSpec {
    /// The localized status, marked as earlier when stale.
    var statusText: String {
        let text = Strings.statusText(kind)
        return isStale ? Strings.staleStatus(text) : text
    }
}

extension EnvironmentValues {
    /// Whether the main window can be seen; continuous status effects stop when it cannot.
    @Entry var windowIsVisible = true
}

/// One status drawn from its `StatusIndicatorSpec`: the symbol, optional elapsed minutes, and the
/// full status text for help and VoiceOver.
struct StatusIndicator: View {
    let spec: StatusIndicatorSpec
    let showsElapsed: Bool
    let showsText: Bool
    @Environment(\.windowIsVisible) private var windowIsVisible
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(spec: StatusIndicatorSpec, showsElapsed: Bool = false, showsText: Bool = false) {
        self.spec = spec
        self.showsElapsed = showsElapsed
        self.showsText = showsText
    }

    var body: some View {
        HStack(spacing: 4) {
            StatusSymbol(spec: spec, reduceMotion: reduceMotion, windowIsVisible: windowIsVisible)
                .frame(width: 14, height: 14)
            if showsText {
                Text(statusText)
            }
            if showsElapsed, let elapsed = spec.elapsed {
                Group {
                    switch elapsed {
                    case .running:
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            Text(elapsedText(elapsed, now: context.date))
                        }
                    case .finished:
                        Text(elapsedText(elapsed, now: .now))
                    }
                }
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
        }
        .opacity(spec.isStale ? 0.55 : 1)
        .fixedSize()
        .help(helpText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private func elapsedText(_ elapsed: StatusIndicatorSpec.Elapsed, now: Date) -> String {
        Strings.elapsedMinutes(elapsed.minutes(at: now))
    }

    private var statusText: String { spec.statusText }

    private var helpText: String {
        guard let since = spec.since else { return accessibilityText }
        return Strings.statusSince(statusText, since)
    }

    private var accessibilityText: String {
        guard let elapsed = spec.elapsed else { return statusText }
        return statusText + ", " + elapsedText(elapsed, now: .now)
    }

}
#endif
