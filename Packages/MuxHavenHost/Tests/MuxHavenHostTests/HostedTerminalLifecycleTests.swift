import Dispatch
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

struct HostedTerminalLifecycleTests {
    @Test func exitReplacesRecentActivityWithUnthrottledExitTime() throws {
        let queue = DispatchQueue(label: "MuxHaven.test.exit-activity")
        try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exec sleep 30"],
                workingDirectory: "/tmp", title: "Exit", harness: .shell), queue: queue, changes: changes)
            defer { state.finish() }
            state.dataReceived(slice: Array("recent output".utf8)[...])
            let activity = state.session.lastActivityAt
            state.activity()
            #expect(state.session.lastActivityAt == activity)
            let beforeExit = Date()
            state.processTerminated(state.process, exitCode: 3)
            let afterExit = Date()
            #expect(state.session.process == .exited(code: 3))
            #expect(state.session.lastActivityAt > activity)
            #expect(state.session.lastActivityAt >= beforeExit)
            #expect(state.session.lastActivityAt <= afterExit)
        }
    }

    @Test func duplicateTerminationKeepsFirstObservedExit() throws {
        let queue = DispatchQueue(label: "MuxHaven.test.duplicate-exit")
        try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exec sleep 30"],
                workingDirectory: "/tmp", title: "Duplicate", harness: .shell),
                queue: queue, changes: changes)
            defer { state.finish() }
            let process = state.process!
            state.processTerminated(process, exitCode: 3)
            state.processTerminated(process, exitCode: 4)
            #expect(state.session.process == .exited(code: 3))
        }
    }

    @Test func everyLaunchConfiguresTwoSecondFinalDrain() throws {
        let queue = DispatchQueue(label: "MuxHaven.test.final-drain")
        try queue.sync {
            for _ in 0..<2 {
                let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                    executable: "/bin/sh", arguments: ["-c", "exec sleep 30"],
                    workingDirectory: "/tmp", title: "Drain", harness: .shell), queue: queue, changes: changes)
                defer { state.finish() }
                #expect(state.process.drainTimeout == 2)
            }
        }
    }

    @Test func endedAndFinishedTerminalsIgnoreFocus() throws {
        let queue = DispatchQueue(label: "MuxHaven.test.ended-focus")
        try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exec sleep 30"],
                workingDirectory: "/tmp", title: "Focus", harness: .shell), queue: queue, changes: changes)
            defer { state.finish() }
            let attachment = state.attach()
            state.processTerminated(state.process, exitCode: 0)
            for finished in [false, true] {
                if finished { state.finish() }
                state.screen.feed(Array("\u{1B}[?1004h".utf8))
                #expect(state.screen.drainReplies() == [Array("\u{1B}[O".utf8)])
                state.setFocus(attachment.id, focused: true)
                #expect(state.screen.drainReplies().isEmpty)
                // Re-enabling observes the emulator's state, not just an empty reply queue.
                state.screen.feed(Array("\u{1B}[?1004l\u{1B}[?1004h".utf8))
                #expect(state.screen.drainReplies() == [Array("\u{1B}[O".utf8)])
                state.screen.feed(Array("\u{1B}[?1004l".utf8))
            }
        }
    }

    @Test func focusReplyFloodUsesExistingReplyBudget() throws {
        let queue = DispatchQueue(label: "MuxHaven.test.focus-budget")
        try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exec sleep 30"],
                workingDirectory: "/tmp", title: "Focus", harness: .shell), queue: queue, changes: changes)
            defer { state.finish() }
            let attachment = state.attach()
            state.dataReceived(slice: Array("\u{1B}[?1004h".utf8)[...])
            // Hold the serial queue so write completions cannot release the charged reply bytes.
            for index in 0..<30_000 { state.setFocus(attachment.id, focused: index.isMultiple(of: 2)) }
            #expect(state.session.process == .terminating)
            #expect(state.screen.drainReplies().isEmpty)
        }
    }

    @Test func finishedStateRejectsAlreadyCapturedCallbacks() throws {
        let queue = DispatchQueue(label: "MuxHaven.test.late-callback")
        try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exec sleep 30"],
                workingDirectory: "/tmp", title: "Before", harness: .shell), queue: queue, changes: changes)
            // Model the strong delegate/process references captured by an already queued delivery.
            let process = state.process!
            let before = state.session
            state.finish()
            state.finish()
            state.dataReceived(slice: Array("late\u{1B}]2;After\u{7}".utf8)[...])
            #expect(state.session == before)
            #expect(state.preview(lines: 1).isEmpty)
            state.processTerminated(process, exitCode: 3)
            #expect(state.session == before)
            // A DSR after finish used to dereference the released IUO process.
            state.dataReceived(slice: Array("\u{1B}[6n".utf8)[...])
        }
    }
}
