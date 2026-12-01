#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

@Suite("OpenCode automation creator candidates", .serialized)
struct OpenCodeAutomationCreatorCandidatesTests {
    @Test func boundRootsAreUniqueAndSortedByDirectoryThenSession() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.4.3", sseHold: true)
        let registry = OpenCodeServiceRegistry(hostGeneration: UUID())
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot()
            let first = try await conversation(registry, snapshot)
            _ = try await registry.bindConversation(first)
            try await registry.bindExecutionRoot(
                HarnessSessionID("ses_b"), ticket: first, directory: snapshot.workingDirectory)
            let second = try await conversation(registry, snapshot)
            _ = try await registry.bindConversation(second)
            try await registry.bindExecutionRoot(
                HarnessSessionID("ses_a"), ticket: second, directory: snapshot.workingDirectory)

            let otherDirectory = "/zzz/muxhaven-creator-other"
            try Data(otherDirectory.utf8).write(
                to: f.root.appendingPathComponent("wire-root-directory"))
            let third = try await conversation(registry, snapshot)
            _ = try await registry.bindConversation(third)
            try await registry.bindExecutionRoot(
                HarnessSessionID("ses_c"), ticket: third, directory: otherDirectory)

            let candidates = await registry.automationCreatorCandidates(
                serviceGeneration: first.serviceGeneration)
            #expect(candidates.map { [$0.directory, $0.session.rawValue] } == [
                [snapshot.workingDirectory, "ses_a"],
                [snapshot.workingDirectory, "ses_b"],
                [otherDirectory, "ses_c"],
            ])
            #expect(Set(candidates.map(\.terminalID)) == [
                first.launch.terminalID, second.launch.terminalID, third.launch.terminalID,
            ])
            try await registry.release(first)
            try await registry.release(second)
            try await registry.release(third)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func rootClaimedByTwoTerminalsIsOmittedFromCandidates() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.4.3", sseHold: true)
        let registry = OpenCodeServiceRegistry(hostGeneration: UUID())
        await registry.setRegistrationWindowForTesting(.seconds(5))
        do {
            let snapshot = try f.snapshot()
            let first = try await conversation(registry, snapshot)
            _ = try await registry.bindConversation(first)
            let second = try await conversation(registry, snapshot)
            _ = try await registry.bindConversation(second)
            for ticket in [first, second] {
                try await registry.bindExecutionRoot(
                    HarnessSessionID("ses_shared"), ticket: ticket,
                    directory: snapshot.workingDirectory)
            }

            #expect(await registry.automationCreatorCandidates(
                serviceGeneration: first.serviceGeneration).isEmpty)
            try await registry.release(first)
            try await registry.release(second)
        } catch {
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func zeroRowEnabledSectionStillCarriesItsLiveBoundCreator() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.4.3", sseHold: true)
        let base = try PrivateRuntimeDirectory.prepare(
            at: URL(fileURLWithPath: "/tmp/mhc-\(UUID().uuidString.prefix(8))"))
        let host = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: base))
        do {
            let registry = try #require(await host.openCodeServicesForTesting())
            await registry.setRegistrationWindowForTesting(.seconds(5))
            let terminal = try await host.create(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/cat"],
                environment: ["HOME": base.path, "PATH": "/usr/bin:/bin",
                              "ENV": "", "BASH_ENV": ""],
                workingDirectory: base.path, title: "creator", harness: .shell))
            let snapshot = try f.snapshot()
            let ticket = try await registry.reserveConversation(
                terminalID: terminal.id, surfaceID: UUID(), snapshot: snapshot,
                pinned: nil, at: .now)
            _ = try await registry.bindConversation(ticket)
            let session = HarnessSessionID("ses_zero_row"), directory = snapshot.workingDirectory
            try await registry.bindExecutionRoot(session, ticket: ticket, directory: directory)

            let service = OpenCodeAutomationService(
                hostID: UUID(), hostGeneration: UUID(),
                serviceGeneration: ticket.serviceGeneration, version: "2.4.3",
                serverDirectory: directory)
            let section = OpenCodeAutomationServiceSection(
                service: service, availability: .enabled, rows: [], failure: nil)
            let candidates = await registry.automationCreatorCandidates(
                serviceGeneration: service.serviceGeneration)
            let creators = await host.automationCreatorJumps(
                in: section, scope: .all, candidates: candidates)
            #expect(creators.count == 1)
            #expect(creators.first?.terminalID == terminal.id)
            #expect(creators.first?.session == session)
            #expect(creators.first?.directory == directory)
            try await registry.release(ticket)
        } catch {
            await host.shutdown()
            try? await f.close()
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        await host.shutdown()
        try? await f.close()
        try? FileManager.default.removeItem(at: base)
    }

    @Test func localCreatorsRequireEnabledSuccessAndExactNormalizedScope() async throws {
        let base = try PrivateRuntimeDirectory.prepare(
            at: URL(fileURLWithPath: "/tmp/mhs-\(UUID().uuidString.prefix(8))"))
        let host = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: base))
        do {
            let terminal = try await host.create(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/cat"],
                environment: ["HOME": base.path, "PATH": "/usr/bin:/bin",
                              "ENV": "", "BASH_ENV": ""],
                workingDirectory: base.path, title: "creator", harness: .shell))
            let service = OpenCodeAutomationService(
                hostID: UUID(), hostGeneration: UUID(), serviceGeneration: UUID(),
                version: "2.4.3", serverDirectory: base.path)
            let section = OpenCodeAutomationServiceSection(
                service: service, availability: .enabled, rows: [], failure: nil)
            let project = OpenCodeAutomationJumpTarget(
                terminalID: terminal.id, session: HarnessSessionID("ses_project"),
                directory: "/work/project")
            let nested = OpenCodeAutomationJumpTarget(
                terminalID: terminal.id, session: HarnessSessionID("ses_nested"),
                directory: "/work/project/sub")

            let all = await host.automationCreatorJumps(
                in: section, scope: .all, candidates: [project, nested])
            #expect(all.map(\.session) == [HarnessSessionID("ses_project"),
                                           HarnessSessionID("ses_nested")])
            #expect(await host.automationCreatorJumps(
                in: section, scope: .directory("/work/project/."),
                candidates: [project, nested]).map(\.session)
                == [HarnessSessionID("ses_project")])
            #expect(await host.automationCreatorJumps(
                in: section, scope: .directory("/work/project/../project"),
                candidates: [project, nested]).map(\.session)
                == [HarnessSessionID("ses_project")])
            #expect(await host.automationCreatorJumps(
                in: section, scope: .directory("/work/project/sub"),
                candidates: [project, nested]).map(\.session)
                == [HarnessSessionID("ses_nested")])
            #expect(await host.automationCreatorJumps(
                in: section, scope: .directory("/work"),
                candidates: [project, nested]).isEmpty)
            #expect(await host.automationCreatorJumps(
                in: section, scope: .directory("work/project"),
                candidates: [project, nested]).isEmpty)

            for rejected in [
                OpenCodeAutomationServiceSection(
                    service: service, availability: .disabled, rows: [], failure: nil),
                OpenCodeAutomationServiceSection(
                    service: service, availability: .unsupported(version: "2.3.2"),
                    rows: [], failure: nil),
                OpenCodeAutomationServiceSection(
                    service: service, availability: .unknown, rows: [], failure: nil),
                OpenCodeAutomationServiceSection(
                    service: service, availability: .unknown, rows: [],
                    failure: .unavailable),
                OpenCodeAutomationServiceSection(
                    service: service, availability: .enabled, rows: [],
                    failure: .unavailable),
            ] {
                #expect(await host.automationCreatorJumps(
                    in: rejected, scope: .all, candidates: [project, nested]).isEmpty)
            }

            try await host.terminate(terminal.id)
            try await eventually { await host.sessions().first?.process.isLive == false }
            #expect(await host.automationCreatorJumps(
                in: section, scope: .all, candidates: [project, nested]).isEmpty)
        } catch {
            await host.shutdown()
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        await host.shutdown()
        try? FileManager.default.removeItem(at: base)
    }

    @Test func catalogueSnapshotsCreatorsAfterRowEnrichment() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wire", version: "2.4.3", sseHold: true)
        try Data("[]".utf8).write(to: f.root.appendingPathComponent("wire-automation-list"))
        let base = try PrivateRuntimeDirectory.prepare(
            at: URL(fileURLWithPath: "/tmp/mhc-\(UUID().uuidString.prefix(8))"))
        let host = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: base))
        let gate = CatalogueAssemblyGate()
        var catalogue: Task<OpenCodeAutomationResponse, Never>?
        do {
            let registry = try #require(await host.openCodeServicesForTesting())
            await registry.setRegistrationWindowForTesting(.seconds(5))
            let terminal = try await host.create(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/cat"],
                environment: ["HOME": base.path, "PATH": "/usr/bin:/bin",
                              "ENV": "", "BASH_ENV": ""],
                workingDirectory: base.path, title: "creator", harness: .shell))
            let snapshot = try f.snapshot()
            let ticket = try await registry.reserveConversation(
                terminalID: terminal.id, surfaceID: UUID(), snapshot: snapshot,
                pinned: nil, at: .now)
            _ = try await registry.bindConversation(ticket)
            let before = HarnessSessionID("ses_catalogue_before")
            let after = HarnessSessionID("ses_catalogue_after")
            try await registry.bindExecutionRoot(
                before, ticket: ticket, directory: snapshot.workingDirectory)

            await host.setAutomationSectionEnrichmentBarrierForTesting {
                await gate.arriveAndWait()
            }
            let request = Task { await host.openCodeAutomation(.catalogue(.all)) }
            catalogue = request
            let entered = await gate.waitUntilEntered(until: .now + .seconds(10))
            if entered {
                // The terminal stays live; only the exact lease root moves while
                // the catalogue assembles its rows. A creator snapshot taken
                // before this hop must not survive.
                try await registry.bindExecutionRoot(
                    after, ticket: ticket, directory: snapshot.workingDirectory)
            }
            await gate.release()
            let response = await request.value
            #expect(entered, "catalogue never reached section enrichment")
            let value = try #require(catalogueValue(response))
            let section = try #require(value.services.first)
            #expect(section.availability == .enabled)
            #expect(section.creators.map(\.session) == [after])
            #expect(await host.sessions().first?.process.isLive == true)
            await host.setAutomationSectionEnrichmentBarrierForTesting(nil)
            try await registry.release(ticket)
        } catch {
            await gate.release()
            _ = await catalogue?.value
            await host.setAutomationSectionEnrichmentBarrierForTesting(nil)
            await host.shutdown()
            try? await f.close()
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        await host.shutdown()
        try? await f.close()
        try? FileManager.default.removeItem(at: base)
    }

    private func catalogueValue(_ response: OpenCodeAutomationResponse) -> OpenCodeAutomationCatalogue? {
        guard case .catalogue(let catalogue) = response else { return nil }
        return catalogue
    }

    private actor CatalogueAssemblyGate {
        private var entered = false
        private var released = false
        private var resumption: CheckedContinuation<Void, Never>?

        func arriveAndWait() async {
            entered = true
            guard !released else { return }
            await withCheckedContinuation { resumption = $0 }
        }

        func waitUntilEntered(until deadline: ContinuousClock.Instant) async -> Bool {
            while !entered {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }

        func release() {
            released = true
            resumption?.resume()
            resumption = nil
        }
    }

    private func conversation(
        _ registry: OpenCodeServiceRegistry,
        _ snapshot: OpenCodeServiceSnapshot
    ) async throws -> OpenCodeServiceTicket {
        try await registry.reserveConversation(
            terminalID: TerminalSessionID(), surfaceID: UUID(), snapshot: snapshot,
            pinned: nil, at: .now)
    }

    private func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            if await condition() { return }
            guard ContinuousClock.now < deadline else { throw WaitError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private enum WaitError: Error { case timeout }
}
#endif
