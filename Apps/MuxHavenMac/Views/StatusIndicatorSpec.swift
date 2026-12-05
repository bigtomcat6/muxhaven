#if os(macOS)
import Foundation
import MuxHavenCore

/// How one session's status is drawn (UI icon spec §4.2): a 1:1 mapping of the reported agent
/// status and process state to a symbol, tint and motion. It never infers an outcome.
struct StatusIndicatorSpec: Equatable {
    enum Kind: Equatable {
        case working, retrying, waiting, waitingUnconfirmed, completed, failed, cancelled, idle,
             snapshotIncomplete, monitoringLost, completionOnly, failedToStart, interrupted
    }

    enum Tint: Equatable { case blue, orange, green, red, secondary }

    enum Motion: Equatable { case none, rotate, breathe, bounceOnEntry }

    enum Elapsed: Equatable {
        case running(since: Date)
        case finished(duration: Duration)

        func minutes(at now: Date) -> Int {
            switch self {
            case .running(let since): StatusIndicatorSpec.elapsedMinutes(since: since, now: now)
            case .finished(let duration): max(0, Int(duration.components.seconds / 60))
            }
        }
    }

    let kind: Kind
    let symbol: String
    let tint: Tint
    let motion: Motion
    let isStale: Bool
    let elapsed: Elapsed?

    var since: Date? {
        guard case .running(let since) = elapsed else { return nil }
        return since
    }

    /// Whether elapsed minutes belong next to this indicator where a surface shows them.
    var showsElapsed: Bool { elapsed != nil }

    /// A Home row's orange attention line belongs only to a wait the user has not yet answered.
    var showsAttentionLine: Bool { kind == .waiting && !isStale }

    private init(_ kind: Kind, _ symbol: String, _ tint: Tint, _ motion: Motion = .none,
                 stale: Bool = false, since: Date? = nil, duration: Duration? = nil) {
        self.kind = kind
        self.symbol = symbol
        self.tint = tint
        self.motion = motion
        self.isStale = stale
        self.elapsed = if let duration { .finished(duration: duration) }
                       else if let since { .running(since: since) }
                       else { nil }
    }

    /// Process failures replace the agent indicator; any other ended process shows none.
    static func make(label: StatusLabel, process: TerminalProcessState) -> StatusIndicatorSpec? {
        switch process {
        case .failedToStart: return StatusIndicatorSpec(.failedToStart, "exclamationmark.triangle.fill", .red)
        case .interrupted: return StatusIndicatorSpec(.interrupted, "arrow.counterclockwise.circle", .orange)
        default: if !process.isLive { return nil }
        }
        switch label {
        case .notMonitored, .exited: return nil
        case .working(let since):
            return StatusIndicatorSpec(.working, "lucide-loader-circle", .secondary, .rotate, since: since)
        case .retrying(let since):
            return StatusIndicatorSpec(.retrying, "arrow.clockwise", .blue, .rotate, since: since)
        case .waiting(let since, let stale):
            return StatusIndicatorSpec(.waiting, "hand.raised.fill", .orange, .breathe, stale: stale, since: since)
        case .waitingUnconfirmed(let since):
            return StatusIndicatorSpec(.waitingUnconfirmed, "hand.raised.fill", .orange, since: since)
        case .completed(let stale, let duration):
            return StatusIndicatorSpec(.completed, "checkmark.circle.fill", .green, .bounceOnEntry,
                                       stale: stale, duration: duration)
        case .failed(let stale, let duration):
            return StatusIndicatorSpec(.failed, "xmark.circle.fill", .red, .bounceOnEntry,
                                       stale: stale, duration: duration)
        case .cancelled(let stale, let duration):
            return StatusIndicatorSpec(.cancelled, "stop.circle", .secondary, stale: stale, duration: duration)
        case .idle: return StatusIndicatorSpec(.idle, "moon.zzz", .secondary)
        case .snapshotIncomplete: return StatusIndicatorSpec(.snapshotIncomplete, "exclamationmark.circle", .orange)
        case .monitoringLost: return StatusIndicatorSpec(.monitoringLost, "eye.slash", .secondary)
        case .completionOnly: return StatusIndicatorSpec(.completionOnly, "circle.dashed", .secondary)
        }
    }

    /// A Host-reported agent-family child status. Elapsed time and outcomes are
    /// never inferred here; the Host supplies the status verbatim.
    static func agent(_ status: AgentStatus?) -> StatusIndicatorSpec {
        switch status ?? .idle {
        case .idle: return StatusIndicatorSpec(.idle, "moon.zzz", .secondary)
        case .working: return StatusIndicatorSpec(.working, "lucide-loader-circle", .secondary, .rotate)
        case .retrying: return StatusIndicatorSpec(.retrying, "arrow.clockwise", .blue, .rotate)
        case .waitingForInput: return StatusIndicatorSpec(.waiting, "hand.raised.fill", .orange, .breathe)
        case .completed: return StatusIndicatorSpec(.completed, "checkmark.circle.fill", .green, .bounceOnEntry)
        case .failed: return StatusIndicatorSpec(.failed, "xmark.circle.fill", .red, .bounceOnEntry)
        case .cancelled: return StatusIndicatorSpec(.cancelled, "stop.circle", .secondary)
        case .disconnected: return StatusIndicatorSpec(.monitoringLost, "eye.slash", .secondary)
        }
    }

    /// A sidebar row's indicator. Completion history remains in the session; the row only keeps
    /// a completed badge while that outcome is unread.
    static func sidebar(_ session: TerminalSession, read: ReadState) -> StatusIndicatorSpec? {
        let label = session.presentedStatusLabel
        if case .completed = label, read.unreadSince == nil { return nil }
        return make(label: label, process: session.process)
    }

    /// Continuous effects run only while someone can see them and the state is current.
    func animates(windowVisible: Bool, reduceMotion: Bool) -> Bool {
        switch motion {
        case .rotate, .breathe: !isStale && windowVisible && !reduceMotion
        case .none, .bounceOnEntry: false
        }
    }

    /// Bounce only on a transition observed after the indicator appeared, never on first display.
    static func bouncesOnEntry(previous: Kind?, current: StatusIndicatorSpec) -> Bool {
        guard current.motion == .bounceOnEntry, !current.isStale, let previous else { return false }
        return previous != current.kind
    }

    static func elapsedMinutes(since: Date, now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(since) / 60))
    }

    /// Counts for a group header: current waiting, and working including retrying; stale and
    /// missing indicators are skipped.
    static func summary(_ specs: [StatusIndicatorSpec?]) -> (waiting: Int, working: Int) {
        specs.reduce(into: (waiting: 0, working: 0)) { counts, spec in
            guard let spec, !spec.isStale else { return }
            switch spec.kind {
            case .waiting, .waitingUnconfirmed: counts.waiting += 1
            case .working, .retrying: counts.working += 1
            default: break
            }
        }
    }
}
#endif
