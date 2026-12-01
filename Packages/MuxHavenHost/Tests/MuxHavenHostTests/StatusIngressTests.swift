import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
@testable import MuxHavenHost

#if canImport(Darwin)
import Darwin

@Suite(.serialized)
struct StatusIngressTests {
    @Test func coalescedReadyPeersRetainArrivalOrder() async throws {
        let dir = try directory()
        let path = dir.appendingPathComponent("s")
        let inbox = Inbox()
        let release = DispatchSemaphore(value: 0)
        let terminal = TerminalSessionID()
        let server = StatusIngressServer(socketURL: path) { value in
            inbox.receive(value)
            if value.payload == Data([0]) {
                _ = release.wait(timeout: .now() + .seconds(2))
            }
        }
        defer { release.signal(); server.stop(); try? FileManager.default.removeItem(at: dir) }
        try server.start()
        try StatusIngressClient.send(StatusIngressMessage(terminalID: terminal, source: .claudeCode, payload: Data([0])),
                                     to: path, timeout: .milliseconds(250))
        try await eventually { inbox.messages.count == 1 }
        try #require(inbox.messages.count == 1)
        // All subsequent peers are complete before the worker resumes its next poll/admission batch.
        for index in 1...8 {
            try StatusIngressClient.send(StatusIngressMessage(terminalID: terminal, source: .claudeCode, payload: Data([UInt8(index)])),
                                         to: path, timeout: .milliseconds(250))
        }
        release.signal()
        try await eventually { inbox.messages.count == 9 }
        #expect(inbox.messages.compactMap { $0.payload.first } == [0, 1, 2, 3, 4, 5, 6, 7, 8])
    }

    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [StatusIngressMessage] = []
        func receive(_ value: StatusIngressMessage) { lock.withLock { values.append(value) } }
        var messages: [StatusIngressMessage] { lock.withLock { values } }
    }

    private func directory() throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("mh-" + UUID().uuidString.prefix(8)))
    }

    private func message(_ count: Int = 2) -> StatusIngressMessage {
        StatusIngressMessage(terminalID: TerminalSessionID(), source: .claudeCode,
                             payload: count == 2 ? Data("{}".utf8) : Data(repeating: 65, count: count))
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }

    private func rawConnect(_ url: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(url.path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        return fd
    }

    private func rawListener(_ url: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(url.path.utf8) + [0]) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, chmod(url.path, 0o600) == 0, listen(fd, 16) == 0 else {
            close(fd); throw POSIXError(.EINVAL)
        }
        return fd
    }

    private func pressureConnections(_ url: URL) throws -> (peers: [Int32], refusals: [Int32]) {
        var peers: [Int32] = []
        var refusals: [Int32] = []
        var completed = false
        defer { if !completed { for fd in peers { close(fd) } } }
        for attempt in 1...24 {
            do { peers.append(try rawConnect(url)) }
            catch let error as POSIXError where error.code == .ECONNREFUSED {
                refusals.append(error.code.rawValue)
                print("ingress-pressure: attempt=\(attempt) errno=\(error.code.rawValue) (ECONNREFUSED)")
            }
        }
        print("ingress-pressure: attempts=24 connected=\(peers.count) refused=\(refusals.count) errnos=\(refusals)")
        completed = true
        return (peers, refusals)
    }

    private func rawConnectedPair(_ url: URL) throws -> (client: Int32, accepted: Int32) {
        let listener = try rawListener(url)
        defer { close(listener) }
        let client = try rawConnect(url)
        let accepted = accept(listener, nil, nil)
        guard accepted >= 0 else {
            let code = errno
            close(client)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        return (client, accepted)
    }

    private enum EOFObservationError: Error, Equatable {
        case timedOut(pending: [Int32])
        case unexpectedData(peer: Int32)
        case socketFailure(Int32)
    }

    private func observeEOF(_ peers: [Int32], deadline: ContinuousClock.Instant,
                            afterWouldBlock: () throws -> Void = {}) throws -> Int {
        let start = ContinuousClock.now
        var pending = peers
        var eofCount = 0, wouldBlockCount = 0, pollCount = 0
        var notified = false
        defer {
            print("ingress-eof: observed=\(eofCount)/\(peers.count) would-block=\(wouldBlockCount) polls=\(pollCount) pending=\(pending) elapsed=\(start.duration(to: .now))")
        }
        while !pending.isEmpty {
            for fd in pending {
                guard ContinuousClock.now < deadline else { throw EOFObservationError.timedOut(pending: pending) }
                var byte: UInt8 = 0
                let count = recv(fd, &byte, 1, MSG_DONTWAIT | MSG_PEEK)
                let code = count < 0 ? errno : 0
                print("ingress-eof: fd=\(fd) recv=\(count) errno=\(code)")
                if count == 0 {
                    pending.removeAll { $0 == fd }
                    eofCount += 1
                } else if count > 0 {
                    throw EOFObservationError.unexpectedData(peer: fd)
                } else if code == EAGAIN || code == EWOULDBLOCK {
                    wouldBlockCount += 1
                    if !notified { notified = true; try afterWouldBlock() }
                } else if code != EINTR {
                    throw EOFObservationError.socketFailure(code)
                }
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw EOFObservationError.timedOut(pending: pending) }
            if pending.isEmpty { return eofCount }
            // One absolute deadline covers all peers; poll waits for readiness, never drains data.
            let parts = remaining.components
            let milliseconds = Int32(min(1_000, max(1, ceil(Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15))))
            var items = pending.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let result = poll(&items, nfds_t(items.count), milliseconds)
            let code = result < 0 ? errno : 0
            pollCount += 1
            print("ingress-eof: poll=\(result) errno=\(code) revents=\(items.map(\.revents))")
            if result < 0 && code != EINTR { throw EOFObservationError.socketFailure(code) }
        }
        return eofCount
    }

    @Test func eofObservationWaitsForControlledClose() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let pair = try rawConnectedPair(dir.appendingPathComponent("s"))
        defer { close(pair.client) }
        var closed = false
        defer { if !closed { close(pair.accepted) } }
        var wouldBlock = false
        let count = try observeEOF([pair.client], deadline: .now + .seconds(1)) {
            wouldBlock = true
            let flags = fcntl(pair.accepted, F_GETFD)
            #expect(flags >= 0)
            let result = close(pair.accepted)
            closed = true
            #expect(result == 0)
            // Do not probe the released FD number: another suite may already have reused it.
            print("ingress-eof-seam: accepted flags=\(flags) close=\(result)")
        }
        #expect(wouldBlock, "The real first recv must be EAGAIN before the controlled close")
        #expect(count == 1)
    }

    @Test func eofObservationHasOneDeadlineForAllPeers() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        var pairs: [(client: Int32, accepted: Int32)] = []
        defer { for pair in pairs { close(pair.client); close(pair.accepted) } }
        for index in 0..<9 { pairs.append(try rawConnectedPair(dir.appendingPathComponent("s\(index)"))) }
        let peers = pairs.map(\.client), start = ContinuousClock.now
        #expect(throws: EOFObservationError.timedOut(pending: peers)) {
            try observeEOF(peers, deadline: start + .milliseconds(25))
        }
        #expect(start.duration(to: .now) >= .milliseconds(25))
    }

    @Test func eofObservationRejectsDataAndUnexpectedErrno() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let pair = try rawConnectedPair(dir.appendingPathComponent("s"))
        defer { close(pair.client); close(pair.accepted) }
        var byte: UInt8 = 65
        #expect(Darwin.send(pair.accepted, &byte, 1, 0) == 1)
        #expect(throws: EOFObservationError.unexpectedData(peer: pair.client)) {
            try observeEOF([pair.client], deadline: .now + .seconds(1))
        }
        #expect(recv(pair.client, &byte, 1, MSG_DONTWAIT | MSG_PEEK) == 1 && byte == 65,
                "EOF observation must not drain or mask unexpected data")
        #expect(throws: EOFObservationError.socketFailure(EBADF)) {
            try observeEOF([-1], deadline: .now + .seconds(1))
        }
    }

    @Test func pressureConnectionsPreserveUnexpectedErrno() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let load = try pressureConnections(dir.appendingPathComponent("missing"))
            defer { for fd in load.peers { close(fd) } }
            Issue.record("Missing endpoint must not be treated as backlog pressure")
        } catch let error as POSIXError {
            #expect(error.code == .ENOENT)
            print("ingress-pressure: unexpected errno=\(error.code.rawValue) (ENOENT) propagated")
        }
    }

    @Test func roundTripDeliversMessage() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = Inbox(), value = message(), path = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        try StatusIngressClient.send(value, to: path, timeout: .milliseconds(250))
        try await eventually { inbox.messages == [value] }
    }

    @Test func rejectsOversizedMessage() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = Inbox(), path = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        for count in [50_000, 70_000] {
            #expect(throws: StatusIngressError.messageTooLarge) {
                try StatusIngressClient.send(message(count), to: path, timeout: .milliseconds(250))
            }
        }
        #expect(inbox.messages.isEmpty)
    }

    @Test func refusesUnsafeDirectory() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(chmod(dir.path, 0o755) == 0)
        #expect(throws: StatusIngressError.unsafeDirectory) { try PrivateRuntimeDirectory.prepare(at: dir) }
        #expect(chmod(dir.path, 0o700) == 0)
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        #expect(throws: StatusIngressError.unsafeDirectory) { try PrivateRuntimeDirectory.prepare(at: link) }
        let file = dir.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(throws: StatusIngressError.unsafeDirectory) { try PrivateRuntimeDirectory.prepare(at: file) }
        #expect(chmod(dir.path, 0o1700) == 0)
        #expect(throws: StatusIngressError.unsafeDirectory) { try PrivateRuntimeDirectory.prepare(at: dir) }
    }

    @Test func refusesExistingSocketPath() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), inbox = Inbox(), value = message()
        let first = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try first.start(); defer { first.stop() }
        let second = StatusIngressServer(socketURL: path) { _ in Issue.record("Collision delivered") }
        #expect(throws: StatusIngressError.socketExists) { try second.start() }
        second.stop()
        try StatusIngressClient.send(value, to: path, timeout: .milliseconds(250))
        try await eventually { inbox.messages == [value] }
    }

    @Test func clientFailsFastWhenSocketMissing() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let start = ContinuousClock.now
        #expect(throws: StatusIngressError.self) {
            try StatusIngressClient.send(message(), to: dir.appendingPathComponent("missing"), timeout: .milliseconds(250))
        }
        #expect(start.duration(to: .now) < .milliseconds(300))
    }

    @Test func permissionsAndOwnedCleanup() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), server = StatusIngressServer(socketURL: dir.appendingPathComponent("s")) { _ in }
        try server.start()
        var info = stat()
        #expect(lstat(dir.path, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o700 && info.st_uid == geteuid())
        #expect(lstat(path.path, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o600 && info.st_uid == geteuid())
        server.stop(); server.stop()
        #expect(lstat(path.path, &info) == -1 && errno == ENOENT)
    }

    @Test func neverRemovesCollisionOrReplacement() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), sentinel = Data("keep".utf8)
        try sentinel.write(to: path)
        let collision = StatusIngressServer(socketURL: path) { _ in }
        #expect(throws: StatusIngressError.socketExists) { try collision.start() }
        collision.stop()
        #expect(try Data(contentsOf: path) == sentinel)
        try FileManager.default.removeItem(at: path)
        let server = StatusIngressServer(socketURL: path) { _ in }
        try server.start()
        try FileManager.default.removeItem(at: path)
        try sentinel.write(to: path)
        server.stop()
        #expect(try Data(contentsOf: path) == sentinel)
    }

    @Test func validatesPathsAndServerParent() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let long = dir.appendingPathComponent(String(repeating: "x", count: 110))
        #expect(throws: StatusIngressError.socketPathTooLong) { try StatusIngressServer(socketURL: long) { _ in }.start() }
        #expect(throws: StatusIngressError.socketPathTooLong) {
            try StatusIngressClient.send(message(), to: long, timeout: .milliseconds(250))
        }
        let nul = URL(fileURLWithPath: dir.path + "/bad\0tail")
        #expect(throws: StatusIngressError.self) { try StatusIngressServer(socketURL: nul) { _ in }.start() }
        #expect(throws: StatusIngressError.self) {
            try StatusIngressClient.send(message(), to: nul, timeout: .milliseconds(250))
        }
        #expect(chmod(dir.path, 0o755) == 0)
        #expect(throws: StatusIngressError.unsafeDirectory) {
            try StatusIngressServer(socketURL: dir.appendingPathComponent("s")) { _ in }.start()
        }
    }

    @Test func silentAndMalformedPeersDoNotBlockIngress() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), inbox = Inbox(), value = message()
        let server = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        let silent = try rawConnect(path); defer { close(silent) }
        for bytes in [Data("not JSON".utf8), Data(repeating: 65, count: 65_537), Data("{}{}".utf8)] {
            let fd = try rawConnect(path)
            _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            _ = shutdown(fd, SHUT_WR); close(fd)
        }
        try StatusIngressClient.send(value, to: path, timeout: .milliseconds(250))
        try await eventually { inbox.messages == [value] }
        try await Task.sleep(for: .milliseconds(350))
        var byte: UInt8 = 0
        #expect(recv(silent, &byte, 1, MSG_DONTWAIT) == 0)
        #expect(inbox.messages == [value])
    }

    @Test func stopUnblocksSilentConnectionsAndReleasesSocket() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: path) { _ in }
        try server.start()
        let fd = try rawConnect(path); defer { close(fd) }
        let start = ContinuousClock.now
        server.stop()
        #expect(start.duration(to: .now) < .milliseconds(300))
        let replacement = StatusIngressServer(socketURL: path) { _ in }
        try replacement.start(); replacement.stop()
    }

    @Test func clientRejectsUnsafeEndpointAndExpiredBudget() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: path) { _ in }
        try server.start(); defer { server.stop() }
        #expect(throws: StatusIngressError.timedOut) { try StatusIngressClient.send(message(), to: path, timeout: .zero) }
        #expect(chmod(path.path, 0o666) == 0)
        #expect(throws: StatusIngressError.self) { try StatusIngressClient.send(message(), to: path, timeout: .milliseconds(250)) }
    }

    @Test func clientWriteToNonReadingPeerHasWholeDeadline() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), fd = try rawListener(dir.appendingPathComponent("s"))
        defer { close(fd) }
        let start = ContinuousClock.now
        #expect(throws: StatusIngressError.timedOut) {
            try StatusIngressClient.send(message(48_000), to: path, timeout: .milliseconds(250))
        }
        #expect(start.duration(to: .now) >= .milliseconds(200))
        #expect(start.duration(to: .now) < .milliseconds(350))
    }

    @Test func closedPeerCannotRaiseSIGPIPE() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), fd = try rawListener(dir.appendingPathComponent("s"))
        defer { close(fd) }
        let closer = Task.detached {
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&item, 1, 1000) > 0 else { return false }
            let peer = accept(fd, nil, nil)
            guard peer >= 0 else { return false }
            close(peer)
            return true
        }
        #expect(throws: StatusIngressError.self) {
            try StatusIngressClient.send(message(48_000), to: path, timeout: .milliseconds(250))
        }
        #expect(await closer.value)
    }

    @Test func exactWireLimitAndFragmentedReads() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), inbox = Inbox(), value = message(30_000)
        let server = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        var encoded = try JSONEncoder().encode(value)
        encoded.append(Data(repeating: 32, count: 65_536 - encoded.count))
        for extra in [0, 1] {
            let fd = try rawConnect(path)
            var wire = encoded
            wire.append(Data(repeating: 32, count: extra))
            var offset = 0
            while offset < wire.count {
                let count = wire.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), min(1024, wire.count - offset), 0) }
                guard count > 0 else { close(fd); throw POSIXError(.EIO) }
                offset += count
            }
            _ = shutdown(fd, SHUT_WR); close(fd)
        }
        try await eventually { inbox.messages.count == 1 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(inbox.messages == [value])
    }

    @Test func slowDripDoesNotRenewReadDeadline() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), inbox = Inbox()
        let server = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        let fd = try rawConnect(path); defer { close(fd) }
        var byte: UInt8 = 32
        for _ in 0..<3 {
            _ = Darwin.send(fd, &byte, 1, 0)
            try await Task.sleep(for: .milliseconds(110))
        }
        #expect(recv(fd, &byte, 1, MSG_DONTWAIT) == 0)
        #expect(inbox.messages.isEmpty)
    }

    @Test func saturatedConnectionsRecoverAndStopIsBounded() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), inbox = Inbox(), value = message(), gateMessage = message()
        let release = DispatchSemaphore(value: 0)
        let server = StatusIngressServer(socketURL: path) { received in
            inbox.receive(received)
            if received == gateMessage {
                #expect(release.wait(timeout: .now() + 2) == .success, "Load gate was not released")
            }
        }
        try server.start(); defer { release.signal(); server.stop() }
        var peers: [Int32] = []
        defer { for fd in peers { close(fd) } }
        // FIFO admission puts these 15 silent peers beside the gated message in all 16 slots.
        for _ in 0..<15 { peers.append(try rawConnect(path)) }
        try StatusIngressClient.send(gateMessage, to: path, timeout: .milliseconds(250))
        try await eventually { inbox.messages == [gateMessage] }
        try #require(inbox.messages == [gateMessage])
        var byte: UInt8 = 0
        try #require(peers.allSatisfy {
            recv($0, &byte, 1, MSG_DONTWAIT) == -1 && (errno == EAGAIN || errno == EWOULDBLOCK)
        }, "All 15 accepted silent peers must still be live at the gate")
        let load = try pressureConnections(path)
        peers.append(contentsOf: load.peers)
        try #require(load.peers.count >= 16, "Backlog must contain at least 16 successful connections")
        try #require(!load.refusals.isEmpty, "Gate must expose backlog pressure, not scheduler luck")
        #expect(load.peers.count + load.refusals.count == 24)
        print("ingress-pressure: accepted-silent=15 queued=\(load.peers.count)")
        release.signal()
        try await Task.sleep(for: .milliseconds(350))
        // Wait for each EOF instead of sampling it: a process spawned elsewhere in the parallel run
        // can briefly hold a copy of the server's descriptor. A leaked byte still fails the recv.
        #expect(peers.allSatisfy { peer in
            var ready = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            return poll(&ready, 1, 30_000) == 1 && recv(peer, &byte, 1, MSG_DONTWAIT) == 0
        }, "Silent/saturated peers must be closed")
        print("ingress-pressure: expired-or-rejected=\(peers.count)")

        var recoveryPeers: [Int32] = []
        for _ in 0..<8 {
            let fd = try rawConnect(path)
            peers.append(fd); recoveryPeers.append(fd)
        }
        let oversized = try rawConnect(path)
        peers.append(oversized)
        var wire = try JSONEncoder().encode(message())
        wire.append(Data(repeating: 32, count: 65_537 - wire.count))
        var offset = 0
        while offset < wire.count {
            let count = wire.withUnsafeBytes {
                Darwin.send(oversized, $0.baseAddress!.advanced(by: offset), min(1024, wire.count - offset), 0)
            }
            guard count > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            offset += count
        }
        let halfClose = shutdown(oversized, SHUT_WR), halfCloseError = errno
        // Rejection can close the oversized peer before the sender half-closes.
        // Keep other socket errors visible; actual EOF for all peers is checked below.
        #expect(halfClose == 0 || halfCloseError == ENOTCONN, "Unexpected oversized-peer shutdown errno: \(halfCloseError)")
        try StatusIngressClient.send(value, to: path, timeout: .milliseconds(250))
        try await eventually { inbox.messages == [gateMessage, value] }
        #expect(recoveryPeers.allSatisfy {
            recv($0, &byte, 1, MSG_DONTWAIT) == -1 && (errno == EAGAIN || errno == EWOULDBLOCK)
        }, "Valid recovery must occur alongside eight live silent peers")
        let start = ContinuousClock.now
        server.stop()
        let stopDuration = start.duration(to: .now)
        #expect(stopDuration < .milliseconds(300))
        #expect(inbox.messages == [gateMessage, value], "Oversized input must not be delivered during recovery")
        #expect(!FileManager.default.fileExists(atPath: path.path), "Stop must finish owned endpoint cleanup")
        let eofStart = ContinuousClock.now
        let eofCount = try observeEOF(Array(peers.suffix(9)), deadline: eofStart + .seconds(1))
        let eofDuration = eofStart.duration(to: .now)
        #expect(eofCount == 9, "Every recovery peer must report actual recv EOF")
        #expect(eofDuration < .seconds(1))
        print("ingress-pressure: recovery-live-silent=8 oversized=1 delivered=2 stop=\(stopDuration) eof=\(eofCount)/9 eof-wait=\(eofDuration)")
    }

    @Test func cleanupPinsOriginalDirectory() throws {
        let dir = try directory(), moved = dir.appendingPathExtension("moved")
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: moved) }
        let path = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: path) { _ in }
        try server.start()
        try FileManager.default.moveItem(at: dir, to: moved)
        _ = try PrivateRuntimeDirectory.prepare(at: dir)
        let sentinel = Data("replacement".utf8)
        try sentinel.write(to: path)
        server.stop()
        #expect(try Data(contentsOf: path) == sentinel)
        #expect(!FileManager.default.fileExists(atPath: moved.appendingPathComponent("s").path))
    }

    @Test func socketSymlinkCollisionIsUntouchedAndPeerCredentialsFailClosed() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s")
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: dir.appendingPathComponent("missing"))
        let server = StatusIngressServer(socketURL: path) { _ in }
        #expect(throws: StatusIngressError.socketExists) { try server.start() }
        server.stop()
        var info = stat()
        #expect(lstat(path.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK)
        #expect(!IngressSocket.isOwner(-1))
        let pair = try rawListener(dir.appendingPathComponent("other"))
        defer { close(pair) }
        let client = try rawConnect(dir.appendingPathComponent("other")); defer { close(client) }
        let accepted = accept(pair, nil, nil); defer { close(accepted) }
        #expect(IngressSocket.isOwner(client))
        #expect(IngressSocket.isOwner(accepted))
    }

    @Test func refusesSymlinkedRuntimeAncestors() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let real = try PrivateRuntimeDirectory.prepare(at: dir.appendingPathComponent("real"))
        let child = try PrivateRuntimeDirectory.prepare(at: real.appendingPathComponent("child"))
        let link = dir.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(throws: StatusIngressError.unsafeDirectory) {
            try PrivateRuntimeDirectory.prepare(at: link.appendingPathComponent(child.lastPathComponent))
        }
    }

    @Test func cleanupDoesNotRemoveAnotherSocket() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s"), inbox = Inbox(), value = message()
        let first = StatusIngressServer(socketURL: path) { _ in Issue.record("Replaced socket delivered") }
        try first.start()
        try FileManager.default.removeItem(at: path)
        let second = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try second.start(); defer { second.stop() }
        first.stop()
        try StatusIngressClient.send(value, to: path, timeout: .milliseconds(250))
        try await eventually { inbox.messages == [value] }
    }

    @Test func releasingServerStopsItsWorker() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s")
        var server: StatusIngressServer? = StatusIngressServer(socketURL: path) { _ in }
        try server?.start()
        let fd = try rawConnect(path); defer { close(fd) }
        server = nil
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }

    @Test func socketPathCapacityUsesUTF8AndReservesNULTerminator() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let exact = dir.appendingPathComponent(String(repeating: "x", count: 103 - dir.path.utf8.count - 1))
        let server = StatusIngressServer(socketURL: exact) { _ in }
        try server.start(); defer { server.stop() }
        let over = URL(fileURLWithPath: exact.path + "x")
        #expect(throws: StatusIngressError.socketPathTooLong) { try StatusIngressServer(socketURL: over) { _ in }.start() }
        let unicode = dir.appendingPathComponent(String(repeating: "😀", count: 30))
        #expect(throws: StatusIngressError.socketPathTooLong) { try StatusIngressServer(socketURL: unicode) { _ in }.start() }
    }
}
#else
@Suite struct StatusIngressTests {
    @Test func unsupportedPlatformIsExplicit() {
        let url = URL(fileURLWithPath: "/tmp/muxhaven-unsupported")
        #expect(throws: StatusIngressError.unsupportedPlatform) { try PrivateRuntimeDirectory.prepare(at: url) }
        #expect(throws: StatusIngressError.unsupportedPlatform) { try StatusIngressServer(socketURL: url) { _ in }.start() }
        #expect(throws: StatusIngressError.unsupportedPlatform) {
            try StatusIngressClient.send(StatusIngressMessage(terminalID: TerminalSessionID(), source: .codex, payload: Data()),
                                         to: url, timeout: .milliseconds(250))
        }
    }
}
#endif
