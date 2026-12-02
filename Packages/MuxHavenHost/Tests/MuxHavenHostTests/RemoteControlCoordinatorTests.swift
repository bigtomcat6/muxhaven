#if os(macOS)
import Foundation
import Darwin
import Synchronization
import SwiftTerm
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.serialized, .timeLimit(.minutes(1)))
struct RemoteControlCoordinatorTests {
    @Test func sharingDefaultsOffAndViewerNeverWritesFocusesOrResizes() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        let remoteAttachment = UUID()
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.register(
                peer: fixture.remote, terminalID: fixture.target.terminalID,
                attachmentID: remoteAttachment, target: fixture.target)
        }

        try await fixture.enableSharing()
        #expect(try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: remoteAttachment, target: fixture.target) == false)
        for event in [RemoteInputEvent.input(Data([120])), .focus(true),
                      .resize(try TerminalGrid(columns: 90, rows: 30))] {
            await #expect(throws: RemoteControlAccessError.self) {
                try await fixture.coordinator.localEvent(
                    peer: fixture.remote, terminalID: fixture.target.terminalID,
                    attachmentID: remoteAttachment, event: event)
            }
        }
        #expect(fixture.target.inputs.isEmpty)
        #expect(fixture.target.focused == nil)
        #expect(fixture.target.grid == nil)
    }

    @Test func approvalBindsAuthenticatedPeerExactAttachmentAndSequence() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let remoteAttachment = UUID()
        #expect(try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: remoteAttachment, target: fixture.target) == false)

        let request = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: remoteAttachment, requestEnvelopeID: UUID())
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.requestControl(
                peer: fixture.remote, attachmentID: remoteAttachment, requestEnvelopeID: UUID())
        }
        let status = try await fixture.coordinator.status(owner: fixture.owner)
        #expect(status.pendingControl.count == 1)
        #expect(status.pendingControl.first?.request == request)
        #expect(status.pendingControl.first?.currentController == nil)

        let grant = try await fixture.coordinator.approve(
            requestID: request.id, owner: fixture.owner)
        #expect(grant.deviceID == fixture.remote.deviceID)
        #expect(grant.connectionID == fixture.remote.connectionID)
        #expect(grant.generation == fixture.host.generation)
        #expect(grant.session.hostID == fixture.host.hostID)
        #expect(grant.session.terminalID == fixture.target.terminalID)
        #expect(grant.attachmentID == remoteAttachment)
        #expect(grant.permissions == [.input, .focus, .resize])
        #expect(grant.nextInputSequence == 1)

        #expect(try await fixture.coordinator.submit(
            peer: fixture.remote, grant: grant, sequence: 1,
            event: .input(Data([65]))) == 1)
        #expect(fixture.target.inputs == [[65]])
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.submit(
                peer: fixture.remote, grant: grant, sequence: 1,
                event: .input(Data([66])))
        }
        #expect(fixture.target.inputs == [[65]])

        let forged = ControlGrant(
            deviceID: grant.deviceID, connectionID: grant.connectionID,
            generation: grant.generation, session: grant.session,
            attachmentID: UUID(), epoch: grant.epoch,
            permissions: .all, nextInputSequence: 1)
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.submit(
                peer: fixture.remote, grant: forged, sequence: 2,
                event: .focus(true))
        }
        #expect(fixture.target.focused == nil)

        await fixture.coordinator.detach(peer: fixture.remote,
                                         attachmentID: remoteAttachment)
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.approve(
                requestID: request.id, owner: fixture.owner)
        }
        #expect(fixture.target.detached.contains(remoteAttachment))
        #expect(fixture.target.live)
    }

    @Test func approvalEventCarriesTheEnvelopeCapturedWithThePendingRequest() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let attachment = UUID()
        _ = try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: attachment, target: fixture.target)
        let stream = await fixture.coordinator.changes()
        var changes = stream.makeAsyncIterator()
        let envelope = UUID()
        let request = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: envelope)
        // Approve before draining the change stream: the pending record itself must
        // already hold the peer envelope, not a value captured after publication.
        let grant = try await fixture.coordinator.approve(
            requestID: request.id, owner: fixture.owner)
        var observed: HostAccessCoordinator.ControlChange?
        while let change = await changes.next() {
            if change.grant == grant {
                observed = change
                break
            }
        }
        #expect(observed?.requestEnvelopeID == envelope)
        #expect(observed?.requestEnvelopeID != request.id)
    }

    /// A denial or expiry answers the same peer envelope captured with the pending request.
    /// The client can then retire only that consent request instead of the whole connection.
    @Test func denialAndExpiryEventsCarryTheEnvelopeCapturedWithThePendingRequest() async throws {
        let clock = ControlClock()
        let fixture = try await ControlFixture.make(now: { clock.now })
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let attachment = UUID()
        _ = try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: attachment, target: fixture.target)
        let stream = await fixture.coordinator.changes()
        var changes = stream.makeAsyncIterator()

        let deniedEnvelope = UUID()
        let denied = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: deniedEnvelope)
        try await fixture.coordinator.deny(requestID: denied.id, owner: fixture.owner)
        var observed: HostAccessCoordinator.ControlChange?
        while let change = await changes.next() {
            if change.requestID == denied.id { observed = change; break }
        }
        #expect(observed?.requestEnvelopeID == deniedEnvelope)
        #expect(observed?.requestID != deniedEnvelope)
        #expect(observed?.failure == .accessDenied)
        #expect(observed?.grant == nil)

        let expiredEnvelope = UUID()
        let expiring = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: expiredEnvelope)
        clock.advance(.seconds(RemoteProtocolLimits.controlRequestLifetime))
        #expect(try await fixture.coordinator.status(owner: fixture.owner)
            .pendingControl.isEmpty)
        observed = nil
        while let change = await changes.next() {
            if change.requestID == expiring.id { observed = change; break }
        }
        #expect(observed?.requestEnvelopeID == expiredEnvelope)
        #expect(observed?.requestEnvelopeID != expiring.id)
        #expect(observed?.failure == .timeout)
    }

    /// A second approved ask for the attachment that already controls mints a fresh epoch
    /// through the same admission barrier. Only the exact superseded grant's release is a
    /// no-op; it cannot touch the current controller or admit input.
    @Test func reapprovalOfAControllingAttachmentMintsANewEpochAndIgnoresTheOldRelease() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let attachment = UUID()
        _ = try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: attachment, target: fixture.target)

        let firstEnvelope = UUID()
        let first = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: firstEnvelope)
        let firstGrant = try await fixture.coordinator.approve(
            requestID: first.id, owner: fixture.owner)

        let stream = await fixture.coordinator.changes()
        var changes = stream.makeAsyncIterator()
        let secondEnvelope = UUID()
        let second = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: secondEnvelope)
        let secondGrant = try await fixture.coordinator.approve(
            requestID: second.id, owner: fixture.owner)

        #expect(secondGrant.epoch != firstGrant.epoch)
        #expect(secondGrant.deviceID == firstGrant.deviceID)
        #expect(secondGrant.connectionID == firstGrant.connectionID)
        #expect(secondGrant.generation == firstGrant.generation)
        #expect(secondGrant.session == firstGrant.session)
        #expect(secondGrant.attachmentID == attachment)
        #expect(secondGrant.nextInputSequence == 1)
        #expect(fixture.target.controlEpochs == [firstGrant.epoch, secondGrant.epoch])

        var echoed: HostAccessCoordinator.ControlChange?
        while let change = await changes.next() {
            if change.grant == secondGrant { echoed = change; break }
        }
        #expect(echoed?.requestEnvelopeID == secondEnvelope)
        #expect(echoed?.requestEnvelopeID != firstEnvelope)

        try await fixture.coordinator.release(peer: fixture.remote, grant: firstGrant)
        let unknown = ControlGrant(
            deviceID: firstGrant.deviceID, connectionID: firstGrant.connectionID,
            generation: firstGrant.generation, session: firstGrant.session,
            attachmentID: firstGrant.attachmentID, epoch: firstGrant.epoch,
            permissions: firstGrant.permissions, nextInputSequence: 2)
        await #expect(throws: RemoteControlAccessError.stale) {
            try await fixture.coordinator.release(peer: fixture.remote, grant: unknown)
        }
        #expect(await fixture.coordinator.isControlling(
            peer: fixture.remote, attachmentID: attachment))
        let status = try await fixture.coordinator.status(owner: fixture.owner)
        #expect(status.activeControllers.map(\.identity.epoch) == [secondGrant.epoch])
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.submit(
                peer: fixture.remote, grant: firstGrant, sequence: 1,
                event: .input(Data([66])))
        }
        #expect(try await fixture.coordinator.submit(
            peer: fixture.remote, grant: secondGrant, sequence: 1,
            event: .input(Data([65]))) == 1)
        #expect(fixture.target.inputs == [[65]])

        for _ in 0..<8 {
            let request = try await fixture.coordinator.requestControl(
                peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: UUID())
            _ = try await fixture.coordinator.approve(requestID: request.id, owner: fixture.owner)
        }
        try await fixture.coordinator.release(peer: fixture.remote, grant: secondGrant)
        await #expect(throws: RemoteControlAccessError.stale) {
            try await fixture.coordinator.release(peer: fixture.remote, grant: firstGrant)
        }
    }

    @Test func sameTerminalIDOnANewOwnerGenerationCannotInheritControl() async throws {
        let old = try await ControlFixture.make()
        defer { old.finish() }
        try await old.enableSharing()
        let oldAttachment = UUID()
        _ = try await old.coordinator.register(
            peer: old.remote, terminalID: old.target.terminalID,
            attachmentID: oldAttachment, target: old.target)
        let request = try await old.coordinator.requestControl(
            peer: old.remote, attachmentID: oldAttachment, requestEnvelopeID: UUID())
        let oldGrant = try await old.coordinator.approve(
            requestID: request.id, owner: old.owner)

        let successor = try await ControlFixture.make(
            hostID: old.host.hostID,
            terminalID: old.target.terminalID)
        defer { successor.finish() }
        try await successor.enableSharing()
        let newAttachment = UUID()
        _ = try await successor.coordinator.register(
            peer: successor.remote, terminalID: successor.target.terminalID,
            attachmentID: newAttachment, target: successor.target)

        // A retained/new generation that reuses the terminal UUID starts with
        // no controller and rejects the old grant even though the ID matches.
        let status = try await successor.coordinator.status(owner: successor.owner)
        #expect(status.activeControllers.isEmpty)
        #expect(status.owner.generation != oldGrant.generation)
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await successor.coordinator.submit(
                peer: successor.remote, grant: oldGrant, sequence: 1,
                event: .input(Data([65])))
        }
        #expect(successor.target.inputs.isEmpty)

        let forgedRequest = ControlRequest(
            id: UUID(), deviceID: oldGrant.deviceID,
            connectionID: oldGrant.connectionID, generation: oldGrant.generation,
            session: RemoteSessionReference(hostID: oldGrant.session.hostID,
                                            terminalID: oldGrant.session.terminalID),
            attachmentID: oldAttachment)
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await successor.coordinator.approve(
                requestID: forgedRequest.id, owner: successor.owner)
        }
    }

    /// A presentation-lifetime cut preserves the exact current controller, grant epoch and
    /// monotone sequence while fencing that terminal's input lane. It never revokes the grant,
    /// never cuts another peer's lane and never resumes work after reclaim.
    @Test func cutInputLanePreservesGrantAndDiscardsQueuedPredecessorWork() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let remoteAttachment = UUID()
        #expect(try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: remoteAttachment, target: fixture.target) == false)

        let request = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: remoteAttachment, requestEnvelopeID: UUID())
        let grant = try await fixture.coordinator.approve(requestID: request.id,
                                                          owner: fixture.owner)

        // An unknown attachment cannot cut another lane.
        try await fixture.coordinator.cutInputLane(peer: fixture.remote,
                                                   attachmentID: UUID())
        #expect(fixture.target.cutEpochs.isEmpty)

        try await fixture.coordinator.cutInputLane(peer: fixture.remote,
                                                   attachmentID: remoteAttachment)
        #expect(fixture.target.cutEpochs == [grant.epoch])
        let status = try await fixture.coordinator.status(owner: fixture.owner)
        #expect(status.activeControllers.map(\.identity.epoch) == [grant.epoch])
        // The preserved grant continues one monotone sequence after the cut.
        _ = try await fixture.coordinator.submit(peer: fixture.remote, grant: grant,
                                                 sequence: 1,
                                                 event: .input(Data([76])))
        #expect(fixture.target.inputs == [[76]])

        // After reclaim, the same peer can no longer cut this terminal's lane.
        try await fixture.coordinator.reclaim(terminalID: fixture.target.terminalID,
                                              owner: fixture.owner)
        try await fixture.coordinator.cutInputLane(peer: fixture.remote,
                                                   attachmentID: remoteAttachment)
        #expect(fixture.target.cutEpochs == [grant.epoch])
    }

    /// A cut advances the attachment-local input-lane ticket. A submission that was validated
    /// against the predecessor lane carries the older ticket, so it fails closed even though
    /// its grant, epoch and sequence still match; no predecessor effect can be admitted into
    /// the successor. The exact current ticket keeps the same grant and one monotone sequence,
    /// and callers without a continuity fence still pass none.
    @Test func predecessorLaneTicketFailsClosedAfterACut() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let attachment = UUID()
        _ = try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: attachment, target: fixture.target)
        let request = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: UUID())
        let grant = try await fixture.coordinator.approve(requestID: request.id,
                                                          owner: fixture.owner)

        // A lane this peer does not control is never cut, and the caller gets no ticket it
        // could present as a successor binding.
        #expect(try await fixture.coordinator.cutInputLane(
            peer: fixture.remote, attachmentID: UUID()) == nil)
        // The controlled lane advances exactly one ticket per successful cut.
        #expect(try await fixture.coordinator.cutInputLane(
            peer: fixture.remote, attachmentID: attachment) == 1)
        #expect(fixture.target.cutEpochs == [grant.epoch])

        await #expect(throws: RemoteControlAccessError.stale) {
            _ = try await fixture.coordinator.submit(
                peer: fixture.remote, grant: grant, sequence: 1,
                event: .input(Data([65])), laneGeneration: 0)
        }
        #expect(fixture.target.inputs.isEmpty)
        // A rejected ticket never consumed the monotone sequence.
        #expect(try await fixture.coordinator.submit(
            peer: fixture.remote, grant: grant, sequence: 1,
            event: .input(Data([65])), laneGeneration: 1) == 1)
        #expect(fixture.target.inputs == [[65]])
        // The unfenced caller path is unchanged: no ticket, next monotone sequence.
        #expect(try await fixture.coordinator.submit(
            peer: fixture.remote, grant: grant, sequence: 2,
            event: .input(Data([66]))) == 2)
        #expect(fixture.target.inputs == [[65], [66]])
    }

    @Test func pendingApprovalExpiresOnTheOwnerMonotonicClock() async throws {
        let clock = ControlClock()
        let fixture = try await ControlFixture.make(now: { clock.now })
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let attachment = UUID()
        _ = try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: attachment, target: fixture.target)
        let request = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: UUID())
        #expect(try await fixture.coordinator.status(owner: fixture.owner)
            .pendingControl.count == 1)

        clock.advance(.seconds(RemoteProtocolLimits.controlRequestLifetime))
        #expect(try await fixture.coordinator.status(owner: fixture.owner)
            .pendingControl.isEmpty)
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.approve(
                requestID: request.id, owner: fixture.owner)
        }
    }

    @Test func localReclaimRestoresTheSingleControllerAndRejectsRemoteInput() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        let localAttachment = UUID()
        #expect(try await fixture.coordinator.register(
            peer: fixture.local.peer, terminalID: fixture.target.terminalID,
            attachmentID: localAttachment, target: fixture.target) == true)
        try await fixture.enableSharing()
        let remoteAttachment = UUID()
        #expect(try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: remoteAttachment, target: fixture.target) == false)

        let request = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: remoteAttachment, requestEnvelopeID: UUID())
        let status = try await fixture.coordinator.status(owner: fixture.owner)
        #expect(status.pendingControl.first?.currentController?.deviceID == nil)
        #expect(status.pendingControl.first?.currentController?.attachmentID == localAttachment)

        let grant = try await fixture.coordinator.approve(
            requestID: request.id, owner: fixture.owner)
        await #expect(throws: RemoteControlAccessError.self) {
            try await fixture.coordinator.localEvent(
                peer: fixture.local.peer, terminalID: fixture.target.terminalID,
                attachmentID: localAttachment, event: .input(Data([76])))
        }
        #expect(fixture.target.focused == false)

        try await fixture.coordinator.reclaim(terminalID: fixture.target.terminalID,
                                             owner: fixture.owner)
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.submit(
                peer: fixture.remote, grant: grant, sequence: 1,
                event: .input(Data([82])))
        }
        try await fixture.coordinator.localEvent(
            peer: fixture.local.peer, terminalID: fixture.target.terminalID,
            attachmentID: localAttachment, event: .input(Data([76])))
        #expect(fixture.target.inputs == [[76]])
    }

    @Test func reclaimDiscardsQueuedControlInputWithoutStoppingThePTY() async throws {
        let writer = BlockingWriter()
        let terminal = try HostedTerminal(
            spec: TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: "/tmp",
                                     title: "control queue fixture", harness: .shell),
            write: { bytes, completion in writer.send(bytes, completion: completion) })
        let attachment = terminal.attach()
        while terminal.snapshot().process != .running { await Task.yield() }
        let local = try LocalPeerFixture()
        let owner = try local.peer.localOwner()
        let coordinator = HostAccessCoordinator(owner: HostReference(
            hostID: UUID(), generation: UUID()))
        #expect(try await coordinator.register(
            peer: local.peer, terminalID: attachment.terminalID,
            attachmentID: attachment.id, target: terminal) == true)
        try await coordinator.configureSharing(enabled: true, owner: owner)

        let deviceID = try DeviceID(spkiSHA256: Data(repeating: 8, count: 32))
        let remote = ControlTrust([deviceID]).peer(deviceID, coordinator: coordinator)
        let remotePTYAttachment = terminal.attach()
        let remoteAttachment = remotePTYAttachment.id
        #expect(try await coordinator.register(
            peer: remote, terminalID: attachment.terminalID,
            attachmentID: remoteAttachment, target: terminal) == false)
        let request = try await coordinator.requestControl(
            peer: remote, attachmentID: remoteAttachment, requestEnvelopeID: UUID())
        let grant = try await coordinator.approve(
            requestID: request.id, owner: owner)

        // An already submitted ordinary local write blocks the outbox. A
        // remote control write queued behind it must be discarded on reclaim,
        // while the active write and the PTY survive.
        let direct = Task { try await terminal.sendInput([76]) }
        while writer.writes.isEmpty { await Task.yield() }
        _ = try await coordinator.submit(peer: remote, grant: grant, sequence: 1,
                                         event: .input(Data([65])))
        try await Task.sleep(for: .milliseconds(20))
        try await coordinator.reclaim(terminalID: attachment.terminalID, owner: owner)
        writer.complete()
        try await direct.value
        #expect(writer.writes == [[76]])
        #expect(terminal.snapshot().process == .running)
        withExtendedLifetime(remotePTYAttachment) {}
        try? terminal.terminate()
        await coordinator.disconnect(peer: remote)
        await coordinator.disconnect(peer: local.peer)
        local.finish()
    }

    @Test func cutInputLaneDiscardsQueuedInputAndPreservesTheSameGrant() async throws {
        let writer = BlockingWriter()
        let terminal = try HostedTerminal(
            spec: TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: "/tmp",
                                     title: "continuity cut fixture", harness: .shell),
            write: { bytes, completion in writer.send(bytes, completion: completion) })
        let attachment = terminal.attach()
        while terminal.snapshot().process != .running { await Task.yield() }
        let local = try LocalPeerFixture()
        let owner = try local.peer.localOwner()
        let coordinator = HostAccessCoordinator(owner: HostReference(
            hostID: UUID(), generation: UUID()))
        #expect(try await coordinator.register(
            peer: local.peer, terminalID: attachment.terminalID,
            attachmentID: attachment.id, target: terminal) == true)
        try await coordinator.configureSharing(enabled: true, owner: owner)

        let deviceID = try DeviceID(spkiSHA256: Data(repeating: 9, count: 32))
        let remote = ControlTrust([deviceID]).peer(deviceID, coordinator: coordinator)
        let remotePTYAttachment = terminal.attach()
        let remoteAttachment = remotePTYAttachment.id
        #expect(try await coordinator.register(
            peer: remote, terminalID: attachment.terminalID,
            attachmentID: remoteAttachment, target: terminal) == false)
        let request = try await coordinator.requestControl(
            peer: remote, attachmentID: remoteAttachment, requestEnvelopeID: UUID())
        let grant = try await coordinator.approve(requestID: request.id, owner: owner)
        let epoch = try #require(await coordinator.controlEpoch(
            peer: remote, terminalID: attachment.terminalID, attachmentID: remoteAttachment))

        // An active ordinary write blocks the outbox. Remote input admitted behind it is still
        // queued for the kernel when the presentation cut arrives, so the cut must discard it
        // without revoking the grant, disturbing focus or touching the active write.
        let direct = Task { try await terminal.sendInput([76]) }
        while writer.writes.isEmpty { await Task.yield() }
        _ = try await coordinator.submit(peer: remote, grant: grant, sequence: 1,
                                         event: .input(Data([65])))
        try await coordinator.cutInputLane(peer: remote, attachmentID: remoteAttachment)
        #expect(await coordinator.controlEpoch(
            peer: remote, terminalID: attachment.terminalID,
            attachmentID: remoteAttachment) == epoch)
        #expect(terminal.controlIsCurrentForTesting(epoch: epoch,
                                                    attachment: remoteAttachment))
        writer.complete()
        try await direct.value
        #expect(writer.writes == [[76]])
        #expect(terminal.snapshot().process == .running)

        // The preserved grant resumes at its exact next sequence.
        _ = try await coordinator.submit(peer: remote, grant: grant, sequence: 2,
                                         event: .input(Data([66])))
        #expect(writer.writes == [[76], [66]])
        withExtendedLifetime(remotePTYAttachment) {}
        try? terminal.terminate()
        await coordinator.disconnect(peer: remote)
        await coordinator.disconnect(peer: local.peer)
        local.finish()
    }

    @Test func disconnectRevokesGrantsButPreservesTheTerminal() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let attachment = UUID()
        _ = try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: attachment, target: fixture.target)
        let request = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: UUID())
        let grant = try await fixture.coordinator.approve(
            requestID: request.id, owner: fixture.owner)

        await fixture.coordinator.disconnect(peer: fixture.remote)
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.submit(
                peer: fixture.remote, grant: grant, sequence: 1,
                event: .input(Data([65])))
        }
        #expect(fixture.target.live)
        #expect(fixture.target.detached.contains(attachment))
        #expect(try await fixture.coordinator.status(owner: fixture.owner)
            .activeControllers.isEmpty)
    }

    @Test func controlInputObeysTheReviewedContextPublicationFence() async throws {
        let writer = BlockingWriter()
        let terminal = try HostedTerminal(
            spec: TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: "/tmp",
                                     title: "control fence fixture", harness: .shell),
            write: { bytes, completion in writer.send(bytes, completion: completion) })
        let attachment = terminal.attach()
        let local = try LocalPeerFixture()
        let peer = local.peer
        let coordinator = HostAccessCoordinator(owner: HostReference(
            hostID: UUID(), generation: UUID()))

        // Every wait is bounded and every spawned child/write is released on
        // both the success and failure paths; a failed assertion cannot leave a
        // blocked PTY writer or a live fixture process behind.
        func cleanup() async {
            writer.complete()
            try? terminal.terminate()
            let deadline = ContinuousClock.now + .seconds(5)
            while !terminal.liveSourceEndState().processEndObserved,
                  ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            await coordinator.disconnect(peer: peer)
            local.finish()
        }

        do {
            try await waitUntil("the fixture terminal to run") {
                terminal.snapshot().process == .running
            }
            #expect(try await coordinator.register(
                peer: peer, terminalID: attachment.terminalID,
                attachmentID: attachment.id, target: terminal) == true)

            // Admission fence: an already-open publication rejects warm local
            // input before any byte reaches the writer.
            var live = terminal.liveSourceEndState()
            let admissionIdentity = HostSourceEndAdmission.Identity(
                operationID: UUID(), recordID: SessionRecordID(),
                terminalID: live.session.id, hostID: UUID(), generation: UUID(),
                contextRevision: 1)
            _ = try terminal.beginContextPublication(
                admissionIdentity, expectedStamp: live.stamp)
            await #expect(throws: SourceEndAdmissionFailure.self) {
                try await coordinator.localEvent(
                    peer: peer, terminalID: attachment.terminalID,
                    attachmentID: attachment.id, event: .input(Data([67])))
            }
            #expect(writer.writes.isEmpty)
            terminal.finishContextPublication(admissionIdentity)

            // Dequeue fence: input admitted before a publication opens must fail
            // closed when that publication cancels the queued write.
            try await coordinator.takeControl(
                peer: peer, terminalID: attachment.terminalID,
                attachmentID: attachment.id)
            let epoch = try #require(await coordinator.controlEpoch(
                peer: peer, terminalID: attachment.terminalID,
                attachmentID: attachment.id))
            live = terminal.liveSourceEndState()
            let queuedIdentity = HostSourceEndAdmission.Identity(
                operationID: UUID(), recordID: SessionRecordID(),
                terminalID: live.session.id, hostID: UUID(), generation: UUID(),
                contextRevision: 1)
            let active = Task {
                try await coordinator.localEvent(
                    peer: peer, terminalID: attachment.terminalID,
                    attachmentID: attachment.id, event: .input(Data([65])))
            }
            try await waitUntil("the active local write to block") {
                writer.writes == [[65]]
            }
            let queued = Mutex<ControlQueueOutcome>(.pending)
            try terminal.admitControlInput(
                epoch: epoch, attachment: attachment.id,
                event: .input(Data([66]))) { result in
                let outcome: ControlQueueOutcome
                switch result {
                case .success: outcome = .success
                case .failure(let error):
                    outcome = error is SourceEndAdmissionFailure
                        ? .staleReview : .otherFailure
                }
                queued.withLock { $0 = outcome }
            }
            let grid = try TerminalGrid(columns: 90, rows: 30)
            let presentation = Mutex<[(RemoteInputEvent, Bool)]>([])
            let focus = RemoteInputEvent.focus(true)
            let resize = RemoteInputEvent.resize(grid)
            for event in [focus, resize] {
                try terminal.admitControlInput(epoch: epoch, attachment: attachment.id,
                                               event: event) { result in
                    presentation.withLock { $0.append((event, (try? result.get()) != nil)) }
                }
            }
            _ = try terminal.beginContextPublication(
                queuedIdentity, expectedStamp: live.stamp)
            try await waitUntil("the queued input to fail closed") {
                queued.withLock { $0 } != .pending
            }
            #expect(queued.withLock { $0 } == .staleReview)
            #expect(presentation.withLock { $0.isEmpty })
            writer.complete()
            try await active.value
            try await waitUntil("focus and resize to finish during publication") {
                presentation.withLock { $0.count == 2 }
            }
            #expect(presentation.withLock { $0.map(\.0) } == [focus, resize])
            #expect(presentation.withLock { $0.map(\.1) } == [true, true])
            #expect(await coordinator.controlEpoch(peer: peer, terminalID: attachment.terminalID,
                                                   attachmentID: attachment.id) == epoch)
            #expect(writer.writes == [[65]])
            terminal.finishContextPublication(queuedIdentity)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test func permissionVerdictCommitRequiresTheExactCurrentControlEpoch() async throws {
        let terminal = try HostedTerminal(
            spec: TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: "/tmp",
                                     title: "permission epoch fixture", harness: .shell))
        func cleanup() async {
            try? terminal.terminate()
            let deadline = ContinuousClock.now + .seconds(5)
            while !terminal.liveSourceEndState().processEndObserved,
                  ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        do {
            try await waitUntil("the permission epoch terminal to run") {
                terminal.snapshot().process == .running
            }
            let attachment = terminal.attach()
            let first = UUID(), second = UUID()
            terminal.controlInputBarrier(epoch: first, attachment: attachment.id,
                                         bounded: true)
            #expect(terminal.controlIsCurrentForTesting(
                epoch: first, attachment: attachment.id))
            #expect(!terminal.controlIsCurrentForTesting(
                epoch: second, attachment: attachment.id))

            // A reclaim plus re-grant of the same attachment creates a new epoch;
            // the old watch's verdict must not commit against the new grant.
            terminal.controlInputBarrier(epoch: second, attachment: attachment.id,
                                         bounded: true)
            #expect(!terminal.controlIsCurrentForTesting(
                epoch: first, attachment: attachment.id))
            #expect(terminal.controlIsCurrentForTesting(
                epoch: second, attachment: attachment.id))
            terminal.detach(attachment.id)
            #expect(!terminal.controlIsCurrentForTesting(
                epoch: second, attachment: attachment.id))
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test func statusDoesNotPruneANativeConversationController() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        // A native conversation attachment has no PTY target. Its own detach
        // lifecycle removes it; a read-only status query must not clear it.
        let attachment = UUID()
        #expect(try await fixture.coordinator.register(
            peer: fixture.local.peer, terminalID: fixture.target.terminalID,
            attachmentID: attachment, target: nil) == true)
        _ = try await fixture.coordinator.status(owner: fixture.owner)
        _ = try await fixture.coordinator.status(owner: fixture.owner)
        #expect(fixture.target.detached.isEmpty)
        #expect(await fixture.coordinator.controllingAttachment(
            peer: fixture.local.peer, terminalID: fixture.target.terminalID) == attachment)
    }

    @Test func statusStillPrunesAnEndedRemotePTYAttachment() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let attachment = UUID()
        #expect(try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: attachment, target: fixture.target) == false)
        fixture.target.markEnded()
        _ = try await fixture.coordinator.status(owner: fixture.owner)
        #expect(fixture.target.detached == [attachment])
        #expect(await fixture.coordinator.controllingAttachment(
            peer: fixture.remote, terminalID: fixture.target.terminalID) == nil)
    }

    @Test func disconnectLeavesAnotherPeersPendingApprovalOnTheSameTerminal() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let coordinator = fixture.coordinator
        let terminalID = fixture.target.terminalID
        let retiring = UUID()
        _ = try await coordinator.register(peer: fixture.remote, terminalID: terminalID,
                                           attachmentID: retiring, target: fixture.target)
        let first = try await coordinator.requestControl(
            peer: fixture.remote, attachmentID: retiring, requestEnvelopeID: UUID())
        _ = try await coordinator.approve(requestID: first.id, owner: fixture.owner)

        let device = try DeviceID(spkiSHA256: Data(repeating: 9, count: 32))
        let waiting = ControlTrust([device]).peer(device, coordinator: coordinator)
        let attachment = UUID()
        _ = try await coordinator.register(peer: waiting, terminalID: terminalID,
                                           attachmentID: attachment, target: fixture.target)
        let second = try await coordinator.requestControl(
            peer: waiting, attachmentID: attachment, requestEnvelopeID: UUID())

        await coordinator.disconnect(peer: fixture.remote)
        let status = try await coordinator.status(owner: fixture.owner)
        #expect(status.activeControllers.isEmpty)
        #expect(status.pendingControl.map(\.request) == [second])
        #expect(fixture.target.detached == [retiring])
        let grant = try await coordinator.approve(requestID: second.id, owner: fixture.owner)
        #expect(grant.attachmentID == attachment)
    }

    @Test func generationLossAndSharingDisableStopServingImmediately() async throws {
        let fixture = try await ControlFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let attachment = UUID()
        _ = try await fixture.coordinator.register(
            peer: fixture.remote, terminalID: fixture.target.terminalID,
            attachmentID: attachment, target: fixture.target)
        let request = try await fixture.coordinator.requestControl(
            peer: fixture.remote, attachmentID: attachment, requestEnvelopeID: UUID())
        let grant = try await fixture.coordinator.approve(
            requestID: request.id, owner: fixture.owner)

        try await fixture.coordinator.configureSharing(
            enabled: false, owner: fixture.owner)
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.submit(
                peer: fixture.remote, grant: grant, sequence: 1,
                event: .input(Data([65])))
        }
        let disabled = try await fixture.coordinator.status(owner: fixture.owner)
        #expect(!disabled.sharingEnabled)
        #expect(disabled.activeControllers.isEmpty)

        await fixture.coordinator.invalidateGeneration()
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.status(owner: fixture.owner)
        }
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await fixture.coordinator.submit(
                peer: fixture.remote, grant: grant, sequence: 1,
                event: .input(Data([65])))
        }
        #expect(fixture.target.live)
    }
}

private enum ControlQueueOutcome: Sendable, Equatable {
    case pending, success, staleReview, otherFailure
}

private func waitUntil(_ description: String, timeout: Duration = .seconds(5),
                       _ condition: @escaping () async -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out waiting for \(description)")
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private final class ControlTarget: RemoteControlTerminal, @unchecked Sendable {
    struct State {
        var live = true
        var inputs: [[UInt8]] = []
        var focused: Bool?
        var grid: (columns: Int, rows: Int)?
        var detached: [UUID] = []
        var controlAttachment: UUID?
        var controlEpochs: [UUID] = []
        var cutEpochs: [UUID] = []
    }
    let terminalID: TerminalSessionID
    private let state = Mutex(State())

    init(terminalID: TerminalSessionID = TerminalSessionID()) {
        self.terminalID = terminalID
    }
    var live: Bool { state.withLock { $0.live } }
    func markEnded() { state.withLock { $0.live = false } }
    var inputs: [[UInt8]] { state.withLock { $0.inputs } }
    var focused: Bool? { state.withLock { $0.focused } }
    var grid: (columns: Int, rows: Int)? { state.withLock { $0.grid } }
    var detached: [UUID] { state.withLock { $0.detached } }
    var controlEpochs: [UUID] { state.withLock { $0.controlEpochs } }
    var cutEpochs: [UUID] { state.withLock { $0.cutEpochs } }
    var isLive: Bool { live }

    func detach(_ id: UUID) { state.withLock { $0.detached.append(id) } }
    func controlInputBarrier(epoch: UUID?, attachment: UUID?, bounded: Bool,
                             remoteAdmission: RemoteEffectAdmission?) {
        state.withLock {
            if $0.controlAttachment != nil, attachment == nil { $0.focused = false }
            $0.controlAttachment = attachment
            if let epoch { $0.controlEpochs.append(epoch) }
        }
    }
    func admitControlInput(epoch: UUID, attachment: UUID, event: RemoteInputEvent,
                           completion: (@Sendable (Result<Void, any Error>) -> Void)?) throws {
        switch event {
        case .input(let bytes): state.withLock { $0.inputs.append(Array(bytes)) }
        case .focus(let focused): state.withLock { $0.focused = focused }
        case .resize(let grid):
            state.withLock { $0.grid = (grid.columns, grid.rows) }
        }
        completion?(.success(()))
    }

    func cutControlInput(epoch: UUID, attachment: UUID,
                         remoteAdmission: RemoteEffectAdmission?) {
        state.withLock {
            guard $0.controlAttachment == attachment else { return }
            $0.cutEpochs.append(epoch)
        }
    }
}

/// Only the external kernel-write submission/completion is controlled. The
/// production write queue, control barrier and PTY lifetime remain real.
private final class BlockingWriter: @unchecked Sendable {
    struct State {
        var writes: [[UInt8]] = []
        var completion: (@Sendable (Result<Int, LocalProcessError>) -> Void)?
        var count = 0
        var blocked = true
    }
    private let state = Mutex(State())
    var writes: [[UInt8]] { state.withLock { $0.writes } }
    func send(_ bytes: [UInt8],
              completion: @escaping @Sendable (Result<Int, LocalProcessError>) -> Void) {
        let blocked = state.withLock {
            $0.writes.append(bytes)
            guard $0.blocked else { return false }
            $0.completion = completion
            $0.count = bytes.count
            return true
        }
        if !blocked { completion(.success(bytes.count)) }
    }
    func complete() {
        let pending = state.withLock { state -> (completion: (@Sendable (Result<Int, LocalProcessError>) -> Void)?, count: Int) in
            state.blocked = false
            let result = (state.completion, state.count)
            state.completion = nil
            return result
        }
        pending.completion?(.success(pending.count))
    }
}

private final class ControlClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
}

private final class ControlTrust: TLSCurrentTrust, Sendable {
    private let ids: Mutex<Set<DeviceID>>
    init(_ ids: Set<DeviceID>) { self.ids = Mutex(ids) }
    func isCurrentlyTrusted(_ deviceID: DeviceID) throws -> Bool {
        ids.withLock { $0.contains(deviceID) }
    }

    func peer(_ deviceID: DeviceID, coordinator: HostAccessCoordinator) -> HostPeer {
        HostPeer.injectedRemoteForTesting(deviceID: deviceID, trust: self, admitTrust: { effect in
            try self.ids.withLock {
                guard $0.contains(deviceID) else { throw RemoteControlAccessError.denied }
                try effect()
            }
        }, coordinator: coordinator)
    }
}

private final class LocalPeerFixture {
    let peer: HostPeer
    private let sockets: [Int32]
    init() throws {
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        self.sockets = sockets
        peer = try HostPeer.verifiedUnix(descriptor: sockets[0])
    }
    func finish() {
        for descriptor in sockets { Darwin.close(descriptor) }
    }
}

private struct ControlFixture {
    let owner: LocalOwnerContext
    let host: HostReference
    let coordinator: HostAccessCoordinator
    let target: ControlTarget
    let local: LocalPeerFixture
    let remote: HostPeer

    static func make(hostID: UUID = UUID(), terminalID: TerminalSessionID? = nil,
                     now: @escaping @Sendable () -> ContinuousClock.Instant = { .now })
        async throws -> ControlFixture {
        let local = try LocalPeerFixture()
        let deviceID = try DeviceID(spkiSHA256: Data(repeating: 7, count: 32))
        let target = ControlTarget(terminalID: terminalID ?? TerminalSessionID())
        let host = HostReference(hostID: hostID, generation: UUID())
        let coordinator = HostAccessCoordinator(owner: host, now: now)
        let remote = ControlTrust([deviceID]).peer(deviceID, coordinator: coordinator)
        return ControlFixture(owner: try local.peer.localOwner(), host: host,
                              coordinator: coordinator, target: target,
                              local: local, remote: remote)
    }

    func enableSharing() async throws {
        try await coordinator.configureSharing(enabled: true, owner: owner)
    }

    func finish() {
        local.finish()
    }
}
#endif
