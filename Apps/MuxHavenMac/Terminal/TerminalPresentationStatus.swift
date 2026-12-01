#if os(macOS)
import Foundation
import MuxHavenCore
#if canImport(OSLog)
import OSLog
#endif

/// What the client can prove about the terminal display connection right now.
///
/// This is deliberately separate from `TerminalProcessState`: a running process can
/// be silent, and an ended process can still have a retained screen replayed by the
/// Host. Only `synchronized` means the renderer has received presentation data.
enum TerminalPresentationStatus: Equatable, Sendable {
    /// Before this view starts its attachment.
    case idle
    /// The attach request is in flight; no Host outcome is known yet.
    case attaching
    /// The Host attached this view, but no presentation bytes have arrived. This is
    /// the normal state for a quiet, connected terminal until the first full snapshot
    /// is replayed. A lost synchronization also returns here because that stream is
    /// still open and awaiting a replacement snapshot.
    case awaitingFirstOutput
    /// The first Host presentation update reached the renderer. Nothing about later
    /// quiet output is inferred from this state.
    case synchronized
    /// The Host refused the attachment or the initial connection failed.
    case connectionFailure
    /// The attachment's update stream ended. Any retained screen is no longer live,
    /// and nothing more will arrive until a new attachment attempt starts.
    case disconnected

    /// A closed stream can still have a screen worth keeping mounted.
    var keepsRendererMounted: Bool { self != .connectionFailure }

    func offersReconnect(for process: TerminalProcessState) -> Bool {
        process.isLive && (self == .connectionFailure || self == .disconnected)
    }
}

/// Pure connection-state reducer for one attachment attempt.
///
/// The attempt UUID is carried through every callback so a late event from a replaced
/// view cannot overwrite the current state. Process state only refines an attachment
/// that has not yet received presentation bytes; a replayed screen remains authoritative.
struct TerminalPresentationState: Equatable, Sendable {
    let attempt: UUID
    private(set) var process: TerminalProcessState
    private(set) var status: TerminalPresentationStatus = .idle
    /// Presence and size of the first replay. The bytes are never stored here.
    private(set) var firstByteCount: Int?

    init(attempt: UUID, process: TerminalProcessState) {
        self.attempt = attempt
        self.process = process
    }

    /// `.unavailable` is explicitly an absence of evidence, not an ended attempt.
    static func isEnded(_ process: TerminalProcessState) -> Bool {
        switch process {
        case .exited, .failedToStart, .interrupted: true
        case .starting, .running, .terminating, .unavailable: false
        }
    }

    mutating func attaching() {
        // A connection already showing a screen must not regress because a duplicate
        // lifecycle callback arrived.
        guard status == .idle || status == .connectionFailure else { return }
        status = .attaching
    }

    mutating func attached() {
        guard status == .attaching else { return }
        // Attach success only proves the Host accepted the view. The promised full
        // snapshot can still be in flight, so wait rather than infer a missing screen.
        status = firstByteCount == nil ? .awaitingFirstOutput : .synchronized
    }

    /// Returns whether this was the first non-empty presentation update.
    @discardableResult
    mutating func receivedFirstBytes(count: Int) -> Bool {
        guard count > 0 else { return false }
        let first = firstByteCount == nil
        if first { firstByteCount = count }
        status = .synchronized
        return first
    }

    /// The synchronized stream lost synchronization while the old screen remains
    /// visible. The connection is still open, so wait for a replacement snapshot
    /// without discarding the retained screen.
    mutating func attachmentLost() {
        if status == .synchronized { status = .awaitingFirstOutput }
    }

    /// The attachment's update stream ended unexpectedly. A retained screen does not
    /// mean the connection is alive, so do not leave the waiting state implying that
    /// more output is still coming.
    mutating func connectionClosed() {
        guard status != .idle else { return }
        status = .disconnected
    }

    /// Process state is diagnostic context only. It can neither prove that a screen
    /// exists nor that the Host will not replay one.
    mutating func updateProcess(_ newProcess: TerminalProcessState) {
        process = newProcess
    }

    mutating func failed() {
        status = .connectionFailure
    }
}

/// Structural attachment diagnostics. Only opaque identities, state names and byte
/// counts are accepted so paths, titles, prompts and terminal contents cannot leak.
enum TerminalAttachmentDiagnostics {
    enum Event: String {
        case attachStarted = "attach.started"
        case attachSucceeded = "attach.succeeded"
        case attachFailed = "attach.failed"
        case processAlreadyEnded = "process.alreadyEnded"
        case processChanged = "process.changed"
        case firstBytes = "presentation.firstBytes"
        case streamClosed = "stream.closed"
    }

    static func line(event: Event, terminalID: TerminalSessionID, attempt: UUID,
                     process: TerminalProcessState, byteCount: Int? = nil) -> String {
        "muxhaven-terminal-presentation event=\(event.rawValue)"
            + " terminal=\(terminalID.rawValue.uuidString) attempt=\(attempt.uuidString)"
            + " state=\(token(process)) bytes=\(byteCount.map(String.init) ?? "unknown")"
    }

    static func record(event: Event, terminalID: TerminalSessionID, attempt: UUID,
                       process: TerminalProcessState, byteCount: Int? = nil) {
        let text = line(event: event, terminalID: terminalID, attempt: attempt,
                        process: process, byteCount: byteCount)
#if canImport(OSLog)
        logger.notice("\(text, privacy: .public)")
#endif
    }

    private static func token(_ process: TerminalProcessState) -> String {
        switch process {
        case .starting: "starting"
        case .running: "running"
        case .interrupted: "interrupted"
        case .terminating: "terminating"
        case .exited: "exited"
        case .failedToStart: "failedToStart"
        case .unavailable: "unavailable"
        }
    }

#if canImport(OSLog)
    private static let logger = Logger(subsystem: "org.muxhaven.local.app",
                                       category: "TerminalPresentation")
#endif
}
#endif
