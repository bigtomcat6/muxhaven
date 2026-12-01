#if canImport(Darwin)
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
@testable import MuxHavenHost

/// The destination restoration never decides how the source ends. A native
/// conversation upgraded to a shell/fresh target still uses its exact
/// conversation stop; an already-ended native attempt reuses its durable
/// historical stop without a second client stop or fabricated PTY evidence.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct HostUpgradeConversationDestinationTests {
    private enum FixtureFailure: Error { case capture, timeout }

    private final class Fixture {
        let service: OpenCodeServiceFixture
        let directoryFixture: HostDirectoryFixture
        let base: URL
        let runtimeBase: URL
        let sourceBuild: HostBuildKey
        let targetBuild: HostBuildKey
        let directory: HostDirectoryStore
        let sourceStore: SessionStore
        let sourceRuntime: HostRuntimeRecord
        let targetRuntime: HostRuntimeRecord
        let sourceGeneration: UUID
        let targetGeneration: UUID
        let sourcePolicy: ManagedHostPolicy
        let targetPolicy: ManagedHostPolicy
        let sourceLocal: LocalTerminalHost
        let targetLocal: LocalTerminalHost
        let sourceHost: PersistentTerminalHost
        let targetHost: PersistentTerminalHost

        private init(service: OpenCodeServiceFixture, directoryFixture: HostDirectoryFixture,
                     base: URL, runtimeBase: URL, sourceBuild: HostBuildKey, targetBuild: HostBuildKey,
                     directory: HostDirectoryStore, sourceStore: SessionStore, targetStore: SessionStore,
                     sourceRuntime: HostRuntimeRecord, targetRuntime: HostRuntimeRecord,
                     sourceGeneration: UUID, targetGeneration: UUID,
                     sourcePolicy: ManagedHostPolicy, targetPolicy: ManagedHostPolicy,
                     sourceLocal: LocalTerminalHost, targetLocal: LocalTerminalHost,
                     sourceHost: PersistentTerminalHost, targetHost: PersistentTerminalHost) {
            self.service = service; self.directoryFixture = directoryFixture
            self.base = base; self.runtimeBase = runtimeBase
            self.sourceBuild = sourceBuild; self.targetBuild = targetBuild
            self.directory = directory; self.sourceStore = sourceStore
            self.sourceRuntime = sourceRuntime; self.targetRuntime = targetRuntime
            self.sourceGeneration = sourceGeneration; self.targetGeneration = targetGeneration
            self.sourcePolicy = sourcePolicy; self.targetPolicy = targetPolicy
            self.sourceLocal = sourceLocal; self.targetLocal = targetLocal
            self.sourceHost = sourceHost; self.targetHost = targetHost
        }

        static func make() async throws -> Fixture {
            let service = try OpenCodeServiceFixture.make(version: "2.2.5")
            let directoryFixture = try HostDirectoryFixture()
            let base = try PrivateRuntimeDirectory.prepare(
                at: URL(fileURLWithPath: "/private/tmp/mh-cd-b-" + UUID().uuidString.prefix(8)))
            let runtimeBase = try PrivateRuntimeDirectory.prepare(
                at: URL(fileURLWithPath: "/private/tmp/mh-cd-r-" + UUID().uuidString.prefix(8)))
            do {
                let sourceBuild = try directoryFixture.key()
                let targetBuild = try directoryFixture.key()
                let directory = try directoryFixture.store()
                let sourceCatalogue = try HostServicePaths.managedCatalogueDirectory(
                    namespace: directoryFixture.namespace, build: sourceBuild, base: base)
                let targetCatalogue = try HostServicePaths.managedCatalogueDirectory(
                    namespace: directoryFixture.namespace, build: targetBuild, base: base)
                let sourceStore = try SessionStore(directory: sourceCatalogue, managed: true,
                                                   namespace: directoryFixture.namespace)
                let targetStore = try SessionStore(directory: targetCatalogue, managed: true,
                                                   namespace: directoryFixture.namespace)
                let sourceRuntime = directoryFixture.runtime(key: sourceBuild, hostID: sourceStore.hostID)
                let targetRuntime = directoryFixture.runtime(key: targetBuild, hostID: targetStore.hostID)
                try await directory.register(sourceRuntime)
                try await directory.register(targetRuntime)
                try await directory.activate(sourceBuild, order: directoryFixture.order(),
                                              expectedRevision: 0, explicit: true)
                let sourceGeneration = UUID(), targetGeneration = UUID()
                let sourcePolicy = ManagedHostPolicy(directory: directory, build: sourceBuild,
                    reference: HostReference(hostID: sourceStore.hostID, generation: sourceGeneration),
                    catalogueBase: base)
                let targetPolicy = ManagedHostPolicy(directory: directory, build: targetBuild,
                    reference: HostReference(hostID: targetStore.hostID, generation: targetGeneration),
                    catalogueBase: base)
                try await sourcePolicy.publishExecutingGeneration()
                try await targetPolicy.publishExecutingGeneration()

                let sourceLocal = try Self.makeLocal(service, runtimeBase: runtimeBase,
                                                     generation: sourceGeneration)
                let targetLocal = LocalTerminalHost(
                    configuration: HostConfiguration(shellIntegration: false, runtimeBase: runtimeBase),
                    monitorSession: .shared, generation: targetGeneration, loginShell: "/bin/sh",
                    loginEnvironmentCapture: { _, _, _ in throw FixtureFailure.capture })
                let sourceHost = try PersistentTerminalHost(
                    local: sourceLocal, store: sourceStore, generation: sourceGeneration,
                    policy: sourcePolicy, recoveryValidator: { _, _ in })
                let targetHost = try PersistentTerminalHost(
                    local: targetLocal, store: targetStore, generation: targetGeneration,
                    policy: targetPolicy, recoveryValidator: { _, _ in })
                return Fixture(service: service, directoryFixture: directoryFixture,
                               base: base, runtimeBase: runtimeBase,
                               sourceBuild: sourceBuild, targetBuild: targetBuild,
                               directory: directory, sourceStore: sourceStore,
                               targetStore: targetStore,
                               sourceRuntime: sourceRuntime, targetRuntime: targetRuntime,
                               sourceGeneration: sourceGeneration, targetGeneration: targetGeneration,
                               sourcePolicy: sourcePolicy, targetPolicy: targetPolicy,
                               sourceLocal: sourceLocal, targetLocal: targetLocal,
                               sourceHost: sourceHost, targetHost: targetHost)
            } catch {
                await Self.cleanup(service: service, directoryFixture: directoryFixture,
                                   base: base, runtimeBase: runtimeBase)
                throw error
            }
        }

        private static func makeLocal(_ fixture: OpenCodeServiceFixture, runtimeBase: URL,
                                      generation: UUID) throws -> LocalTerminalHost {
            var environment = fixture.environment
            environment["PATH"] = fixture.root.path + ":/usr/bin:/bin"
            let systemDirectory = fixture.root.appendingPathComponent("system")
            return LocalTerminalHost(
                configuration: HostConfiguration(shellIntegration: false, runtimeBase: runtimeBase),
                monitorSession: .shared, generation: generation, environment: environment,
                loginShell: "/bin/sh",
                loginEnvironmentCapture: { _, _, _ in throw FixtureFailure.capture },
                captureOpenCodeService: { runtime, captureEnvironment, directory in
                    try OpenCodeServiceSnapshot.capture(
                        runtime: runtime, environment: captureEnvironment,
                        workingDirectory: directory, until: .now + .seconds(2),
                        systemDirectory: systemDirectory, preferenceSources: [])
                })
        }

        func activateTarget() async throws {
            try await directory.activate(targetBuild, order: directoryFixture.order(),
                                          expectedRevision: try await directory.snapshot().revision,
                                          explicit: true)
        }

        func close() async {
            let live = await targetLocal.sessions().filter(\.process.isLive).map(\.id)
            if !live.isEmpty { try? await targetHost.terminateForQuit(live) }
            await targetHost.shutdown()
            await sourceHost.shutdown()
            await Self.cleanup(service: service, directoryFixture: directoryFixture,
                               base: base, runtimeBase: runtimeBase)
        }

        private static func cleanup(service: OpenCodeServiceFixture,
                                    directoryFixture: HostDirectoryFixture,
                                    base: URL, runtimeBase: URL) async {
            directoryFixture.remove()
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: runtimeBase)
            _ = service
        }
    }

    private func reviewedPlan(_ fixture: Fixture, recordID: SessionRecordID,
                              restoration: HostRestoration) async throws -> HostUpgradePlan {
        let context = try await fixture.sourceHost.reviewForUpgrade(
            recordID: recordID, restoration: restoration)
        let route = try #require(await fixture.sourcePolicy.route(recordID: recordID))
        let plan = HostUpgradePlan(id: UUID(), route: route,
                                   target: fixture.targetBuild, context: context)
        try await fixture.directory.reserveUpgrade(plan)
        try await fixture.directory.advance(
            HostUpgradeStatus(id: plan.id, phase: .endingSource,
                              source: route.current, target: nil, issue: nil),
            expected: .prepared)
        _ = try await fixture.directory.admitSourceEnd(plan)
        return plan
    }

    private func importTarget(_ fixture: Fixture, plan: HostUpgradePlan,
                              receipt: HostSourceEndReceipt) async throws -> TerminalSession {
        try await fixture.directory.advance(
            HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                              source: plan.route.current, target: nil, issue: nil),
            expected: .endingSource)
        try await fixture.activateTarget()
        try await fixture.directory.advance(
            HostUpgradeStatus(id: plan.id, phase: .importingTarget,
                              source: plan.route.current, target: nil, issue: nil),
            expected: .sourceEnded)
        let status = try await fixture.targetHost.importForUpgrade(
            .ended(receipt), operationID: plan.id)
        #expect(status.phase == .committed)
        let targetID = try #require(status.target?.terminalID)
        return try #require(await fixture.targetHost.sessions().first { $0.id == targetID })
    }

    @Test(arguments: ["shell", "fresh"])
    func nativeConversationEndsThroughItsStopForEveryPTYDestination(kind: String) async throws {
        let fixture = try await Fixture.make()
        do {
            let source = try await fixture.sourceHost.createConversation(
                .init(workingDirectory: fixture.service.root.path))
            let recordID = try #require(source.recordID)
            let route = try #require(await fixture.sourcePolicy.route(recordID: recordID))
            let destination: HostRestoration = kind == "shell"
                ? .shell(directory: source.workingDirectory)
                : .freshHarness(.shell, directory: source.workingDirectory, configuration: nil)
            let plan = try await reviewedPlan(fixture, recordID: recordID, restoration: destination)

            let receipt = try await fixture.sourceHost.endForUpgrade(plan)

            #expect(receipt.sourceSurface == OpenCodeSurface.conversation)
            #expect(receipt.context.restoration == destination)
            let stop = try #require(receipt.conversationStop)
            #expect(stop.identity.purpose == .upgrade)
            #expect(stop.identity.operationID == plan.id)
            #expect(stop.identity.terminal == route.current)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            #expect(try fixture.sourceStore.isAttemptTransferred(terminalID: source.id))
            // A conversation end never fabricates ordinary PTY evidence.
            #expect(try !fixture.sourceStore.hasObservedProcessEnd(
                recordID: recordID, terminalID: source.id, host: route.current.host))
            #expect(await fixture.sourceLocal.surfaceSession(source.id)?.process.isLive != true)
            #expect(try await fixture.sourceHost.endForUpgrade(plan) == receipt)

            let imported = try await importTarget(fixture, plan: plan, receipt: receipt)
            #expect(imported.recordID == recordID)
            #expect(imported.id != source.id)
            #expect(imported.surface == nil)
            #expect(imported.harness == HarnessKind.shell)
            #expect(await fixture.targetLocal.surfaceSession(imported.id)?.process.isLive == true)
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
    }

    @Test func alreadyEndedNativeReusesItsHistoricalStopAfterSameHostRestart() async throws {
        let fixture = try await Fixture.make()
        do {
            let source = try await fixture.sourceHost.createConversation(
                .init(workingDirectory: fixture.service.root.path))
            let recordID = try #require(source.recordID)
            let route = try #require(await fixture.sourcePolicy.route(recordID: recordID))
            try await fixture.sourceHost.terminate(source.id)
            let stop = try #require(try fixture.sourceStore.confirmedConversationEnd(
                recordID: recordID, terminal: route.current))
            #expect(stop.identity.purpose == .userEnd)
            await fixture.sourceHost.shutdown()

            // The same Host identity restarted with a new executing generation.
            // The route and the ended attempt keep their original generation.
            let restartGeneration = UUID()
            let restartLocal = LocalTerminalHost(
                configuration: HostConfiguration(shellIntegration: false,
                                                 runtimeBase: fixture.runtimeBase),
                monitorSession: .shared, generation: restartGeneration, loginShell: "/bin/sh",
                loginEnvironmentCapture: { _, _, _ in throw FixtureFailure.capture })
            let restartPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.sourceBuild,
                reference: HostReference(hostID: fixture.sourceStore.hostID,
                                         generation: restartGeneration),
                catalogueBase: fixture.base)
            let restarted = try PersistentTerminalHost(
                local: restartLocal, store: fixture.sourceStore,
                generation: restartGeneration, policy: restartPolicy,
                recoveryValidator: { _, _ in })
            do {
                let context = try await restarted.reviewForUpgrade(
                    recordID: recordID, restoration: .shell(directory: source.workingDirectory))
                let plan = HostUpgradePlan(id: UUID(), route: route,
                                           target: fixture.targetBuild, context: context)
                try await fixture.directory.reserveUpgrade(plan)
                try await fixture.directory.advance(
                    HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                      source: route.current, target: nil, issue: nil),
                    expected: .prepared)
                _ = try await fixture.directory.admitSourceEnd(plan)

                let receipt = try await restarted.endForUpgrade(plan)

                #expect(receipt.sourceSurface == OpenCodeSurface.conversation)
                #expect(receipt.conversationStop == stop)
                #expect(receipt.context.restoration == context.restoration)
                #expect(await restarted.originalEndSubmissionCount == 0)
                #expect(try fixture.sourceStore.conversationStopIntent(
                    allocationID: stop.identity.allocationID, operationID: plan.id,
                    purpose: .upgrade) == nil)
                #expect(try !fixture.sourceStore.hasObservedProcessEnd(
                    recordID: recordID, terminalID: source.id, host: route.current.host))
                #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
                #expect(try fixture.sourceStore.isAttemptTransferred(terminalID: source.id))
                #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)

                let imported = try await importTarget(fixture, plan: plan, receipt: receipt)
                #expect(imported.recordID == recordID)
                #expect(imported.surface == nil)
                #expect(imported.harness == HarnessKind.shell)
            } catch {
                await restarted.shutdown()
                await fixture.close()
                throw error
            }
            await restarted.shutdown()
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
    }

    @Test func endedNativeWithoutItsDurableStopCannotIssueAReceipt() async throws {
        let fixture = try await Fixture.make()
        do {
            let source = try await fixture.sourceHost.createConversation(
                .init(workingDirectory: fixture.service.root.path))
            let recordID = try #require(source.recordID)
            let route = try #require(await fixture.sourcePolicy.route(recordID: recordID))
            try await fixture.sourceHost.terminate(source.id)
            let stop = try #require(try fixture.sourceStore.confirmedConversationEnd(
                recordID: recordID, terminal: route.current))
            // Remove the local durable stop while the ended attempt, cleanup
            // and directory route remain. Absence is not proof.
            try fixture.sourceStore.execute(
                "DELETE FROM conversation_stop_receipts WHERE allocation_id = ? AND operation_id = ? AND purpose = ?",
                [.text(stop.identity.allocationID.uuidString),
                 .text(stop.identity.operationID.uuidString),
                 .text(stop.identity.purpose.rawValue)])

            await #expect(throws: (any Error).self) {
                _ = try await fixture.sourceHost.reviewForUpgrade(
                    recordID: recordID, restoration: .shell(directory: source.workingDirectory))
            }
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
    }
}
#endif