#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

private func retirement(
    _ results: [HostRetirementResult], for key: HostBuildKey
) -> HostRetirementResult? {
    results.first {
        switch $0 {
        case .retired(let value), .deferred(let value, _): value == key
        }
    }
}

private func expectDeferred(_ result: HostRetirementResult?,
                            _ key: HostBuildKey,
                            _ issue: HostLifecycleIssue,
                            sourceLocation: SourceLocation = #_sourceLocation) {
    guard let result else {
        Issue.record("Missing retirement result for \(key.rawValue)", sourceLocation: sourceLocation)
        return
    }
    switch result {
    case .retired(let value):
        Issue.record("Expected deferred \(key.rawValue), got retired \(value.rawValue)",
                     sourceLocation: sourceLocation)
    case .deferred(let value, let actual):
        #expect(value == key, sourceLocation: sourceLocation)
        #expect(actual == issue, sourceLocation: sourceLocation)
    }
}

private func expectRetired(_ result: HostRetirementResult?,
                           _ key: HostBuildKey,
                           sourceLocation: SourceLocation = #_sourceLocation) {
    guard let result else {
        Issue.record("Missing retirement result for \(key.rawValue)", sourceLocation: sourceLocation)
        return
    }
    switch result {
    case .retired(let value):
        #expect(value == key, sourceLocation: sourceLocation)
    case .deferred(let value, let issue):
        Issue.record("Expected retired \(key.rawValue), got deferred \(value.rawValue) \(issue.rawValue)",
                     sourceLocation: sourceLocation)
    }
}

/// The parallel full-suite start-up burst can briefly retain an external
/// description of the original runtime lock after the fixture Host exits.
/// Phase 1 proved that this contention defers reconciliation without service
/// effects until the independent description is released. A healthy run is
/// immediate; only a failing run waits here. The bound matches the Host
/// package's progress deadline and is not tuned to expected latency.
private let retirementProgressDeadline = Duration.seconds(30)

/// Acquire the original lock. Only observed lock contention is retried;
/// missing or unsafe identities are real failures and are rethrown
/// immediately.
private func acquireReleasedOriginalLock(
    paths: HostServicePaths
) async throws -> HostServiceOwnership {
    let deadline = ContinuousClock.now + retirementProgressDeadline
    while true {
        do {
            return try HostServiceOwnership.acquireExistingForRetirement(paths: paths)
        } catch HostServiceOwnershipError.originalLockHeld {
            guard ContinuousClock.now < deadline else {
                throw HostServiceOwnershipError.originalLockHeld
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Observe the read-only lock state until an external holder releases it. A
/// missing, unsafe or unreadable lock is returned immediately so the caller's
/// exact assertion fails instead of waiting for non-contention evidence.
private func observeReleasedOriginalLock(
    paths: HostServicePaths
) async throws -> MaintenanceOwnershipProbe {
    let deadline = ContinuousClock.now + retirementProgressDeadline
    while true {
        let state = MaintenanceOwnershipProbe.observe(paths)
        guard state == .held, ContinuousClock.now < deadline else { return state }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostRetirementTests {
    @Test func endedScreenAttachmentDefersRetirement() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let attachment = try await fixture.sourceHost.attach(terminal.id)
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            let before = try fixture.sourceStore.count()

            let first = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(first, for: fixture.sourceKey),
                           fixture.sourceKey, .cleanupIncomplete)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceKey }?.phase == .retiring)
            #expect(try fixture.sourceStore.count() == before)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
            #expect(!(await probe.removals()).contains(fixture.sourceKey))

            // The active target is not blocked by the deferred old owner.
            let active = try await fixture.createTargetTerminal()
            #expect(active.process.isLive)
            try await fixture.targetHost.terminateForQuit([active.id])

            await fixture.sourceHost.detach(attachment.id)
            let second = await controller.retireEligibleRuntimes()
            expectRetired(retirement(second, for: fixture.sourceKey), fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceKey }?.phase == .retired)
            #expect(try fixture.sourceStore.count() == before)
            #expect(!FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func pendingCleanupDefersRetirement() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.activateTarget()
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)

            let pending = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(pending, for: fixture.sourceKey),
                           fixture.sourceKey, .cleanupIncomplete)
            #expect(try await fixture.directory.retirement(
                hostID: fixture.sourceRuntime.hostID) == nil)
            #expect(!(await probe.removals()).contains(fixture.sourceKey))

            try await fixture.sourceHost.terminateForQuit([terminal.id])
            await fixture.sourceHost.setManagedRetirementPostReceiptBarrierForTesting {
                throw TerminalHostError.launchFailed(
                    HostLifecycleIssue.cleanupIncomplete.rawValue)
            }
            let failedCleanup = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(failedCleanup, for: fixture.sourceKey),
                           fixture.sourceKey, .cleanupIncomplete)
            #expect(try await fixture.directory.retirement(
                hostID: fixture.sourceRuntime.hostID) != nil)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceKey }?.phase == .retiring)
            #expect(!(await probe.removals()).contains(fixture.sourceKey))

            await fixture.sourceHost.setManagedRetirementPostReceiptBarrierForTesting(nil)
            let resumed = await controller.retireEligibleRuntimes()
            expectRetired(retirement(resumed, for: fixture.sourceKey), fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceKey }?.phase == .retired)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func newGenerationInvalidatesRetirementReceipt() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let construction = MaintenanceConstruction()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let sourceReference = HostReference(
                hostID: fixture.sourceRuntime.hostID,
                generation: fixture.sourceGeneration)
            let receipt = try await fixture.sourceHost.prepareRetirement(
                expected: sourceReference)
            #expect(try await fixture.directory.retirement(
                hostID: fixture.sourceRuntime.hostID) == receipt)

            // The same HostID restarts with another executing generation. The
            // saved receipt names G1 and cannot authorize removing G2's bundle.
            let newGeneration = UUID()
            let restarted = try fixture.makeReplacementHost(
                for: fixture.sourceKey, store: fixture.sourceStore,
                generation: newGeneration, construction: construction)
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                hostOverrides: [fixture.sourceKey: restarted])
            let controller = fixture.controller(script, probe: probe)

            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .wrongOwner)
            #expect(try await fixture.directory.retirement(
                hostID: fixture.sourceRuntime.hostID) == receipt)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
            #expect(!(await probe.removals()).contains(fixture.sourceKey))
        } catch {
            if await construction.shutdownJoined() {
                await fixture.shutdown()
            } else {
                fixture.retainForUnresolvedOwnership(construction)
                Issue.record("Replacement cleanup join was inconclusive; retained owners and \(fixture.root.path)")
            }
            throw error
        }
        guard await construction.shutdownJoined() else {
            fixture.retainForUnresolvedOwnership(construction)
            Issue.record("Replacement cleanup join was inconclusive; retained owners and \(fixture.root.path)")
            return
        }
        await fixture.shutdown()
    }

    @Test func unregisterFailurePreservesRuntimeFiles() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(serviceStatus: .enabled,
                                           unregisterResult: .enabled)
            let controller = fixture.controller(script, probe: probe)

            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .cleanupIncomplete)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
            #expect(!(await probe.removals()).contains(fixture.sourceKey))
            let services = await probe.serviceActions()
            #expect(services.contains { $0.0 == .status && $0.1 == fixture.sourceKey })
            #expect(services.contains { $0.0 == .unregister && $0.1 == fixture.sourceKey })
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func alreadyRemovedBundleStillRequiresUnmappedEvidence() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let probe = MaintenanceProbe()
            let removing = fixture.controller(
                MaintenanceScript(mapping: .mapped), probe: probe)
            let first = await removing.retireEligibleRuntimes()
            expectDeferred(retirement(first, for: fixture.sourceKey),
                           fixture.sourceKey, .cleanupIncomplete)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))

            // A crash after the bundle deletion is not completion: the absent
            // executable cannot produce a verified service status or a fresh
            // publication identity. Retain the deferred cleanup debt.
            try FileManager.default.removeItem(at: fixture.sourceVerified.published.bundleURL)
            let mappedAgain = await removing.retireEligibleRuntimes()
            expectDeferred(retirement(mappedAgain, for: fixture.sourceKey),
                           fixture.sourceKey, .unavailable)

            let released = fixture.controller(probe: probe)
            let final = await released.retireEligibleRuntimes()
            expectDeferred(retirement(final, for: fixture.sourceKey),
                           fixture.sourceKey, .unavailable)
            #expect(!(await probe.removals()).contains(fixture.sourceKey))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func idleRuntimeLockIsNotMappingProof() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(mapping: .unmapped, proofValid: false)
            let controller = fixture.controller(script, probe: probe)

            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .cleanupIncomplete)
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unreachableNewGenerationBlocksUnregister() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            _ = try await fixture.sourceHost.prepareRetirement(expected: reference)

            // A newer generation holds the original instance lock. It is not
            // reachable through the scripted peer boundary, so only the guard
            // can refuse unregistration.
            let newerOwner = try HostServiceOwnership(paths: fixture.paths(for: fixture.sourceKey))
            withExtendedLifetime(newerOwner) {}

            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.sourceKey])
            let controller = fixture.controller(script, probe: probe)
            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .unavailable)
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
            withExtendedLifetime(newerOwner) {}
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func generationChangesBeforeUnregisterDefers() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let construction = MaintenanceConstruction()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            _ = try await fixture.sourceHost.prepareRetirement(expected: reference)

            let newGeneration = UUID()
            let restarted = try fixture.makeReplacementHost(
                for: fixture.sourceKey, store: fixture.sourceStore,
                generation: newGeneration, construction: construction)
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                hostOverrides: [fixture.sourceKey: restarted])
            let controller = fixture.controller(script, probe: probe)

            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .wrongOwner)
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            if await construction.shutdownJoined() {
                await fixture.shutdown()
            } else {
                fixture.retainForUnresolvedOwnership(construction)
                Issue.record("Replacement cleanup join was inconclusive; retained owners and \(fixture.root.path)")
            }
            throw error
        }
        guard await construction.shutdownJoined() else {
            fixture.retainForUnresolvedOwnership(construction)
            Issue.record("Replacement cleanup join was inconclusive; retained owners and \(fixture.root.path)")
            return
        }
        await fixture.shutdown()
    }

    @Test func persistedGenerationChangeAtPreUnregisterBoundaryDefers() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            _ = try await fixture.sourceHost.prepareRetirement(expected: reference)
            let replacement = HostReference(hostID: fixture.sourceRuntime.hostID,
                                            generation: UUID())
            let gate = MaintenancePeerGate()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey],
                serviceStatus: .enabled,
                unregisterResult: .notRegistered,
                mapping: .unmapped,
                proofValid: true,
                gatedSignatureVerification: 4,
                signatureGate: gate)
            let controller = fixture.controller(script, probe: probe)
            let running = Task { await controller.retireEligibleRuntimes() }
            do {
                try await gate.waitUntilEntered()
                // The unregister service authentication is suspended after the
                // status command and the earlier persisted-generation check.
                // Change only this runtime's durable generation (no replacement
                // owner is installed) and require a refusal at the guarded
                // pre-unregister boundary.
                try fixture.executeDirectorySQL(
                    "UPDATE runtimes SET executing_generation = '\(replacement.generation.uuidString)' "
                        + "WHERE key = '\(fixture.sourceKey.rawValue)'")
                await gate.release()
                let results = await running.value
                expectDeferred(retirement(results, for: fixture.sourceKey),
                               fixture.sourceKey, .wrongOwner)
            } catch {
                await gate.release()
                _ = await running.result
                await fixture.shutdown()
                throw error
            }
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(await probe.serviceActions(for: fixture.sourceKey)
                .contains { $0.0 == .status })
            #expect(!(await probe.serviceActions(for: fixture.sourceKey)
                .contains { $0.0 == .unregister }))
            #expect(try await fixture.directory.executingGeneration(
                build: fixture.sourceKey) == replacement)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func absentBundleStillRequiresServiceAndGuardProof() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            _ = try await fixture.sourceHost.prepareRetirement(expected: reference)
            try FileManager.default.removeItem(at: fixture.sourceVerified.published.bundleURL)

            let probe = MaintenanceProbe()
            let script = MaintenanceScript(serviceStatus: .enabled,
                                           mapping: .unmapped,
                                           proofValid: true)
            let controller = fixture.controller(script, probe: probe)
            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .unavailable)
            #expect(await probe.serviceActions(for: fixture.sourceKey).isEmpty)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementReceiptAloneIsNotFullCleanup() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            let receipt = try await fixture.sourceHost.prepareRetirement(expected: reference)
            #expect(try await fixture.directory.retirement(
                hostID: fixture.sourceRuntime.hostID) == receipt)

            let probe = MaintenanceProbe()
            let script = MaintenanceScript(serviceStatus: .enabled,
                                           unregisterResult: .notRegistered,
                                           mapping: .unmapped,
                                           proofValid: false)
            let controller = fixture.controller(script, probe: probe)
            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .cleanupIncomplete)
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 1)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func originalGuardHeldFromUnregisterThroughRemoval() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey],
                serviceStatus: .enabled,
                unregisterResult: .notRegistered,
                mapping: .unmapped,
                proofValid: true)
            let controller = fixture.controller(script, probe: probe)

            let results = await controller.retireEligibleRuntimes()
            expectRetired(retirement(results, for: fixture.sourceKey), fixture.sourceKey)
            #expect(!results.contains { result in
                if case .retired(let key) = result { return key == fixture.targetKey }
                return false
            })

            // The guard is released only after the deletion returns. A full
            // parallel run can briefly retain an external description of the
            // same lock, so wait only for that contention before recording the
            // successful reacquisition.
            let released = try await acquireReleasedOriginalLock(
                paths: fixture.paths(for: fixture.sourceKey))
            probe.recordEvent("release")
            withExtendedLifetime(released) {}

            let events = await probe.events()
            let guardIndex = try #require(events.firstIndex(of: "retirement-guard"))
            let receiptIndex = try #require(events.firstIndex(of: "receipt"))
            let unregisterIndex = try #require(events.firstIndex(of: "unregister"))
            let proofIndex = try #require(events.firstIndex(of: "proof"))
            let removeIndex = try #require(events.firstIndex(of: "remove"))
            let releaseIndex = try #require(events.firstIndex(of: "release"))
            #expect(receiptIndex < guardIndex)
            #expect(guardIndex < unregisterIndex)
            #expect(unregisterIndex < proofIndex)
            #expect(proofIndex < removeIndex)
            #expect(removeIndex < releaseIndex)
            #expect(events.contains("unregister-original-lock-held"))
            #expect(events.contains("proof-original-lock-held"))
            #expect(await probe.removeCount(for: fixture.sourceKey) == 1)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.targetKey }?.phase == .active)
            #expect(FileManager.default.fileExists(
                atPath: fixture.targetVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func lockReplacementDuringUnregisterAuthenticationDefersBeforeEffect() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let gate = MaintenancePeerGate()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey],
                serviceStatus: .enabled,
                unregisterResult: .notRegistered,
                mapping: .unmapped,
                proofValid: true,
                gatedSignatureVerification: 4,
                signatureGate: gate)
            let controller = fixture.controller(script, probe: probe)
            let running = Task { await controller.retireEligibleRuntimes() }
            do {
                try await gate.waitUntilEntered()
                // The unregister service authentication is suspended after the
                // guard's earlier checks. Replacing the named lock must be
                // rejected at the final effect boundary, before the runner.
                try fixture.replaceNamedOriginalLock(for: fixture.sourceKey)
                await gate.release()
                let results = await running.value
                expectDeferred(retirement(results, for: fixture.sourceKey),
                               fixture.sourceKey, .unavailable)
            } catch {
                await gate.release()
                _ = await running.result
                await fixture.shutdown()
                throw error
            }
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func directoryReplacementDuringDeletionAuthenticationDefersBeforeRemoval() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let gate = MaintenancePeerGate()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey],
                serviceStatus: .enabled,
                unregisterResult: .notRegistered,
                mapping: .unmapped,
                proofValid: true,
                gatedSignatureVerification: 6,
                signatureGate: gate)
            let controller = fixture.controller(script, probe: probe)
            let running = Task { await controller.retireEligibleRuntimes() }
            do {
                try await gate.waitUntilEntered()
                // Deletion authentication is suspended inside the proof action.
                // Replacing the whole runtime directory at the original path
                // must be rejected immediately before removeItem.
                try fixture.replaceRuntimeDirectory(for: fixture.sourceKey)
                await gate.release()
                let results = await running.value
                expectDeferred(retirement(results, for: fixture.sourceKey),
                               fixture.sourceKey, .unavailable)
            } catch {
                await gate.release()
                _ = await running.result
                await fixture.shutdown()
                throw error
            }
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 1)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func mappingAdmissionIsExcludedThroughDeletionAuthentication() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let gate = MaintenancePeerGate()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey],
                serviceStatus: .enabled,
                unregisterResult: .notRegistered,
                mapping: .unmapped,
                proofValid: true,
                gatedSignatureVerification: 6,
                signatureGate: gate)
            let controller = fixture.controller(script, probe: probe)
            let running = Task { await controller.retireEligibleRuntimes() }
            do {
                try await gate.waitUntilEntered()
                // The deletion proof is active and the action is suspended in
                // authentication. A competing mapping admission must be refused
                // until the proof releases its exclusion after the action.
                #expect(probe.mapping.isExcluded(fixture.sourceKey))
                #expect(probe.mapping.admit(fixture.sourceKey) == .rejected)
                #expect(probe.mapping.rejectionCount() == 1)
                await gate.release()
                let results = await running.value
                expectRetired(retirement(results, for: fixture.sourceKey),
                              fixture.sourceKey)
            } catch {
                await gate.release()
                _ = await running.result
                await fixture.shutdown()
                throw error
            }
            #expect(probe.mapping.admit(fixture.sourceKey) == .admitted)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 1)
            #expect(!FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func mappingProofExpiresBeforeDeleteDefers() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey],
                mapping: .unmapped,
                proofValid: true,
                proofExpiresBeforeDelete: true)
            let controller = fixture.controller(script, probe: probe)

            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .cleanupIncomplete)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func missingOriginalLockIsNotRecreated() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            _ = try await fixture.sourceHost.prepareRetirement(expected: reference)
            let paths = try fixture.paths(for: fixture.sourceKey)
            try FileManager.default.removeItem(at: paths.directory)
            #expect(try HostServicePaths.managedExisting(
                namespace: fixture.namespace, build: fixture.sourceKey,
                base: fixture.runtimeBase) == nil)

            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.formerKey])
            let controller = fixture.controller(script, probe: probe)
            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .unavailable)
            #expect(!FileManager.default.fileExists(atPath: paths.directory.path))
            #expect(await probe.serviceActions(for: fixture.sourceKey).isEmpty)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func missingExecutingGenerationDefersBeforeUnregister() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            let receipt = try await fixture.sourceHost.prepareRetirement(expected: reference)
            #expect(try await fixture.directory.executingGeneration(
                build: fixture.sourceKey) == reference)
            try fixture.executeDirectorySQL(
                "UPDATE runtimes SET executing_generation = NULL WHERE key = '\(fixture.sourceKey.rawValue)'")
            #expect(try await fixture.directory.executingGeneration(
                build: fixture.sourceKey) == nil)

            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.formerKey])
            let controller = fixture.controller(script, probe: probe)
            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .wrongOwner)
            #expect(try await fixture.directory.retirement(
                hostID: fixture.sourceRuntime.hostID) == receipt)
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unknownMappingProductionPolicyAlwaysDefers() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            let receipt = try await fixture.sourceHost.prepareRetirement(expected: reference)
            let probe = MaintenanceProbe()
            let deployment = fixture.deploymentWithProductionProof(
                MaintenanceScript(), probe: probe)

            let result = await deployment.retire(
                fixture.sourceRuntime, receipt: receipt, directory: fixture.directory)
            #expect(result == .deferred(fixture.sourceKey, .cleanupIncomplete))
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func replacementDuringDeletionAuthorityAwaitDefersBeforeRemoval() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            let receipt = try await fixture.sourceHost.prepareRetirement(expected: reference)
            let probe = MaintenanceProbe()
            let gate = MaintenancePeerGate()
            let deployment = fixture.deployment(
                MaintenanceScript(serviceStatus: .notRegistered,
                                  mapping: .unmapped, proofValid: true),
                probe: probe)
            await deployment.setDeletionAuthorityBoundaryForTesting {
                try? await gate.arriveAndWait()
            }

            let running = Task {
                await deployment.retire(fixture.sourceRuntime, receipt: receipt,
                                        directory: fixture.directory)
            }
            do {
                try await gate.waitUntilEntered()
                // The authenticated tree was captured before this authority
                // await. Replace it at the same path while the callback is held.
                try fixture.replacePublishedBundleCopy(for: fixture.sourceKey)
            } catch {
                await gate.release()
                _ = await running.value
                throw error
            }
            await gate.release()

            let result = await running.value
            expectDeferred(result, fixture.sourceKey, .invalidRuntime)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func replacementCleanupTimeoutRetainsActorsAndRoot() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let construction = MaintenanceConstruction()
        let gate = MaintenancePeerGate()
        var cleanup: Task<Bool, Never>?
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            _ = try fixture.makeReplacementHost(
                for: fixture.sourceKey, store: fixture.sourceStore,
                generation: UUID(), construction: construction)
            construction.setShutdownBarrierForTesting {
                try? await gate.arriveAndWait()
            }
            let caller = Task {
                let joined = await construction.shutdownJoined(timeout: .milliseconds(200))
                if joined { await fixture.shutdown() }
                return joined
            }
            cleanup = caller
            try await gate.waitUntilEntered()
            #expect(await caller.value == false)
            // The actual caller must not delete through a non-positive join.
            #expect(construction.retainedOwnerCount() == 1)
            #expect(FileManager.default.fileExists(atPath: fixture.root.path))

            await gate.release()
            await construction.waitUntilShutdownCompleted()
            guard construction.retainedOwnerCount() == 0 else {
                fixture.retainForUnresolvedOwnership(construction)
                Issue.record("Replacement shutdown did not complete; retained owners and \(fixture.root.path)")
                return
            }
            await fixture.shutdown()
            #expect(!FileManager.default.fileExists(atPath: fixture.root.path))
        } catch {
            await gate.release()
            if let cleanup { _ = await cleanup.value }
            if await construction.shutdownJoined() {
                await fixture.shutdown()
            } else {
                fixture.retainForUnresolvedOwnership(construction)
                Issue.record("Replacement cleanup join was inconclusive; retained owners and \(fixture.root.path)")
            }
            throw error
        }
    }

    @Test func cancelledReplacementCleanupWaiterRetainsActorsAndRoot() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let construction = MaintenanceConstruction()
        let gate = MaintenancePeerGate()
        var cleanup: Task<Bool, Never>?
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            _ = try fixture.makeReplacementHost(
                for: fixture.sourceKey, store: fixture.sourceStore,
                generation: UUID(), construction: construction)
            construction.setShutdownBarrierForTesting {
                try? await gate.arriveAndWait()
            }
            let caller = Task {
                let joined = await construction.shutdownJoined(timeout: .seconds(5))
                if joined { await fixture.shutdown() }
                return joined
            }
            cleanup = caller
            try await gate.waitUntilEntered()
            caller.cancel()
            // Keep the shutdown barrier held through the false waiter result and
            // the retention assertions. A cancelled waiter is not cleanup
            // evidence, so the owners and root must remain until the same
            // shutdown operation actually completes.
            #expect(await caller.value == false)
            #expect(construction.retainedOwnerCount() == 1)
            #expect(FileManager.default.fileExists(atPath: fixture.root.path))

            await gate.release()
            await construction.waitUntilShutdownCompleted()
            guard construction.retainedOwnerCount() == 0 else {
                fixture.retainForUnresolvedOwnership(construction)
                Issue.record("Replacement shutdown did not complete; retained owners and \(fixture.root.path)")
                return
            }
            await fixture.shutdown()
            #expect(!FileManager.default.fileExists(atPath: fixture.root.path))
        } catch {
            await gate.release()
            if let cleanup { _ = await cleanup.value }
            if await construction.shutdownJoined() {
                await fixture.shutdown()
            } else {
                fixture.retainForUnresolvedOwnership(construction)
                Issue.record("Replacement cleanup join was inconclusive; retained owners and \(fixture.root.path)")
            }
            throw error
        }
    }

    @Test func replacementPublicationBeforeUnregisterDefers() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey],
                serviceStatus: .enabled,
                mapping: .unmapped,
                proofValid: true,
                serviceReplacesPublicationBeforeStatusReply: true)
            let controller = fixture.controller(script, probe: probe)

            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .invalidRuntime)
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func absentBundleWithUnavailableServiceIsDeferred() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            _ = try await fixture.sourceHost.prepareRetirement(expected: reference)
            try FileManager.default.removeItem(at: fixture.sourceVerified.published.bundleURL)

            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey],
                serviceStatus: .unavailable,
                mapping: .unmapped,
                proofValid: true)
            let controller = fixture.controller(script, probe: probe)
            let results = await controller.retireEligibleRuntimes()
            expectDeferred(retirement(results, for: fixture.sourceKey),
                           fixture.sourceKey, .unavailable)
            #expect(await probe.serviceActions(for: fixture.sourceKey).isEmpty)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func reconciliationRequiresAffirmativeServiceAndProof() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            let receipt = try await fixture.sourceHost.prepareRetirement(expected: reference)
            let paths = try fixture.paths(for: fixture.sourceKey)
            let probe = MaintenanceProbe()
            let enabled = fixture.deployment(
                MaintenanceScript(serviceStatus: .enabled), probe: probe)

            let deferred = await enabled.reconcileRetirement(
                fixture.sourceRuntime, receipt: receipt, directory: fixture.directory)
            #expect(deferred == .deferred(fixture.sourceKey, .cleanupIncomplete))
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))

            // A full parallel run can briefly retain an external description of
            // the original lock. Require that observed contention to clear,
            // then invoke the single production pass. Any other lock state or
            // an unavailable result fails without retry.
            #expect(try await observeReleasedOriginalLock(paths: paths) == .free)
            let clear = fixture.deployment(MaintenanceScript(), probe: probe)
            let reconciled = await clear.reconcileRetirement(
                fixture.sourceRuntime, receipt: receipt, directory: fixture.directory)
            #expect(reconciled == .retired(fixture.sourceKey))
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))

            // An absent executable cannot produce a verified service status;
            // this read-only reconciliation stays deferred and does not delete.
            try FileManager.default.removeItem(at: fixture.sourceVerified.published.bundleURL)
            let absent = await clear.reconcileRetirement(
                fixture.sourceRuntime, receipt: receipt, directory: fixture.directory)
            #expect(absent == .deferred(fixture.sourceKey, .unavailable))
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func mappedResourceDefersRetirementUntilUnmapped() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let probe = MaintenanceProbe()
            let mappedController = fixture.controller(
                MaintenanceScript(mapping: .mapped), probe: probe)

            let blocked = await mappedController.retireEligibleRuntimes()
            expectDeferred(retirement(blocked, for: fixture.sourceKey),
                           fixture.sourceKey, .cleanupIncomplete)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
            #expect(!(await probe.removals()).contains(fixture.sourceKey))

            let unmappedController = fixture.controller(probe: probe)
            let released = await unmappedController.retireEligibleRuntimes()
            expectRetired(retirement(released, for: fixture.sourceKey),
                          fixture.sourceKey)
            #expect(!FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
            #expect((await probe.removals()).contains(fixture.sourceKey))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// The opposite ordering is fenced by the committed retiring phase: once
    /// admission wins, a review preparation cannot claim that runtime as target.
    @Test func retirementAdmissionBeforeClaimRejectsRetiringTarget() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let review = try await fixture.maintenanceReview()
            let revision = try await fixture.directory.snapshot().revision
            let reference = HostReference(hostID: fixture.targetRuntime.hostID,
                                          generation: fixture.targetGeneration)
            try await fixture.directory.beginRetirement(reference,
                                                        expectedRevision: revision)
            let retiring = try await fixture.directory.snapshot()
            #expect(retiring.runtimes.first { $0.key == fixture.targetKey }?.phase
                == .retiring)
            await #expect(throws: (any Error).self) {
                _ = try await fixture.directory.claimMaintenance(
                    review, driverID: UUID())
            }
            #expect(try await fixture.directory.maintenance() == nil)
            #expect(try await fixture.directory.snapshot().revision
                == retiring.revision)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func snapshotFailureIsNotEmptySuccess() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            // A failed candidate read must not be indistinguishable from an
            // affirmatively empty candidate list.
            try fixture.executeDirectorySQL("DROP TABLE runtimes")
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            let results = await controller.retireEligibleRuntimes()
            #expect(results.isEmpty)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.retirements.isEmpty)
            #expect(report.issues == [.storageUnavailable])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A separate open file description of the exact original runtime lock must
    /// be refused by the retirement-only acquire and must only defer read-only
    /// reconciliation. The held phase performs no service effect; the same
    /// production acquire and reconcile progress after that description is
    /// released. This proves the lock-contention mechanism, not the source of a
    /// historical inherited descriptor.
    @Test func independentOriginalLockDescriptionDefersReconcileUntilReleased() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            let receipt = try await fixture.sourceHost.prepareRetirement(expected: reference)
            let paths = try fixture.paths(for: fixture.sourceKey)
            let probe = MaintenanceProbe()
            let deployment = fixture.deployment(MaintenanceScript(), probe: probe)

            do {
                // The holder is a real second open file description created by
                // the same production acquire used during retirement. Wait only
                // for observed lock contention before taking that description.
                let holder = try await acquireReleasedOriginalLock(paths: paths)
                #expect(throws: HostServiceOwnershipError.originalLockHeld) {
                    try HostServiceOwnership.acquireExistingForRetirement(paths: paths)
                }

                let held = await deployment.reconcileRetirement(
                    fixture.sourceRuntime, receipt: receipt, directory: fixture.directory)
                #expect(held == .deferred(fixture.sourceKey, .unavailable))
                #expect(await probe.serviceActions(for: fixture.sourceKey).isEmpty)
                #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
                #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
                #expect(probe.mapping.acquisitionCount() == 0)
                #expect(FileManager.default.fileExists(
                    atPath: fixture.sourceVerified.published.bundleURL.path))
                let heldEvents = await probe.events()
                #expect(heldEvents.contains("retirement-guard"))
                #expect(!heldEvents.contains("proof"))
                #expect(!heldEvents.contains("unregister"))
                #expect(!heldEvents.contains("remove"))
                withExtendedLifetime(holder) {}
            }

            // The independent description is gone; the exact lock is acquirable
            // again and reconciliation reaches affirmative evidence without
            // unregistering or deleting. A full parallel run can briefly retain
            // another external description, so only the post-release control
            // waits for that contention, and the production pass runs once.
            #expect(try await observeReleasedOriginalLock(paths: paths) == .free)
            let reconciled = await deployment.reconcileRetirement(
                fixture.sourceRuntime, receipt: receipt, directory: fixture.directory)
            #expect(reconciled == .retired(fixture.sourceKey))
            #expect(await probe.unregisterCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            let releasedEvents = await probe.events()
            #expect(releasedEvents.contains("proof"))
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }
}
#endif
