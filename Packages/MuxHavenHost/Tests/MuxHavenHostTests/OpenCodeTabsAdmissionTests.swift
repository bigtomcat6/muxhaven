#if canImport(Darwin)
import Darwin
import Dispatch
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Synchronization
import Testing
@testable import MuxHavenHost

/// A synthetic plugin peer at the real private transport boundary. No provider is launched.
private final class TabAdmissionFixture: Sendable {
    final class Peer: Sendable {
        let fd: Int32
        let input = Mutex(Data())
        init(_ url: URL) throws {
            fd = try IngressSocket.make(); var address = try IngressSocket.address(url)
            let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            guard result == 0 || errno == EINPROGRESS else { close(fd); throw POSIXError(.ECONNREFUSED) }
        }
        deinit { close(fd) }
        func send(_ message: OpenCodeBridgeControlMessage) throws {
            let bytes = try OpenCodeBridgeControlWire.encode(message)
            let count = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            guard count == bytes.count else { throw POSIXError(.EIO) }
        }
        func read(timeout: Duration = .seconds(3)) async throws -> OpenCodeBridgeControlMessage {
            let until = ContinuousClock.now + timeout
            while ContinuousClock.now < until {
                var bytes = [UInt8](repeating: 0, count: 8192)
                let count = recv(fd, &bytes, bytes.count, 0)
                if count == 0 { throw POSIXError(.ECONNRESET) }
                let payload: Data? = input.withLock {
                    if count > 0 { $0.append(contentsOf: bytes.prefix(count)) }
                    guard $0.count >= 4 else { return nil }
                    let size = $0.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                    guard $0.count >= size + 4 else { return nil }
                    let result = Data($0.dropFirst(4).prefix(size)); $0.removeFirst(size + 4); return result
                }
                if let payload { return try OpenCodeBridgeControlWire.decode(payload) }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw POSIXError(.ETIMEDOUT)
        }
    }
    let base: URL, runtime: URL, host: PersistentTerminalHost, local: LocalTerminalHost
    let paths: HostServicePaths, server: HostRPCServer, owner: RemoteTerminalHost
    let terminal: TerminalSessionID, bridge: UUID, peer: Peer
    let outputFD: Int32, outputAcknowledgements: AsyncThrowingStream<Void, Error>
    let admitted = Mutex(false)
    private init(base: URL, runtime: URL, host: PersistentTerminalHost, local: LocalTerminalHost, paths: HostServicePaths,
                 server: HostRPCServer, owner: RemoteTerminalHost, terminal: TerminalSessionID, bridge: UUID, peer: Peer,
                 outputFD: Int32, outputAcknowledgements: AsyncThrowingStream<Void, Error>) {
        self.base = base; self.runtime = runtime; self.host = host; self.local = local; self.paths = paths; self.server = server
        self.owner = owner; self.terminal = terminal; self.bridge = bridge; self.peer = peer
        self.outputFD = outputFD; self.outputAcknowledgements = outputAcknowledgements
    }
    static func run(_ body: (TabAdmissionFixture) async throws -> Void) async throws {
        let base = URL(fileURLWithPath: "/private/tmp/mh-na-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let local = LocalTerminalHost(configuration: .init(runtimeBase: base))
        let host = try PersistentTerminalHost(local: local, store: SessionStore(directory: base.appendingPathComponent("db")))
        let paths = try HostServicePaths(namespace: "rpc", base: base), server = HostRPCServer(host: host, paths: paths)
        try server.start(); let owner = RemoteTerminalHost(paths: paths)
        do {
            let outputPath = base.appendingPathComponent("output").path
            let acknowledgementPath = base.appendingPathComponent("output-ack").path
            try #require(mkfifo(outputPath, 0o600) == 0)
            try #require(mkfifo(acknowledgementPath, 0o600) == 0)
            let outputFD = open(outputPath, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            try #require(outputFD >= 0)
            defer { close(outputFD) }
            let acknowledgementFD = open(acknowledgementPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            try #require(acknowledgementFD >= 0)
            let acknowledgements = AsyncThrowingStream<Void, Error>.makeStream()
            let acknowledgementSource = DispatchSource.makeReadSource(fileDescriptor: acknowledgementFD)
            acknowledgementSource.setEventHandler {
                var byte: UInt8 = 0
                let count = Darwin.read(acknowledgementFD, &byte, 1)
                if count == 1, byte == 1 { acknowledgements.continuation.yield(()) }
                else if count >= 0 { acknowledgements.continuation.finish(throwing: POSIXError(count == 0 ? .EPIPE : .EPROTO)) }
                else if errno != EAGAIN && errno != EINTR { acknowledgements.continuation.finish(throwing: POSIXError(.EIO)) }
            }
            acknowledgementSource.setCancelHandler { close(acknowledgementFD); acknowledgements.continuation.finish() }
            // run owns both FIFO descriptors; Host shutdown owns the shell and its FIFO ends.
            defer { acknowledgementSource.cancel(); acknowledgementSource.activate() }
            var spec = TerminalLaunchSpec(executable: "/bin/sh", arguments: ["-c", #"/bin/stty -echo -icanon; exec 3< "$1" 4> "$2"; printf '\033]2;Fixture-ready\007'; while IFS= read -r output <&3; do printf '%b' "$output" || exit; printf '\001' >&4 || exit; done"#, "fixture", outputPath, acknowledgementPath], workingDirectory: base.path, title: "Synthetic", harness: .shell)
            spec.shellIntegrationEnabled = false
            let terminal = try await owner.create(spec)
            try await eventually("fixture-title") { await local.sessions().first?.title == "Fixture-ready" }
            acknowledgementSource.activate()
            let runtime = try #require(FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix("MuxHaven-") })
            let bridge = UUID(); var context = OpenCodeLaunchContext(workingDirectory: base.path, home: base.path)
            context.profile = .v2_1_4; context.reportedVersion = "2.2.0"; context.bridgeID = bridge
            try StatusIngressClient.send(.init(terminalID: terminal.id, source: .shellIntegration,
                payload: JSONEncoder().encode(ShellIntegrationEvent.openCodeStartV2(context: context))), to: runtime.appendingPathComponent("s"), timeout: .milliseconds(250))
            try await eventually("fixture-activity") { await local.sessions().first?.activity?.harness == .opencode }
            let peer = try Peer(runtime.appendingPathComponent("b"))
            try peer.send(.hello(terminalID: terminal.id, bridgeID: bridge, providerVersion: "2.2.0", ownerPID: getpid()))
            guard case .welcome = try await peer.read() else { throw POSIXError(.EPROTO) }
            var report = OpenCodeBridgeSnapshot(bridgeID: bridge, sequence: 1, selectionGeneration: 1,
                selectedSessionID: "ses-a", rootSessionID: "ses-a", activity: .working, complete: true,
                sessions: [.init(id: "ses-a")], sdk: "v2", revision: 3)
            report.providerVersion = "2.2.0"
            report.nativeTabs = .init(layoutGeneration: 1, enabled: true, route: .session(.init("ses-a")),
                tabs: [.init(sessionID: .init("ses-a"), title: "Synthetic", active: true, busy: true, attention: false)], canCreate: true, canReopen: false, complete: true)
            report.tabAttention = .init(scopeGeneration: 1, rootSessionIDs: ["ses-a"], sessions: [.init(id: "ses-a")], requests: [], complete: true)
            try StatusIngressClient.send(.init(terminalID: terminal.id, source: .openCodePlugin, payload: JSONEncoder().encode(report)), to: runtime.appendingPathComponent("s"), timeout: .milliseconds(250))
            try await eventually("fixture-controls") { await local.sessions().first?.openCodeNativeTabs?.controlsAvailable == true }
            let fixture = TabAdmissionFixture(base: base, runtime: runtime, host: host, local: local, paths: paths, server: server,
                owner: owner, terminal: terminal.id, bridge: bridge, peer: peer,
                outputFD: outputFD, outputAcknowledgements: acknowledgements.stream)
            try await body(fixture)
            await owner.disconnect(); server.stop(); await host.shutdown()
            try FileManager.default.removeItem(at: base)
        } catch {
            await owner.disconnect(); server.stop(); await host.shutdown()
            try? FileManager.default.removeItem(at: base); throw error
        }
    }
    static func eventually(_ label: String, timeout: Duration = .seconds(3),
                           _ condition: @escaping () async -> Bool) async throws {
        let began = ContinuousClock.now
        let until = began + timeout
        while !(await condition()), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
        let observed = await condition()
        let elapsed = began.duration(to: .now)
        print("stage-diagnostic: test=OpenCodeTabsAdmissionTests stage=\(label) elapsed=\(elapsed) result=\(observed ? "completed" : "deadline-elapsed")")
        try #require(observed, "stage=\(label) elapsed=\(elapsed)")
    }
    func hidden() async throws -> TerminalAttachment {
        let attachment = try await owner.attach(terminal, openCodeNativeTabsRevision: 1)
        var iterator = attachment.updates.makeAsyncIterator()
        while let update = await iterator.next() { if case .bytes = update { break } }
        try await owner.setOpenCodeTabsPresentation(terminal, attachmentID: attachment.id, bridgeID: bridge, layoutGeneration: 1, reportSequence: 1, ready: true)
        guard case .presentation(let request) = try await peer.read() else { throw POSIXError(.EPROTO) }
        try #require(request.mode == .external); try reply(request, restored: false, hidden: true)
        try await outputFence(request)
        // The terminal's serial queue applies the confirmed mode before it yields a
        // change; `sessions()` republishes that projection from a separately scheduled
        // task. Wait for the published session, using the suite-wide deadline only as
        // a failure bound under full-suite scheduling pressure.
        try await Self.eventually("hidden-external-presentation", timeout: TestDeadline.progress) {
            await self.local.sessions().first { $0.id == self.terminal }?.openCodeNativeTabs?.presentation == .external
        }
        return attachment
    }
    func reply(_ request: OpenCodeTabPresentationRequest, restored: Bool, hidden: Bool) throws {
        try peer.send(.presentationReceipt(.init(bridgeID: bridge, layoutGeneration: request.layoutGeneration,
            presentationSequence: request.presentationSequence, restored: restored, hidden: hidden)))
    }
    func outputFence(_ request: OpenCodeTabPresentationRequest, content: String = "") async throws {
        let token = try #require(request.outputFence)
        let bytes = (content + "\u{1B}]2;" + OpenCodeTabOutputFence.title(token) + "\u{7}").utf8
        let command = Array((bytes.map { String(format: "\\0%03o", Int($0)) }.joined() + "\n").utf8)
        try #require(command.count <= Int(PIPE_BUF))
        let count = command.withUnsafeBytes { Darwin.write(outputFD, $0.baseAddress, $0.count) }
        guard count == command.count else { throw POSIXError(.EIO) }
        // The child acknowledges printf, not canonical consumption; only the real parser admits the fence.
        var acknowledgements = outputAcknowledgements.makeAsyncIterator()
        _ = try #require(try await acknowledgements.next())
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct OpenCodeTabsAdmissionTests {
    @Test func legacyAttachWaitsForRestoreWithoutEndingThePTY() async throws {
        try await TabAdmissionFixture.run { f in
            let trace = TestStageTrace("OpenCodeTabsAdmissionTests.legacyAttachWaitsForRestoreWithoutEndingThePTY")
            trace.mark("hidden:begin")
            let retained = try await f.hidden(); defer { withExtendedLifetime(retained) {} }
            trace.mark("hidden:completed")
            let legacy = RemoteTerminalHost(paths: f.paths)
            let joining = Task { let a = try await legacy.attach(f.terminal); f.admitted.withLock { $0 = true }; return a }
            guard case .presentation(let request) = try await f.peer.read() else { throw POSIXError(.EPROTO) }
            trace.mark("restore:request-received")
            #expect(request.mode == .native); #expect(!f.admitted.withLock { $0 })
            try f.reply(request, restored: true, hidden: false)
            trace.mark("restore:receipt-sent")
            // Hold restored PTY bytes after a valid control-channel receipt. Waiting
            // here is a negative safety observation, never an inferred success.
            try await Task.sleep(for: .milliseconds(150))
            trace.mark("restore:negative-hold-completed")
            #expect(!f.admitted.withLock { $0 })
            var foreign = request; foreign.outputFence = UUID()
            try await f.outputFence(foreign)
            trace.mark("restore:foreign-fence-sent")
            #expect(!f.admitted.withLock { $0 })
            try await f.outputFence(request, content: "\u{1B}[2J\u{1B}[HNATIVE_CHROME\r\n")
            trace.mark("restore:output-fence-sent")
            trace.mark("joining:await:begin")
            let attachment = try await joining.value
            trace.mark("joining:await:completed")
            var iterator = attachment.updates.makeAsyncIterator()
            let frame = try #require(await iterator.next())
            trace.mark("frame:received")
            guard case .bytes(let bytes) = frame else { Issue.record("First frame must be canonical bytes"); return }
            let decoded = try CanonicalScreen(columns: 80, rows: 24); decoded.feed(bytes)
            let text = decoded.terminal.contentSnapshot(region: .viewport).rows.map(\.text).joined(separator: "\n")
            #expect(text.contains("NATIVE_CHROME"))
            #expect(!text.contains("MuxHaven-OpenCode-Tabs:"))
            #expect(await f.local.sessions().first?.title == "Fixture-ready")
            #expect(await f.local.sessions().first?.process.isLive == true)
            #expect(await f.local.sessions().first?.id == f.terminal)
            trace.mark("test:completed")
            await legacy.disconnect()
        }
    }
    /// A duplicate or post-termination detach of a passive LAN viewer must not
    /// drain unrelated local tab admission or its presentation timer. Once the
    /// id is absent, detach returns before any tab arbitration and leaves the
    /// held legacy admission to its own expiry timer.
    @Test func duplicatePassiveDetachDoesNotDrainLocalTabAdmission() async throws {
        try await TabAdmissionFixture.run { f in
            let retained = try await f.hidden(); defer { withExtendedLifetime(retained) {} }
            let control = try await f.local.remoteControlTerminal(f.terminal)
            let terminal = try #require(control as? HostedTerminal)
            // A legacy local attachment keeps its tab admission pending on the
            // serial queue until its two-second admission deadline expires.
            let local = try terminal.withStateForTesting { try $0.attach() }
            // A passive LAN viewer enters and leaves without local tab arbitration.
            let passive = try await f.host.attachRemote(f.terminal)
            await f.host.detachRemote(passive.attachment.id)
            #expect(terminal.withStateForTesting { $0.attachments[passive.attachment.id] == nil })
            // Hold the queue past the admission deadline so only the timer can
            // expire it; a duplicate detach of the released passive id must run
            // before it and leave the legacy admission intact.
            try terminal.withStateForTesting {
                Thread.sleep(forTimeInterval: 2.1)
                $0.detach(passive.attachment.id)
                #expect($0.attachments[local.id] != nil)
            }
        }
    }
    @Test func missingOutputFenceFailsOnlyTheNewAttachment() async throws {
        try await TabAdmissionFixture.run { f in
            let retained = try await f.hidden(); defer { withExtendedLifetime(retained) {} }
            let legacy = RemoteTerminalHost(paths: f.paths)
            let joining = Task { try await legacy.attach(f.terminal) }
            guard case .presentation(let request) = try await f.peer.read() else { throw POSIXError(.EPROTO) }
            try f.reply(request, restored: true, hidden: false)
            do { _ = try await joining.value; Issue.record("A geometry receipt bypassed canonical consumption") }
            catch { #expect(error as? TerminalHostError == .notRunning) }
            try await f.outputFence(request)
            #expect(await f.local.sessions().first?.process.isLive == true)
            await legacy.disconnect()
        }
    }
    @Test func failedRestoreFailsOnlyLegacyAdmission() async throws {
        try await TabAdmissionFixture.run { f in
            let retained = try await f.hidden(); defer { withExtendedLifetime(retained) {} }; let legacy = RemoteTerminalHost(paths: f.paths)
            let joining = Task { try await legacy.attach(f.terminal) }
            guard case .presentation(let request) = try await f.peer.read() else { throw POSIXError(.EPROTO) }
            try f.reply(request, restored: false, hidden: false)
            do { _ = try await joining.value; Issue.record("Unrestored admission succeeded") }
            catch { #expect(error as? TerminalHostError == .notRunning) }
            #expect(await f.local.sessions().first?.process.isLive == true)
            #expect(await f.owner.sessions().first?.id == f.terminal)
            await legacy.disconnect()
        }
    }
    @Test func missingRestoreStillAdmitsNegotiatedAttachmentAndRetries() async throws {
        try await TabAdmissionFixture.run { f in
            let retained = try await f.hidden(); defer { withExtendedLifetime(retained) {} }
            let viewer = RemoteTerminalHost(paths: f.paths)
            let attachment = try await viewer.attach(f.terminal, openCodeNativeTabsRevision: 1)
            var iterator = attachment.updates.makeAsyncIterator()
            // `attach` returns only after this canonical frame, while the plugin
            // is still silent, so admission never waits for restoration.
            let first = try #require(await iterator.next())
            guard case .bytes = first else { Issue.record("First frame must be canonical bytes"); return }
            guard case .presentation(let silent) = try await f.peer.read() else { throw POSIXError(.EPROTO) }
            #expect(silent.mode == .native)
            // The unanswered request expires after two seconds. A five-second
            // lifecycle observation can fall just before that deadline, so a
            // retry may take almost seven seconds; the read waits for that
            // signal instead of racing a second attachment against it.
            guard case .presentation(let timedOutRetry) = try await f.peer.read(timeout: .seconds(9)) else { throw POSIXError(.EPROTO) }
            #expect(timedOutRetry.mode == .native)
            #expect(timedOutRetry.presentationSequence > silent.presentationSequence)
            // A failed restoration keeps the same negotiated attachment and
            // leaves the next retry to the lifecycle cadence, never a new attach.
            try f.reply(timedOutRetry, restored: false, hidden: false)
            guard case .presentation(let failedRetry) = try await f.peer.read(timeout: .seconds(9)) else { throw POSIXError(.EPROTO) }
            #expect(failedRetry.mode == .native)
            #expect(failedRetry.presentationSequence > timedOutRetry.presentationSequence)
            try f.reply(failedRetry, restored: true, hidden: false)
            withExtendedLifetime(attachment) {}
            #expect(await f.local.sessions().first?.process.isLive == true)
            #expect(await f.local.sessions().first?.id == f.terminal)
            await viewer.disconnect()
        }
    }
    /// A LAN viewer is a passive observer of an existing PTY. It must not enter
    /// the local OpenCode tab-presentation negotiation: doing so would restore
    /// the native strip for a viewer that never renders it, and could delay or
    /// fail the viewer while the local owner deliberately keeps tabs external.
    @Test func passiveLANObserverDoesNotJoinLocalOpenCodeTabArbitration() async throws {
        try await TabAdmissionFixture.run { f in
            let retained = try await f.hidden()
            defer { withExtendedLifetime(retained) {} }
            #expect(await f.local.sessions().first { $0.id == f.terminal }?.openCodeNativeTabs?.presentation == .external)
            // This is the production LAN source seam, not the Unix-RPC local attach.
            let passive = try await f.host.attachRemote(f.terminal)
            let grid = passive.grid
            #expect(passive.attachment.controlling == false)
            var passiveIterator = passive.attachment.updates.makeAsyncIterator()
            let first = try #require(await passiveIterator.next())
            guard case .passive(.reset(let sequence, let eventGrid, let bytes)) = first else {
                Issue.record("Passive attach must start with a canonical grid/reset"); return
            }
            #expect(sequence == 1)
            #expect(eventGrid == grid)
            #expect(!bytes.isEmpty)
            // The viewer's attachment must not emit a native-restoration request.
            do {
                _ = try await f.peer.read(timeout: .milliseconds(200))
                Issue.record("Passive LAN attach negotiated the local tab strip")
            } catch is POSIXError {}
            #expect(await f.local.sessions().first { $0.id == f.terminal }?.openCodeNativeTabs?.presentation == .external)
            // While the passive viewer stays attached, an ordinary local attach must
            // still drive the same native restoration and wait for its output fence.
            let local = RemoteTerminalHost(paths: f.paths)
            let joining = Task { try await local.attach(f.terminal) }
            guard case .presentation(let restore) = try await f.peer.read() else { throw POSIXError(.EPROTO) }
            #expect(restore.mode == .native)
            try f.reply(restore, restored: true, hidden: false)
            try await f.outputFence(restore, content: "\u{1B}[2J\u{1B}[HLOCAL_CHROME\r\n")
            let attachment = try await joining.value
            #expect(await f.local.sessions().first { $0.id == f.terminal }?.openCodeNativeTabs?.presentation == .native)
            #expect(await f.local.sessions().first { $0.id == f.terminal }?.title == "Fixture-ready")
            // Removing the passive observer does not change that local mode.
            await f.host.detachRemote(passive.attachment.id)
            #expect(await f.local.sessions().first { $0.id == f.terminal }?.openCodeNativeTabs?.presentation == .native)
            #expect(await f.local.sessions().first { $0.id == f.terminal }?.process.isLive == true)
            #expect(passive.currentGrid() == grid)
            await local.detach(attachment.id)
            await local.disconnect()
        }
    }
    @Test func grantRevocationCancelsAnInFlightOperation() async throws {
        try await TabAdmissionFixture.run { f in
            let a = try await f.owner.attach(f.terminal, openCodeNativeTabsRevision: 1)
            var iterator = a.updates.makeAsyncIterator(); _ = await iterator.next()
            let viewer = RemoteTerminalHost(paths: f.paths)
            let retained = try await viewer.attach(f.terminal, openCodeNativeTabsRevision: 1); defer { withExtendedLifetime(retained) {} }
            let operation = Task { try await f.owner.performOpenCodeTabOperation(f.terminal, attachmentID: a.id, bridgeID: f.bridge, layoutGeneration: 1, operation: .new) }
            guard case .command(let command) = try await f.peer.read() else { throw POSIXError(.EPROTO) }
            try await viewer.takeControl(f.terminal)
            do { try await operation.value; Issue.record("Revoked command succeeded") }
            catch { #expect(error as? TerminalHostError == .openCodeTabs(.cancelled)) }
            try f.peer.send(.receipt(.init(commandID: command.id, bridgeID: f.bridge, sequence: command.sequence, disposition: .confirmed, observedReportSequence: 1)))
            #expect(await f.local.sessions().first?.process.isLive == true)
            await viewer.disconnect()
        }
    }
}
#endif
