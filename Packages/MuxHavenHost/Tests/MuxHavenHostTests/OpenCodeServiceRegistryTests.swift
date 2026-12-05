#if canImport(Darwin)
import Foundation
import Synchronization
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

struct OpenCodeServiceRegistryTests {
    @Test func automationListingIncludesOnlyReadyLiveServicesAndPre24Versions() async throws {
        try await run { f, host, registry in
            #expect(await registry.automationServiceRuntimes().isEmpty)
            let snapshot = try f.snapshot()
            let ticket = try await registry.reserve(
                requestID: UUID(), acquire: acquire(snapshot, host: host),
                snapshot: snapshot, at: .now)
            // Starting is not yet a ready/live handle.
            #expect(await registry.automationServiceRuntimes().isEmpty)
            _ = try await registry.awaitReady(ticket)
            let services = await registry.automationServiceRuntimes()
            #expect(services.count == 1)
            #expect(services.first?.generation == ticket.serviceGeneration)
            #expect(services.first?.version == snapshot.key.version)
            #expect(services.first?.workingDirectory == snapshot.workingDirectory)
            #expect(await registry.isAutomationServiceCurrent(ticket.serviceGeneration))
            try await registry.release(ticket)
            #expect(await registry.automationServiceRuntimes().isEmpty)
            #expect(!(await registry.isAutomationServiceCurrent(ticket.serviceGeneration)))
        }
    }

    @Test func childOnlyGenerationsAreNeitherAutomationTargetsNorOrdinaryPins() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", sseHold: true)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot()
            let ordinaryTerminal = TerminalSessionID()
            let ordinary = try await conversation(registry, snapshot, terminalID: ordinaryTerminal)
            _ = try await registry.awaitReady(ordinary)
            _ = try await registry.bindConversation(ordinary)
            let ordinaryRoot = HarnessSessionID("ses_ordinary")
            try await registry.bindExecutionRoot(ordinaryRoot, ticket: ordinary,
                                                 directory: snapshot.workingDirectory)

            let childTerminal = TerminalSessionID()
            let child = try await registry.reserveConversation(
                terminalID: childTerminal, surfaceID: UUID(), snapshot: snapshot,
                pinned: nil, agentChild: true, at: .now)
            _ = try await registry.awaitReady(child)
            _ = try await registry.bindConversation(child)
            let childRoot = HarnessSessionID("ses_child")
            try await registry.bindExecutionRoot(childRoot, ticket: child,
                                                 directory: snapshot.workingDirectory)
            #expect(child.serviceGeneration != ordinary.serviceGeneration)

            // Child-only generations never become ordinary automation targets.
            #expect(await registry.automationServiceRuntimes().map(\.generation)
                == [ordinary.serviceGeneration])
            #expect(await registry.automationServiceRuntime(child.serviceGeneration) == nil)
            #expect(!(await registry.isAutomationServiceCurrent(child.serviceGeneration)))
            #expect(await registry.automationRoot(serviceGeneration: child.serviceGeneration,
                                                  session: childRoot) == nil)
            #expect(await registry.automationJump(
                serviceGeneration: child.serviceGeneration, session: childRoot,
                directory: snapshot.workingDirectory) == nil)
            #expect(await registry.automationCreatorCandidates(
                serviceGeneration: child.serviceGeneration).isEmpty)

            // Ordinary peers keep their whole automation surface.
            #expect(await registry.automationRoot(serviceGeneration: ordinary.serviceGeneration,
                                                  session: ordinaryRoot)?.terminalID == ordinaryTerminal)
            #expect(await registry.automationJump(
                serviceGeneration: ordinary.serviceGeneration, session: ordinaryRoot,
                directory: snapshot.workingDirectory)?.terminalID == ordinaryTerminal)
            #expect(await registry.automationCreatorCandidates(
                serviceGeneration: ordinary.serviceGeneration).map(\.terminalID) == [ordinaryTerminal])

            // Ordinary pins cannot join a child-only generation...
            await #expect(throws: OpenCodeServiceError.invalidRequest) {
                try await registry.pin(TerminalSessionID(), to: child.serviceGeneration)
            }
            await #expect(throws: OpenCodeServiceError.invalidRequest) {
                try await registry.pin(TerminalSessionID(), to: child.serviceGeneration,
                                       executable: snapshot.runtime.executable.path,
                                       version: snapshot.key.version)
            }
            await #expect(throws: OpenCodeServiceError.invalidRequest) {
                _ = try await registry.reserveConversation(
                    terminalID: TerminalSessionID(), surfaceID: UUID(), snapshot: snapshot,
                    pinned: child.serviceGeneration, at: .now)
            }
            // ...and a child cannot pin an ordinary generation.
            await #expect(throws: OpenCodeServiceError.invalidRequest) {
                _ = try await registry.reserveConversation(
                    terminalID: TerminalSessionID(), surfaceID: UUID(), snapshot: snapshot,
                    pinned: ordinary.serviceGeneration, agentChild: true, at: .now)
            }
            // The ordinary pin direction still works.
            let pinnedOrdinaryTerminal = TerminalSessionID()
            try await registry.pin(pinnedOrdinaryTerminal, to: ordinary.serviceGeneration)
            let pinnedOrdinary = try await registry.reserveConversation(
                terminalID: pinnedOrdinaryTerminal, surfaceID: UUID(), snapshot: snapshot,
                pinned: ordinary.serviceGeneration, at: .now)
            #expect(pinnedOrdinary.serviceGeneration == ordinary.serviceGeneration)

            try await registry.release(child)
            try await registry.release(pinnedOrdinary)
            try await registry.release(ordinary)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func automationJumpRequiresTheExactRootSessionAndDirectory() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", sseHold: true)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot(), root = HarnessSessionID("ses-a")
            let ticket = try await conversation(registry, snapshot)
            _ = try await registry.awaitReady(ticket)
            _ = try await registry.bindConversation(ticket)
            try await registry.bindExecutionRoot(root, ticket: ticket,
                                                  directory: snapshot.workingDirectory)
            let exact = await registry.automationJump(
                serviceGeneration: ticket.serviceGeneration, session: root,
                directory: snapshot.workingDirectory)
            #expect(exact?.terminalID == ticket.launch.terminalID)
            #expect(exact?.session == root)
            #expect(exact?.directory == snapshot.workingDirectory)

            #expect(await registry.automationJump(
                serviceGeneration: ticket.serviceGeneration, session: root,
                directory: snapshot.workingDirectory + "/subdir") == nil)
            #expect(await registry.automationJump(
                serviceGeneration: UUID(), session: root,
                directory: snapshot.workingDirectory) == nil)
            #expect(await registry.automationJump(
                serviceGeneration: ticket.serviceGeneration,
                session: HarnessSessionID("ses-other"),
                directory: snapshot.workingDirectory) == nil)
            try await registry.release(ticket)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func TUIOnlyVersionDoesNotOpenAnObserverFeed() async throws {
        // Task B #99 admits exact 2.2.7, so this TUI-only no-feed check uses 2.2.0: a stable
        // runtime that keeps native tabs but stays outside the native conversation surface.
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.0", sseHold: true)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        do {
            let snapshot = try f.snapshot()
            let ticket = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host),
                                                     snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(ticket)
            _ = try await registry.bind(ticket, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            #expect(try await registry.generationEvents(ticket) == nil)
            #expect(try !f.events().contains("get:/api/event"))
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func knownTUIRootAndConversationShareTheVerifiedReaderBeforeBind() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", activeSessionID: "ses-known",
                                               sseTurn: true, sseHold: true)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        // Positive-path only: widen the registration observation window so the
        // fixture's SSE registration frame is not lost under load. Production
        // keeps its 700 ms cap; cancellation/timeout refusal tests do not opt in.
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot(), root = HarnessSessionID("ses-known")
            let request = acquire(snapshot, host: host)
            let expected = OpenCodeGenerationEvents.Root(session: root, directory: snapshot.workingDirectory)
            await registry.expectTUIRoot(expected, for: request.launch.terminalID)
            let tui = try await registry.reserve(requestID: UUID(), acquire: request, snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(tui)
            let reader = try #require(await registry.generationEvents(tui))
            #expect(await reader.boundRoot(tui) == expected)
            _ = try await registry.bind(tui, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            let gui = try await conversation(registry, snapshot)
            _ = try await registry.bindConversation(gui)
            try await registry.bindExecutionRoot(root, ticket: gui)
            #expect(try await registry.generationEvents(gui) === reader)
            #expect(await reader.boundRoot(gui) == expected)
            let home = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host),
                                                  snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(home)
            _ = try await registry.bind(home, process: .init(pid: 124, startedSeconds: 1, startedMicroseconds: 1))
            let operation = UUID()
            #expect(await reader.stage(operation, source: tui, replacement: gui.launch.terminalID))
            f.releaseSSE()
            let deadline = ContinuousClock.now + .seconds(3)
            while await reader.outcome(tui) == nil, .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await reader.outcome(tui)?.outcome == "v2:event:evt_turn_end")
            #expect(await reader.outcome(gui) == nil)
            #expect(await reader.boundRoot(home) == nil)
            #expect(await reader.outcome(home) == nil)
            #expect(try f.events().filter { $0 == "get:/api/event" }.count == 1)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func observerTimeoutLetsTUIBindButLateAckCannotUpgradeThatLease() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "registration-held", version: "2.2.5", sseHold: true)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        do {
            let snapshot = try f.snapshot()
            let tui = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host),
                                                  snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(tui)
            #expect(try f.events().contains("sse-held"))
            _ = try await registry.bind(tui, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            #expect(try await registry.generationEvents(tui) == nil)
            f.releaseSSE()
            let gui = try await conversation(registry, snapshot)
            _ = try await registry.bindConversation(gui)
            #expect(try await registry.generationEvents(gui) != nil)
            #expect(try await registry.generationEvents(tui) == nil)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func canceledOrRetiredObserverWaitCannotFallBack() async throws {
        // Causal proof: park `registerObserver` at its exact entry seam so the
        // cancel/release fires against a real in-progress observer wait, not a
        // timer that happened to beat fixture startup. The production 700 ms
        // registration cap and explicit timeout/refusal tests are untouched;
        // only this cancellation/retirement path opts into the seam.
        for cancel in [true, false] {
            let f = try OpenCodeServiceFixture.make(mode: "registration-held", version: "2.2.5", sseHold: true)
            let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
            let parked = Mutex(false)
            let resume = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            await registry.setRegistrationEntryBarrierForTesting {
                parked.withLock { $0 = true }
                var iterator = resume.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            var ready: Task<URL, any Error>?
            do {
                let snapshot = try f.snapshot()
                let tui = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host),
                                                      snapshot: snapshot, at: .now)
                let wait = Task { try await registry.awaitReady(tui) }
                ready = wait
                let entryDeadline = ContinuousClock.now + TestDeadline.progress
                while !parked.withLock({ $0 }), .now < entryDeadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(parked.withLock { $0 }, "registerObserver never reached its entry barrier")
                if cancel { wait.cancel() }
                else { try await registry.release(tui) }
                resume.continuation.yield(())
                switch await wait.result {
                case .failure: break
                case .success: Issue.record("an obsolete observer wait returned a usable endpoint")
                }
                await #expect(throws: OpenCodeServiceError.wrongGeneration) {
                    _ = try await registry.bind(tui, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
                }
            } catch {
                ready?.cancel()
                resume.continuation.finish()
                await registry.setRegistrationEntryBarrierForTesting(nil)
                if let ready { _ = await ready.result }
                await registry.shutdown()
                throw error
            }
            ready?.cancel()
            resume.continuation.finish()
            await registry.setRegistrationEntryBarrierForTesting(nil)
            if let ready { _ = await ready.result }
            await registry.shutdown()
        }
    }

    @Test func conversationCannotBindOnAnAuthenticatedHandshakeWithoutRegistration() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "registration-held", version: "2.2.5", sseHold: true)
        let registry = OpenCodeServiceRegistry(hostGeneration: UUID())
        do {
            let ticket = try await conversation(registry, fixture.snapshot())
            await #expect(throws: OpenCodeServiceError.unavailable) {
                _ = try await registry.bindConversation(ticket)
            }
            await #expect(throws: OpenCodeServiceError.cleanupUnconfirmed) {
                try await registry.assertConversationCommitment(ticket)
            }
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func independentServiceGenerationsKeepTheInjectedHostGeneration() async throws {
        let other = try OpenCodeServiceFixture.make()
        try await run { fixture, hostGeneration, registry in
            let first = try await conversation(registry, fixture.snapshot())
            let second = try await conversation(registry, other.snapshot())
            #expect(first.hostGeneration == hostGeneration && second.hostGeneration == hostGeneration)
            #expect(first.serviceGeneration != second.serviceGeneration)
            #expect(first.serviceGeneration != hostGeneration && second.serviceGeneration != hostGeneration)
            let stale = acquire(try fixture.snapshot(), host: UUID())
            await #expect(throws: OpenCodeServiceError.wrongGeneration) {
                _ = try await registry.reserve(requestID: UUID(), acquire: stale,
                    snapshot: fixture.snapshot(), at: .now)
            }
            try await registry.release(first)
            try await registry.release(second)
        }
    }

    @Test func conversationStopRequiresExactBoundTicketAndPurposeReplay() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot()
            let tui = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host),
                                                  snapshot: snapshot, at: .now)
            await #expect(throws: OpenCodeServiceError.invalidRequest) {
                _ = try await registry.bindConversation(tui)
            }
            try await registry.release(tui)
            let ticket = try await conversation(registry, snapshot)
            await #expect(throws: OpenCodeServiceError.cleanupUnconfirmed) {
                try await registry.assertConversationCommitment(ticket)
            }
            _ = try await registry.bindConversation(ticket)
            try await registry.assertConversationCommitment(ticket)
            let identity = HostConversationStopIdentity(recordID: SessionRecordID(), allocationID: UUID(),
                operationID: UUID(), terminal: .init(host: .init(hostID: UUID(), generation: ticket.hostGeneration),
                                                   terminalID: ticket.launch.terminalID),
                ticket: ticket, purpose: .replacementRelease)
            let receipt = try HostConversationStopReceipt(identity: identity, actionAdmissionClosed: true,
                ownedWorkQuiesced: true, callbacksFenced: true)
            try await registry.releaseConversation(receipt)
            try await registry.releaseConversation(receipt)
            let different = HostConversationStopIdentity(recordID: identity.recordID, allocationID: identity.allocationID,
                operationID: identity.operationID, terminal: identity.terminal, ticket: ticket, purpose: .userEnd)
            let changedReceipt = try HostConversationStopReceipt(identity: different, actionAdmissionClosed: true,
                ownedWorkQuiesced: true, callbacksFenced: true)
            await #expect(throws: OpenCodeServiceError.invalidRequest) {
                try await registry.releaseConversation(changedReceipt)
            }
            await #expect(throws: OpenCodeServiceError.cleanupUnconfirmed) {
                try await registry.assertConversationCommitment(ticket)
            }
        }
    }

    @Test func releasedLeaseCannotMintConversationStopAcknowledgement() async throws {
        try await run { f, _, registry in
            let ticket = try await conversation(registry, f.snapshot())
            _ = try await registry.bindConversation(ticket)
            try await registry.release(ticket)
            let identity = HostConversationStopIdentity(recordID: SessionRecordID(), allocationID: UUID(),
                operationID: UUID(), terminal: .init(host: .init(hostID: UUID(), generation: ticket.hostGeneration),
                                                   terminalID: ticket.launch.terminalID), ticket: ticket,
                purpose: .provisionalDiscard)
            let receipt = try HostConversationStopReceipt(identity: identity, actionAdmissionClosed: true,
                ownedWorkQuiesced: true, callbacksFenced: true)
            await #expect(throws: OpenCodeServiceError.cleanupUnconfirmed) {
                try await registry.releaseConversation(receipt)
            }
        }
    }

    @Test func positiveGUIStopRetainsSharedExecutionOwnershipAndUnknownFailure() async throws {
        try await run(mode: "slow-interrupt-failure") { f, host, registry in
            let snapshot = try f.snapshot()
            let survivor = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host),
                                                       snapshot: snapshot, at: .now)
            _ = try await registry.bind(survivor, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            let ticket = try await conversation(registry, snapshot)
            _ = try await registry.bindConversation(ticket)
            await publish(survivor, root: "survivor", to: registry)
            await publish(ticket, root: "gui", to: registry)
            let identity = HostConversationStopIdentity(recordID: SessionRecordID(), allocationID: UUID(),
                operationID: UUID(), terminal: .init(host: .init(hostID: UUID(), generation: host),
                                                   terminalID: ticket.launch.terminalID), ticket: ticket, purpose: .userEnd)
            let receipt = try HostConversationStopReceipt(identity: identity, actionAdmissionClosed: true,
                ownedWorkQuiesced: true, callbacksFenced: true)
            await #expect(throws: OpenCodeServiceError.cleanupUnconfirmed) { try await registry.releaseConversation(receipt) }
            let interrupted = try f.events().filter { $0 == "interrupt:/api/session/gui/interrupt" }.count
            #expect(interrupted == 1)
            await #expect(throws: OpenCodeServiceError.cleanupUnconfirmed) { try await registry.releaseConversation(receipt) }
            #expect(try f.events().filter { $0 == "interrupt:/api/session/gui/interrupt" }.count == 1)
            #expect(await registry.hasUnconfirmedCleanup())
            #expect(await registry.hasLeaseForTesting(terminalID: survivor.launch.terminalID))
            #expect(try !f.events().contains("eof"))
        }
    }

    @Test func queuedPreFenceStartIsNotClaimedButAboveFloorStartIs() async throws {
        for (floor, startSeq, claimed) in [(1, 1, false), (1, 2, true), (0, 1, true)] {
            let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5",
                activeSessionID: "ses-a", sseTurn: true, sseHold: true, sseTurnStartSeq: startSeq,
                logFloor: floor)
            let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
            // Positive-path only: widen the registration observation window so the
            // fixture's SSE registration frame is not lost under load. Production
            // keeps its 700 ms cap; cancellation/timeout refusal tests do not opt in.
            await registry.setRegistrationWindowForTesting(.seconds(5))
            do {
                let snapshot = try f.snapshot(), root = HarnessSessionID("ses-a")
                let request = acquire(snapshot, host: host)
                let expected = OpenCodeGenerationEvents.Root(session: root,
                                                             directory: snapshot.workingDirectory)
                await registry.expectTUIRoot(expected, for: request.launch.terminalID)
                let tui = try await registry.reserve(requestID: UUID(), acquire: request,
                                                     snapshot: snapshot, at: .now)
                _ = try await registry.awaitReady(tui)
                _ = try await registry.bind(tui, process: .init(pid: 123, startedSeconds: 1,
                                                                startedMicroseconds: 1))
                let reader = try #require(await registry.generationEvents(tui))
                #expect(await reader.boundRoot(tui) == expected)
                f.releaseSSE()
                try await eventually {
                    try f.events().contains("turn-start-written")
                }
                try await eventually {
                    (await reader.outcome(tui) != nil) == claimed
                }
                #expect(try f.events().contains("log:ses-a?follow=false"))
            } catch {
                await registry.shutdown()
                throw error
            }
            await registry.shutdown()
        }
    }

    @Test func homeThenReselectRequiresANewDurableFence() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5", logFloor: 0)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        // Positive-path only: widen the registration observation window so the
        // fixture's SSE registration frame is not lost under load. Production
        // keeps its 700 ms cap; cancellation/timeout refusal tests do not opt in.
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot(), root = HarnessSessionID("ses-a")
            let request = acquire(snapshot, host: host)
            let ticket = try await registry.reserve(requestID: UUID(), acquire: request, snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(ticket)
            _ = try await registry.bind(ticket, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            try await registry.bindExecutionRoot(root, ticket: ticket, directory: snapshot.workingDirectory)
            let publications = registry.executionPublications
            for (sequence, selected) in [(1, "ses-a" as String?), (2, nil), (3, "ses-a")] {
                _ = publications.suppress(ticket.launch, report: .init(bridgeID: ticket.launch.bridgeID,
                    sequence: UInt64(sequence), selectionGeneration: UInt64(sequence), selectedSessionID: selected,
                    rootSessionID: selected, activity: .idle, complete: true, sessions: [], sdk: "v2", revision: 2))
            }
            try await registry.bindExecutionRoot(root, ticket: ticket, directory: snapshot.workingDirectory)
            #expect(try f.events().filter { $0 == "log:ses-a?follow=false" }.count == 2)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func missingOrForeignFloorMarkerLeavesTheRootBoundWithoutClaims() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5",
            activeSessionID: "ses-a", sseTurn: true, sseHold: true, logMissing: true)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        // Positive-path only: widen the registration observation window so the
        // fixture's SSE registration frame is not lost under load. Production
        // keeps its 700 ms cap; cancellation/timeout refusal tests do not opt in.
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot(), root = HarnessSessionID("ses-a")
            let request = acquire(snapshot, host: host)
            let expected = OpenCodeGenerationEvents.Root(session: root,
                                                         directory: snapshot.workingDirectory)
            await registry.expectTUIRoot(expected, for: request.launch.terminalID)
            let tui = try await registry.reserve(requestID: UUID(), acquire: request,
                                                 snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(tui)
            _ = try await registry.bind(tui, process: .init(pid: 123, startedSeconds: 1,
                                                            startedMicroseconds: 1))
            let reader = try #require(await registry.generationEvents(tui))
            #expect(await reader.boundRoot(tui) == expected)
            f.releaseSSE()
            try await eventually { try f.events().contains("turn-start-written") }
            try await Task.sleep(for: .milliseconds(150))
            #expect(await reader.outcome(tui) == nil)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test(arguments: [false, true])
    func pairedResultSurvivesAnEpochGapAwaitingExactSettlement(moved: Bool) async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5",
            activeSessionID: "ses-a", sseTurn: true, sseTurnHold: true, sseHold: true,
            sseCloseAfter: "end", logFloor: 0)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        // Positive-path only: widen the registration observation window so the
        // fixture's SSE registration frame is not lost under load. Production
        // keeps its 700 ms cap; cancellation/timeout refusal tests do not opt in.
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot(), root = HarnessSessionID("ses-a")
            let request = acquire(snapshot, host: host)
            let expected = OpenCodeGenerationEvents.Root(session: root,
                                                         directory: snapshot.workingDirectory)
            await registry.expectTUIRoot(expected, for: request.launch.terminalID)
            let tui = try await registry.reserve(requestID: UUID(), acquire: request,
                                                 snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(tui)
            _ = try await registry.bind(tui, process: .init(pid: 123, startedSeconds: 1,
                                                            startedMicroseconds: 1))
            let reader = try #require(await registry.generationEvents(tui))
            let operation = UUID(), replacement = TerminalSessionID()
            #expect(await reader.stage(operation, source: tui, replacement: replacement))
            f.releaseSSE()
            try await eventually { try f.events().contains("turn-start-written") }
            f.releaseTurn()
            // The end is paired while staged, then the SSE stream closes: the
            // paired result must outlive the revoked epoch, and no unmatched
            // start may survive it.
            try await eventually { await reader.currentRegistration() == nil }
            if moved {
                let foreign = f.root.appendingPathComponent("other-location")
                try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: false)
                try Data(foreign.path.utf8).write(to: f.root.appendingPathComponent("wire-root-directory"))
            }
            let delivered = Mutex<[AgentTurnResult]>([])
            registry.executionPublications.install(tui.launch.terminalID) { _, result in
                delivered.withLock { $0.append(result.result) }; return true
            }
            await reader.settle(operation, source: tui, target: tui) { await registry.boundTicket(for: $0.launch.terminalID) == $0 }
            #expect(delivered.withLock { $0.map(\.outcome) } == (moved ? [] : ["v2:event:evt_turn_end"]))
            #expect(await reader.boundRoot(tui) == nil)
            await reader.settle(operation, source: tui, target: tui) { await registry.boundTicket(for: $0.launch.terminalID) == $0 }
            #expect(delivered.withLock { $0.count } == (moved ? 0 : 1))
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func backwardClockEndStillPublishesAnOrderedResult() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5",
            activeSessionID: "ses-a", sseTurn: true, sseHold: true, sseTurnBackward: true,
            logFloor: 0)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        // Positive-path only: widen the registration observation window so the
        // fixture's SSE registration frame is not lost under load. Production
        // keeps its 700 ms cap; cancellation/timeout refusal tests do not opt in.
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot(), root = HarnessSessionID("ses-a")
            let request = acquire(snapshot, host: host)
            let expected = OpenCodeGenerationEvents.Root(session: root,
                                                         directory: snapshot.workingDirectory)
            await registry.expectTUIRoot(expected, for: request.launch.terminalID)
            let tui = try await registry.reserve(requestID: UUID(), acquire: request,
                                                 snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(tui)
            _ = try await registry.bind(tui, process: .init(pid: 123, startedSeconds: 1,
                                                            startedMicroseconds: 1))
            let reader = try #require(await registry.generationEvents(tui))
            f.releaseSSE()
            try await eventually { await reader.outcome(tui) != nil }
            let result = try #require(await reader.outcome(tui))
            #expect(result.outcome == "v2:event:evt_turn_end")
            #expect(result.status == .completed)
            #expect(result.duration == .seconds(0))
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func gapInvalidatesAnUnmatchedStartForSettlement() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.2.5",
            activeSessionID: "ses-a", sseTurn: true, sseHold: true, sseCloseAfter: "start", logFloor: 0)
        let host = UUID(), registry = OpenCodeServiceRegistry(hostGeneration: host)
        // Positive-path only: widen the registration observation window so the
        // fixture's SSE registration frame is not lost under load. Production
        // keeps its 700 ms cap; cancellation/timeout refusal tests do not opt in.
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot(), root = HarnessSessionID("ses-a")
            let request = acquire(snapshot, host: host)
            let expected = OpenCodeGenerationEvents.Root(session: root,
                                                         directory: snapshot.workingDirectory)
            await registry.expectTUIRoot(expected, for: request.launch.terminalID)
            let tui = try await registry.reserve(requestID: UUID(), acquire: request,
                                                 snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(tui)
            _ = try await registry.bind(tui, process: .init(pid: 123, startedSeconds: 1,
                                                            startedMicroseconds: 1))
            let reader = try #require(await registry.generationEvents(tui))
            let operation = UUID(), replacement = TerminalSessionID()
            #expect(await reader.stage(operation, source: tui, replacement: replacement))
            f.releaseSSE()
            try await eventually { try f.events().contains("turn-start-written") }
            try await eventually { await reader.currentRegistration() == nil }
            let delivered = Mutex(false)
            registry.executionPublications.install(tui.launch.terminalID) { _, _ in
                delivered.withLock { $0 = true }; return true
            }
            await reader.settle(operation, source: tui, target: tui) { await registry.boundTicket(for: $0.launch.terminalID) == $0 }
            #expect(delivered.withLock { $0 } == false)
            #expect(await reader.outcome(tui) == nil)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    private func eventually(timeout: Duration = .seconds(3),
                            _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            if try await condition() { return }
            guard ContinuousClock.now < deadline else { throw FixtureWait.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private enum FixtureWait: Error { case timeout }

    private func acquire(_ snapshot: OpenCodeServiceSnapshot, host: UUID, terminalID: TerminalSessionID = TerminalSessionID(),
                         version: String? = nil) -> OpenCodeServiceAcquire {
        .init(hostGeneration: host, launch: .init(terminalID: terminalID, bridgeID: UUID()), authorization: UUID(),
              executablePath: snapshot.runtime.executable.path, reportedVersion: version ?? snapshot.key.version, workingDirectory: snapshot.workingDirectory, environment: snapshot.serverEnvironment)
    }
    private func conversation(_ registry: OpenCodeServiceRegistry, _ snapshot: OpenCodeServiceSnapshot,
                              terminalID: TerminalSessionID = TerminalSessionID(), pinned: UUID? = nil) async throws -> OpenCodeServiceTicket {
        try await registry.reserveConversation(terminalID: terminalID, surfaceID: UUID(), snapshot: snapshot, pinned: pinned, at: .now)
    }
    private final class CompletionFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func fire() { lock.lock(); fired = true; lock.unlock() }
        var isFired: Bool { lock.withLock { fired } }
    }

    private actor EndGate {
        private var entered = false
        private var released = false
        func arriveAndWait() async {
            entered = true
            let deadline = ContinuousClock.now + .seconds(10)
            while !released, ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
            }
        }
        func waitUntilEntered() async -> Bool {
            let deadline = ContinuousClock.now + .seconds(10)
            while !entered, ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return false }
            }
            return entered
        }
        func release() { released = true }
    }

    private func processAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    private func servicePID(_ fixture: OpenCodeServiceFixture) throws -> pid_t? {
        let line = try fixture.events().first { $0.hasPrefix("pid:") }
        guard let line else { return nil }
        return pid_t(line.dropFirst("pid:".count))
    }

    private func observeExit(_ pid: pid_t) throws -> OpenCodeServiceChildObservation {
        try OpenCodeServiceChildObservation(pid: pid)
    }

    private func publish(_ ticket: OpenCodeServiceTicket, root: String,
                         to registry: OpenCodeServiceRegistry) async {
        var report = OpenCodeBridgeSnapshot(
            bridgeID: ticket.launch.bridgeID, sequence: 1, selectionGeneration: 1,
            selectedSessionID: root, rootSessionID: root, activity: .working,
            complete: true, sessions: [.init(id: root)], activeSessionIDs: [root],
            sdk: "v2", revision: 3)
        report.providerVersion = "2.2.0"
        report.nativeTabs = .init(
            layoutGeneration: 1, enabled: true, route: .session(.init(root)),
            tabs: [.init(sessionID: .init(root), title: "fixture", active: true,
                         busy: true, attention: false)],
            canCreate: true, canReopen: false, complete: true)
        report.tabAttention = .init(
            scopeGeneration: 1, rootSessionIDs: [root], sessions: [.init(id: root)],
            requests: [], complete: true)
        await registry.observe(ticket: ticket, report: report, at: .now)
    }

    @Test func shutdownJoinsHeldEndingOperationAndPreservesFailure() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "slow-interrupt-failure")
        let host = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: host)
        let gate = EndGate()
        let shutdownDone = CompletionFlag()
        var ending: Task<Void, Error>?
        var shutdown: Task<Void, Never>?
        var serviceExit: OpenCodeServiceChildObservation?
        do {
            let snapshot = try f.snapshot()
            let ticket = try await registry.reserve(
                requestID: UUID(), acquire: acquire(snapshot, host: host),
                snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(ticket)
            let pid = try #require(try servicePID(f))
            serviceExit = try observeExit(pid)
            _ = try await registry.bind(
                ticket, process: .init(pid: 123, startedSeconds: 1,
                                       startedMicroseconds: 1))
            await publish(ticket, root: "held-end", to: registry)
            let survivor = try await registry.reserve(
                requestID: UUID(), acquire: acquire(snapshot, host: host),
                snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(survivor)
            _ = try await registry.bind(
                survivor, process: .init(pid: 124, startedSeconds: 1,
                                         startedMicroseconds: 1))
            await publish(survivor, root: "survivor", to: registry)
            await registry.setAdmissionSubmissionBarrierForTesting {
                await gate.arriveAndWait()
            }
            let endingTask = Task { try await registry.end([ticket]) }
            ending = endingTask
            #expect(await gate.waitUntilEntered())
            #expect(await registry.hasEndingOperationForTesting())

            let shutdownEntered = CompletionFlag()
            await registry.setShutdownBarrierForTesting {
                shutdownEntered.fire()
            }
            let shutdownTask = Task {
                await registry.shutdown()
                shutdownDone.fire()
            }
            shutdown = shutdownTask
            let started = ContinuousClock.now + .seconds(5)
            while !shutdownEntered.isFired, ContinuousClock.now < started {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(shutdownEntered.isFired)
            #expect(!shutdownDone.isFired)

            await gate.release()
            do {
                try await endingTask.value
                Issue.record("The held ending operation unexpectedly succeeded; events: \(try f.events())")
            } catch {
                #expect((error as? OpenCodeServiceError) == .cleanupUnconfirmed)
            }
            await shutdownTask.value
            #expect(shutdownDone.isFired)
            #expect(await registry.hasUnconfirmedCleanup())
            let observation = try #require(serviceExit)
            let childJoined = await observation.waitForExit(timeout: .seconds(8))
            guard childJoined else {
                f.retainForUnresolvedOwnership(
                    children: [observation], tasks: [shutdownTask], endingTasks: [endingTask])
                Issue.record("Service completion was inconclusive after shutdown; retained \(f.root.path)")
                return
            }
            #expect(!processAlive(pid))
        } catch {
            await gate.release()
            _ = await ending?.result
            if let shutdown {
                await shutdown.value
            } else {
                // No emergency abandonment occurred here; the registry still
                // owns an ordinary joined shutdown.
                await registry.shutdown()
            }
            let childJoined: Bool
            if let serviceExit {
                childJoined = await serviceExit.waitForExit(timeout: .seconds(8))
            } else {
                childJoined = false
            }
            if !childJoined {
                let children = [serviceExit].compactMap { $0 }
                let shutdownTasks = [shutdown].compactMap { $0 }
                let endingTasks = [ending].compactMap { $0 }
                f.retainForUnresolvedOwnership(children: children, tasks: shutdownTasks,
                                               endingTasks: endingTasks)
                Issue.record("Registry shutdown cleanup was inconclusive; retained the fixture and its handles")
            }
            throw error
        }
        await registry.shutdown()
    }

    private func run(mode: String = "ready", _ body: (OpenCodeServiceFixture, UUID, OpenCodeServiceRegistry) async throws -> Void) async throws {
        let f = try OpenCodeServiceFixture.make(mode: mode), host = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: host)
        do { try await body(f, host, registry) } catch { await registry.shutdown(); throw error }
        await registry.shutdown()
    }

    @Test func concurrentSameKeyStartsExactlyOneProcess() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot()
            let requestA = acquire(snapshot, host: host), requestB = acquire(snapshot, host: host)
            async let a = registry.reserve(requestID: UUID(), acquire: requestA, snapshot: snapshot, at: .now)
            async let b = registry.reserve(requestID: UUID(), acquire: requestB, snapshot: snapshot, at: .now)
            let (one, two) = try await (a, b)
            #expect(one.serviceGeneration == two.serviceGeneration)
            #expect(one.leaseID != two.leaseID)
            #expect(try await registry.awaitReady(one) == registry.awaitReady(two))
            #expect(try f.events().filter { $0 == "start" }.count == 1)
            try await registry.release(one)
            let endpoint = try await registry.bind(two, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 2))
            _ = try await OpenCodeServiceProcess.request(endpoint: endpoint, path: "/api/info", until: .now + .seconds(2))
            #expect(try !f.events().contains("eof"))
            try await registry.release(two)
            #expect(try f.events().filter { $0 == "eof" }.count == 1)
        }
    }

    @Test func cancelOneWaiterKeepsAnotherStartup() async throws {
        try await run(mode: "slow") { f, host, registry in
            let snapshot = try f.snapshot(), id = UUID()
            let a = try await registry.reserve(requestID: id, acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            let b = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            await registry.cancel(requestID: id)
            await #expect(throws: (any Error).self) { try await registry.awaitReady(a) }
            _ = try await registry.awaitReady(b)
            #expect(try f.events().filter { $0 == "start" }.count == 1)
            try await registry.release(b)
        }
    }

    @Test func allCancelledStartupLeavesNoChild() async throws {
        try await run(mode: "slow") { f, host, registry in
            let snapshot = try f.snapshot(), id = UUID()
            let ticket = try await registry.reserve(requestID: id, acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            await registry.cancel(requestID: id)
            await #expect(throws: (any Error).self) { try await registry.awaitReady(ticket) }
            let events = try f.events()
            #expect(events.filter { $0 == "start" }.count == events.filter { $0 == "eof" }.count)
        }
    }

    @Test func changedConfigKeepsBusyOldGeneration() async throws {
        try await run { f, host, registry in
            var stage = "oldSnapshot"
            do {
                let old = try f.snapshot()
                stage = "oldReserve"
                let a = try await registry.reserve(requestID: UUID(), acquire: acquire(old, host: host), snapshot: old, at: .now)
                stage = "oldStartReady"
                _ = try await registry.awaitReady(a)
                stage = "newConfigWrite"
                let directory = f.root.appendingPathComponent(".config/opencode")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: directory.appendingPathComponent("opencode.json"))
                stage = "newSnapshot"
                let new = try f.snapshot()
                stage = "newReserve"
                let b = try await registry.reserve(requestID: UUID(), acquire: acquire(new, host: host), snapshot: new, at: .now)
                stage = "newStartReady"
                _ = try await registry.awaitReady(b)
                stage = "generationAndEvents"
                #expect(a.serviceGeneration != b.serviceGeneration)
                #expect(try f.events().filter { $0 == "start" }.count == 2)
                #expect(try !f.events().contains("eof"))
                stage = "oldRelease"
                try await registry.release(a)
                stage = "newRelease"
                try await registry.release(b)
            } catch {
                Issue.record("changedConfigKeepsBusyOldGeneration \(f.failureContext(stage: stage, error: error))")
                throw error
            }
        }
    }

    @Test func lateReleaseCannotStopNewGeneration() async throws {
        try await run { f, host, registry in
            var stage = "snapshot"
            do {
                let snapshot = try f.snapshot()
                stage = "A-reserve"
                let a = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
                stage = "A-ready"
                _ = try await registry.awaitReady(a)
                stage = "A-release"
                try await registry.release(a)
                stage = "B-reserve"
                let b = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
                stage = "B-ready"
                _ = try await registry.awaitReady(b)
                stage = "A-late-release"
                try await registry.release(a)
                stage = "generationAndEvents"
                #expect(try f.events().filter { $0 == "eof" }.count == 1)
                #expect(a.serviceGeneration != b.serviceGeneration)
                stage = "B-release"
                try await registry.release(b)
            } catch {
                Issue.record("lateReleaseCannotStopNewGeneration \(f.failureContext(stage: stage, error: error))")
                throw error
            }
        }
    }

    @Test func lastLeaseStopsWithoutIdleCache() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot(), id = UUID(), request = acquire(snapshot, host: host)
            let ticket = try await registry.reserve(requestID: id, acquire: request, snapshot: snapshot, at: .now)
            #expect(try await registry.reserve(requestID: id, acquire: request, snapshot: snapshot, at: .now) == ticket)
            await #expect(throws: (any Error).self) {
                try await registry.reserve(requestID: id, acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            }
            _ = try await registry.awaitReady(ticket)
            try await registry.release(ticket)
            #expect(try f.events().contains("eof"))
        }
    }

    @Test func conversationLeaseSharesGenerationWithTUI() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot()
            let tui = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            let terminalID = TerminalSessionID()
            let lease = try await conversation(registry, snapshot, terminalID: terminalID)
            #expect(tui.serviceGeneration == lease.serviceGeneration)
            #expect(lease.launch.terminalID == terminalID)
            #expect(lease.leaseID != tui.leaseID)
            _ = try await registry.awaitReady(tui)
            let endpoint = try await registry.bindConversation(lease)
            _ = try await OpenCodeServiceProcess.request(endpoint: endpoint, path: "/api/info", until: .now + .seconds(2))
            try await registry.release(tui)
            #expect(try !f.events().contains("eof"))
            try await registry.release(lease)
            #expect(try f.events().contains("eof"))
        }
    }

    @Test func conversationLeaseCountsTowardCap() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot()
            var tickets: [OpenCodeServiceTicket] = []
            for _ in 0..<32 { tickets.append(try await conversation(registry, snapshot)) }
            #expect(Set(tickets.map(\.leaseID)).count == 32)
            await #expect(throws: OpenCodeServiceError.invalidRequest) {
                _ = try await registry.reserveConversation(terminalID: TerminalSessionID(), surfaceID: UUID(), snapshot: snapshot, pinned: nil, at: .now)
            }
        }
    }

    @Test func conversationLeaseKeepsCoreAliveAfterTUIReleases() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot()
            let tui = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            let lease = try await conversation(registry, snapshot)
            _ = try await registry.awaitReady(tui)
            let endpoint = try await registry.bindConversation(lease)
            _ = try await OpenCodeServiceProcess.request(endpoint: endpoint, path: "/api/info", until: .now + .seconds(2))
            try await registry.release(tui)
            #expect(try !f.events().contains("eof"))
            _ = try await OpenCodeServiceProcess.request(endpoint: endpoint, path: "/api/info", until: .now + .seconds(2))
            try await registry.release(lease)
            #expect(try f.events().contains("eof"))
        }
    }

    @Test func pinnedReserveBypassesKey() async throws {
        try await run { f, host, registry in
            let old = try f.snapshot()
            let tui = try await registry.reserve(requestID: UUID(), acquire: acquire(old, host: host), snapshot: old, at: .now)
            let directory = f.root.appendingPathComponent(".config/opencode")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: directory.appendingPathComponent("opencode.json"))
            let changed = try f.snapshot()
            let terminalID = TerminalSessionID()
            try await registry.pin(terminalID, to: tui.serviceGeneration)
            let pinned = try await registry.reserve(requestID: UUID(), acquire: acquire(changed, host: host, terminalID: terminalID), snapshot: changed, at: .now)
            #expect(pinned.serviceGeneration == tui.serviceGeneration)
            _ = try await registry.awaitReady(tui)
            _ = try await registry.awaitReady(pinned)
            #expect(try f.events().filter { $0 == "start" }.count == 1)
            try await registry.release(tui)
            try await registry.release(pinned)
        }
    }

    @Test func pinFailsForStoppingGeneration() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot()
            let ticket = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(ticket)
            try await registry.release(ticket)
            await #expect(throws: OpenCodeServiceError.unavailable) {
                try await registry.pin(TerminalSessionID(), to: ticket.serviceGeneration)
            }
        }
    }

    @Test func pinOutlivesDrainedGenerationAndRefusesFallback() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot(), terminalID = TerminalSessionID()
            let ticket = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host, terminalID: terminalID),
                                                   snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(ticket)
            try await registry.pin(terminalID, to: ticket.serviceGeneration)
            try await registry.release(ticket)
            // The pin belongs to the terminal, not the drained generation. A new
            // acquisition must fail rather than silently start a different core.
            await #expect(throws: OpenCodeServiceError.unavailable) {
                _ = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host, terminalID: terminalID),
                                              snapshot: snapshot, at: .now)
            }
            #expect(try f.events().filter { $0 == "start" }.count == 1)
            await registry.unpin(terminalID)
            let fresh = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host, terminalID: terminalID),
                                                  snapshot: snapshot, at: .now)
            _ = try await registry.awaitReady(fresh)
            #expect(fresh.serviceGeneration != ticket.serviceGeneration)
            #expect(try f.events().filter { $0 == "start" }.count == 2)
            try await registry.release(fresh)
        }
    }

    @Test func pinnedReserveRefusesDifferentVersion() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot()
            let tui = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            let terminalID = TerminalSessionID()
            try await registry.pin(terminalID, to: tui.serviceGeneration)
            var environment = f.environment
            environment["FAKE_VERSION"] = "2.1.4"
            let runtime = try OpenCodeVersionProbe.read(executable: f.executable, environment: environment,
                workingDirectory: f.root.path, until: .now + .seconds(2))
            let changed = try OpenCodeServiceSnapshot.capture(runtime: runtime, environment: environment, workingDirectory: f.root.path,
                until: .now + .seconds(1), systemDirectory: f.root.appendingPathComponent("system"), preferenceSources: [])
            await #expect(throws: OpenCodeServiceError.invalidRequest) {
                _ = try await registry.reserve(requestID: UUID(), acquire: acquire(changed, host: host, terminalID: terminalID, version: "2.1.4"),
                                              snapshot: changed, at: .now)
            }
            try await registry.release(tui)
        }
    }

    @Test func pinnedReserveRefusesDifferentExecutable() async throws {
        let other = try OpenCodeServiceFixture.make()
        try await run { f, host, registry in
            let snapshot = try f.snapshot()
            let tui = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            let terminalID = TerminalSessionID()
            try await registry.pin(terminalID, to: tui.serviceGeneration)
            let changed = try other.snapshot()
            await #expect(throws: OpenCodeServiceError.invalidRequest) {
                _ = try await registry.reserve(requestID: UUID(), acquire: acquire(changed, host: host, terminalID: terminalID),
                                              snapshot: changed, at: .now)
            }
            try await registry.release(tui)
        }
    }

    @Test func processlessLeaseCountsAsBoundForEndCleanup() async throws {
        try await run { f, host, registry in
            let snapshot = try f.snapshot()
            let tui = try await registry.reserve(requestID: UUID(), acquire: acquire(snapshot, host: host), snapshot: snapshot, at: .now)
            let lease = try await conversation(registry, snapshot)
            _ = try await registry.awaitReady(tui)
            _ = try await registry.awaitReady(lease)
            try await registry.bind(tui, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1))
            _ = try await registry.bindConversation(lease)
            await publish(tui, root: "first", to: registry)
            await publish(lease, root: "second", to: registry)
            try await registry.end([lease])
            #expect(try f.events().filter { $0 == "interrupt:/api/session/second/interrupt" }.count == 1)
            #expect(try !f.events().contains("eof"))
            try await registry.end([tui])
            #expect(try f.events().contains("eof"))
        }
    }
}
#endif
