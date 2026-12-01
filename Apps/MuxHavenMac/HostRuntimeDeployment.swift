#if os(macOS)
import AppKit
import Darwin
import Foundation
import MuxHavenCore
import MuxHavenHost

struct HostServiceProcessResult: Equatable, Sendable {
    let status: Int32
    let standardOutput: String
    let standardError: String
}

enum HostRuntimeDeploymentError: Error, Equatable, Sendable {
    case invalidBundle
    case invalidSignature
    case invalidManifest
    case invalidDeploymentMetadata
    case untrustedPublisher
    case foreignRuntime
    case unsafeStorage
    case changedDuringStaging
    case stagingFailed
    case publicationFailed(Int32)
    case serviceFailed
    case timedOut
    case invalidServiceResponse
}

/// The complete filesystem identity captured after signature/metadata
/// verification. The execution boundary carries this value with the URL so the
/// launch worker can revalidate the exact tree and executable immediately before
/// `Process.run()`, rather than treating a mutable path as authorization.
struct HostRuntimeTreeIdentity: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: off_t
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let linkCount: nlink_t
    }

    let entries: [Entry]

    static func capture(_ root: URL) throws -> HostRuntimeTreeIdentity {
        var entries: [Entry] = []
        try capture(root, relativePath: "", into: &entries)
        return HostRuntimeTreeIdentity(entries: entries)
    }

    private static func capture(_ url: URL, relativePath: String,
                                into entries: inout [Entry]) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        let mode = info.st_mode & S_IFMT
        guard mode == S_IFDIR || mode == S_IFREG else {
            throw HostRuntimeDeploymentError.invalidBundle
        }
        entries.append(Entry(path: relativePath, device: info.st_dev, inode: info.st_ino,
                             mode: info.st_mode, size: info.st_size,
                             modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
                             modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                             linkCount: info.st_nlink))
        guard mode == S_IFDIR else { return }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() }
        catch { throw HostRuntimeDeploymentError.invalidBundle }
        for name in names {
            try capture(url.appendingPathComponent(name),
                        relativePath: relativePath.isEmpty ? name : "\(relativePath)/\(name)",
                        into: &entries)
        }
    }
}

/// A verified support runtime published below the private Application Support
/// root. The bundle URL is only returned after signature, metadata, tree and
/// exact publication-path checks.
struct HostPublishedRuntime: Equatable, Sendable {
    let key: HostBuildKey
    let namespace: String
    let bundleRelativePath: String
    let bundleURL: URL
}

/// Exact tree identity captured with a verified publication. Retirement pins
/// this value before unregistration and requires it again immediately before
/// deleting the bundle; a replacement at the same path is not authorization.
/// Authenticated identity of a support bundle that has not been published.
/// The composition boundary uses it to reject a mixed desktop/support
/// namespace before creating storage, registering a service or adopting a
/// legacy catalogue. It is not publication or execution authorization.
struct HostCandidateRuntime: Equatable, Sendable {
    let key: HostBuildKey
    let namespace: String
    let bundleIdentifier: String
    let bundleURL: URL
}

struct HostVerifiedPublishedRuntime: Equatable, Sendable {
    let published: HostPublishedRuntime
    let identity: HostRuntimeTreeIdentity

    /// Checked, portable projection of the authenticated tree identity. Invalid
    /// platform values are rejected rather than truncated; the result is
    /// equality evidence, not a client-declared proof of authenticity.
    func maintenanceIdentity() throws -> HostMaintenancePublicationIdentity {
        let entries = try identity.entries.map { entry in
            guard entry.device >= 0,
                  entry.size >= 0 else {
                throw HostLifecycleIssue.invalidRuntime
            }
            let nanoseconds = entry.modifiedNanoseconds
            guard nanoseconds >= 0, nanoseconds < 1_000_000_000 else {
                throw HostLifecycleIssue.invalidRuntime
            }
            return try HostMaintenancePublicationIdentity.Entry(
                path: entry.path,
                device: UInt64(entry.device),
                inode: UInt64(entry.inode),
                linkCount: UInt64(entry.linkCount),
                mode: UInt32(entry.mode),
                size: Int64(entry.size),
                modifiedSeconds: entry.modifiedSeconds,
                modifiedNanoseconds: nanoseconds)
        }
        return try HostMaintenancePublicationIdentity(
            build: published.key, namespace: published.namespace,
            bundleRelativePath: published.bundleRelativePath, entries: entries)
    }
}

/// Proven-once deletion receipt for the scoped unmapping callback. Its lock makes
/// the callback's result and the actual private deletion leaf directly observable
/// to each other without trusting a callback that returned true without an action.
private final class HostRetirementDeletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var marked = false

    func mark() {
        lock.lock(); marked = true; lock.unlock()
    }

    var isMarked: Bool {
        lock.lock(); defer { lock.unlock() }
        return marked
    }
}

/// Publishes immutable, verified support apps and invokes only the published
/// bundle's own service executable. Signature verification, the running desktop
/// publisher, and service process execution are the injected external boundaries.
actor HostRuntimeDeployment {
    typealias SignatureVerifier = @Sendable (URL, HostCodeSignatureExpectation) async throws -> HostSupportBundleTrust
    typealias PublisherProvider = @Sendable () async throws -> String
    typealias ServiceRunner = @Sendable (URL, HostServiceAction,
                                         HostRuntimeTreeIdentity,
                                         HostSupportBundleTrust) async throws -> HostServiceProcessResult
    typealias ServicePaths = @Sendable (HostRuntimeRecord) throws -> HostServiceEndpoints
    /// The callback must hold positive proof for the exact executable/resources
    /// through the supplied deletion action. Returning false (or throwing)
    /// without invoking the action means the resources stay retained.
    typealias WithUnmappedResources = @Sendable (HostVerifiedPublishedRuntime,
                                                 @Sendable () async throws -> Void) async throws -> Bool

    private static let runtimeAppName = "MuxHavenHostRuntime.app"
    private static let manifestLimit = 1_048_576

    private let baseDirectory: URL
    private let signatureVerifier: SignatureVerifier
    private let publisherProvider: PublisherProvider
    private let serviceRunner: ServiceRunner
    private let servicePaths: ServicePaths
    private let withUnmappedResources: WithUnmappedResources
    /// Test-only interleaving seam inside the deletion authority callback. It is
    /// inert unless a test installs one and lets the replacement-during-authority
    /// regression pause exactly after the last authenticated read.
    private var deletionAuthorityBoundaryForTesting: (@Sendable () async -> Void)?

    init(baseDirectory: URL? = nil,
         signatureVerifier: SignatureVerifier? = nil,
         publisherProvider: PublisherProvider? = nil,
         serviceRunner: ServiceRunner? = nil,
         servicePaths: ServicePaths? = nil,
         withUnmappedResources: @escaping WithUnmappedResources = { _, _ in false }) {
        self.baseDirectory = baseDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MuxHaven", isDirectory: true)
        self.signatureVerifier = signatureVerifier ?? Self.verifyCodeSignature
        self.publisherProvider = publisherProvider ?? Self.runningDesktopPublisher
        self.serviceRunner = serviceRunner ?? Self.runServiceProcess
        self.servicePaths = servicePaths ?? { runtime in
            // Retirement must cover both the durable endpoint and any
            // pre-upgrade temporary endpoint, without creating either. A
            // missing original lock is refused by acquisition, never recreated.
            guard let endpoints = try HostServicePaths.managedExistingEndpoints(
                namespace: runtime.namespace, build: runtime.key) else {
                throw HostServiceOwnershipError.missingOriginalLock
            }
            return endpoints
        }
        self.withUnmappedResources = withUnmappedResources
    }

    func setDeletionAuthorityBoundaryForTesting(
        _ boundary: (@Sendable () async -> Void)?
    ) {
        deletionAuthorityBoundaryForTesting = boundary
    }

    /// Copies a complete support app into an exact no-clobber build-key path.
    /// A valid existing runtime is reused byte-for-byte and is never rebuilt.
    func stage(_ bundled: URL) async throws -> URL {
        let source = try Self.validatedBundleURL(bundled)
        let sourceIdentity = try HostRuntimeTreeIdentity.capture(source)
        let inspected = try Self.inspectBundled(source)
        let contract = try await publicationContract(namespace: inspected.namespace)
        _ = try await verifiedTrust(source, inspected, contract)
        guard try HostRuntimeTreeIdentity.capture(source) == sourceIdentity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }

        let root = try Self.namespaceRoot(base: baseDirectory, namespace: inspected.namespace,
                                          contract: contract)
        let keyRoot = try Self.privateDirectory(root.appendingPathComponent(inspected.key.rawValue,
                                                                           isDirectory: true))
        let destination = keyRoot.appendingPathComponent(Self.runtimeAppName, isDirectory: true)
        switch try Self.pathKind(destination) {
        case .absent:
            break
        case .directory:
            return try await validatePublished(destination, namespace: inspected.namespace,
                                               key: inspected.key, contract: contract)
        case .other:
            throw HostRuntimeDeploymentError.foreignRuntime
        }

        let staging = keyRoot.appendingPathComponent(".stage-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            try FileManager.default.copyItem(at: source, to: staging)
        } catch {
            throw HostRuntimeDeploymentError.stagingFailed
        }
        try Self.makePrivateCopy(staging)
        let stagingIdentity = try HostRuntimeTreeIdentity.capture(staging)
        try Self.validateTree(staging)
        guard try Self.inspect(staging) == inspected else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        _ = try await verifiedTrust(staging, inspected, contract)
        guard try HostRuntimeTreeIdentity.capture(staging) == stagingIdentity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        try Self.validateTree(staging)
        guard try Self.inspect(staging) == inspected,
              try HostRuntimeTreeIdentity.capture(source) == sourceIdentity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }

        // RENAME_EXCL detects a same-key publisher that won the race after the
        // absence check. It never replaces a published runtime.
        if renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) != 0 {
            let code = errno
            if code == EEXIST {
                return try await validatePublished(destination, namespace: inspected.namespace,
                                                   key: inspected.key, contract: contract)
            }
            throw HostRuntimeDeploymentError.publicationFailed(Int32(code))
        }
        guard try HostRuntimeTreeIdentity.capture(destination) == stagingIdentity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        return destination
    }

    /// Runs a bounded command in the exact published runtime's own executable.
    /// The actor never invokes a desktop copy or another bundle's plist.
    func service(_ action: HostServiceAction, bundle: URL) async throws -> HostServiceRegistration {
        let verified = try await verifiedPublished(bundle)
        let executable = verified.app.appendingPathComponent("Contents/MacOS/muxhaven-host")
        // The verified tree identity and the exact arm64 CodeDirectory identity
        // travel with the mutable URL so the launch worker can reject a
        // replacement installed after this actor's last check and authenticate
        // the code the suspended child actually loaded.
        let result = try await serviceRunner(executable, action, verified.identity, verified.trust)
        guard result.status == 0 else { throw HostRuntimeDeploymentError.serviceFailed }
        let output = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let registration = HostServiceRegistration(rawValue: output) else {
            throw HostRuntimeDeploymentError.invalidServiceResponse
        }
        return registration
    }

    /// Verify a bundle that was already published by `stage` without bypassing
    /// signature, metadata or immutable-owner-path validation.
    func inspectPublished(_ bundle: URL) async throws -> HostPublishedRuntime {
        try await verifiedPublishedRuntime(bundle).published
    }

    /// Authenticate the deployment identity of the bundled support app without
    /// staging, publishing or registering anything. `stage` still performs this
    /// verification again; this read exists only so composition can fail closed
    /// on a mixed namespace before it touches storage, adoption or service state.
    func inspectCandidate(_ bundle: URL) async throws -> HostCandidateRuntime {
        let app = try Self.validatedBundleURL(bundle)
        let identity = try HostRuntimeTreeIdentity.capture(app)
        let inspected = try Self.inspectBundled(app)
        let contract = try await publicationContract(namespace: inspected.namespace)
        _ = try await verifiedTrust(app, inspected, contract)
        guard try HostRuntimeTreeIdentity.capture(app) == identity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        guard try Self.inspectBundled(app) == inspected else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        return HostCandidateRuntime(key: inspected.key, namespace: inspected.namespace,
                                    bundleIdentifier: inspected.identifier,
                                    bundleURL: app)
    }

    /// Retirement needs the verified tree identity as well as the publication
    /// identity so a later removal can reject a same-path replacement.
    func inspectForRetirement(_ bundle: URL) async throws -> HostVerifiedPublishedRuntime {
        try await verifiedPublishedRuntime(bundle)
    }

    /// Continue the exact, already-authorized owner retirement. This is the
    /// only callable deletion path: it acquires the original instance lock that
    /// the stopped owner left behind, revalidates receipt/generation/runtime and
    /// authenticated publication before unregistering, and performs deletion only
    /// inside a positive lifetime-valid unmapping proof.
    func retire(_ runtime: HostRuntimeRecord, receipt: HostRetirementReceipt,
                directory: HostDirectoryStore) async -> HostRetirementResult {
        do {
            let evidence = try await retirementEvidence(runtime, receipt: receipt,
                                                        directory: directory)
            defer { withExtendedLifetime(evidence.ownership) {} }
            let authority: @Sendable () async throws -> Void = {
                try evidence.ownership.validateOriginalIdentity()
                try await self.requireCurrentAuthority(runtime, receipt: receipt,
                                                       directory: directory)
            }

            let status = try await retirementService(
                .status, bundle: evidence.verified.published.bundleURL,
                expected: evidence.verified, ownership: evidence.ownership,
                preEffect: authority)
            switch status {
            case .notRegistered:
                break
            case .enabled, .requiresApproval:
                try await authority()
                try await requireUnchangedPublication(evidence.verified)
                let after = try await retirementService(
                    .unregister, bundle: evidence.verified.published.bundleURL,
                    expected: evidence.verified, ownership: evidence.ownership,
                    preEffect: authority)
                switch after {
                case .notRegistered:
                    break
                case .unavailable:
                    return .deferred(runtime.key, .unavailable)
                case .enabled, .requiresApproval:
                    return .deferred(runtime.key, .cleanupIncomplete)
                }
            case .unavailable:
                return .deferred(runtime.key, .unavailable)
            }

            try await authority()
            try await requireUnchangedPublication(evidence.verified)

            let deletion = HostRetirementDeletionFlag()
            let deletionAuthority: @Sendable () async throws -> Void = {
                try await authority()
                await self.deletionAuthorityBoundaryForTesting?()
            }
            let accepted = try await withUnmappedResources(evidence.verified) {
                try await self.deleteVerifiedBundle(evidence.verified,
                                                    ownership: evidence.ownership,
                                                    preRemove: deletionAuthority)
                deletion.mark()
            }
            guard accepted, deletion.isMarked else {
                return .deferred(runtime.key, .cleanupIncomplete)
            }
            guard !FileManager.default.fileExists(
                atPath: evidence.verified.published.bundleURL.path) else {
                return .deferred(runtime.key, .storageUnavailable)
            }
            return .retired(runtime.key)
        } catch {
            return .deferred(runtime.key, retirementIssue(error))
        }
    }

    /// Read-only retirement observation. It applies the same guard/receipt/
    /// generation/publication and service/proof requirements but never
    /// unregisters or deletes. A missing publication or executable cannot
    /// produce a verified service status, so it remains deferred.
    func reconcileRetirement(_ runtime: HostRuntimeRecord,
                             receipt: HostRetirementReceipt,
                             directory: HostDirectoryStore) async -> HostRetirementResult {
        do {
            let evidence = try await retirementEvidence(runtime, receipt: receipt,
                                                        directory: directory)
            defer { withExtendedLifetime(evidence.ownership) {} }
            let authority: @Sendable () async throws -> Void = {
                try evidence.ownership.validateOriginalIdentity()
                try await self.requireCurrentAuthority(runtime, receipt: receipt,
                                                       directory: directory)
            }

            let status = try await retirementService(
                .status, bundle: evidence.verified.published.bundleURL,
                expected: evidence.verified, ownership: evidence.ownership,
                preEffect: authority)
            switch status {
            case .notRegistered:
                break
            case .enabled, .requiresApproval:
                return .deferred(runtime.key, .cleanupIncomplete)
            case .unavailable:
                return .deferred(runtime.key, .unavailable)
            }

            try await authority()
            try await requireUnchangedPublication(evidence.verified)
            let accepted = try await withUnmappedResources(evidence.verified) {
                try await authority()
                try await self.requireUnchangedPublication(evidence.verified)
                // The last await above is the authenticated publication; this
                // synchronous guard check is the final boundary before the
                // read-only evidence result is accepted.
                try evidence.ownership.validateOriginalIdentity()
            }
            guard accepted else { return .deferred(runtime.key, .cleanupIncomplete) }
            try await authority()
            try await requireUnchangedPublication(evidence.verified)
            return .retired(runtime.key)
        } catch {
            return .deferred(runtime.key, retirementIssue(error))
        }
    }

    private struct RetirementEvidence {
        let ownership: HostServiceOwnership
        let verified: HostVerifiedPublishedRuntime
    }

    private func retirementEvidence(_ runtime: HostRuntimeRecord,
                                    receipt: HostRetirementReceipt,
                                    directory: HostDirectoryStore) async throws
        -> RetirementEvidence {
        let endpoints: HostServiceEndpoints
        do { endpoints = try servicePaths(runtime) }
        catch { throw HostLifecycleIssue.unavailable }
        let ownership = try HostServiceOwnership.acquireExistingForRetirement(
            endpoints: endpoints)
        try ownership.validateOriginalIdentity()
        try await requireCurrentAuthority(runtime, receipt: receipt, directory: directory)

        let bundleURL = baseDirectory.appendingPathComponent(runtime.bundleRelativePath,
                                                             isDirectory: true)
        guard FileManager.default.fileExists(atPath: bundleURL.path) else {
            throw HostLifecycleIssue.unavailable
        }
        let verified = try await inspectForRetirement(bundleURL)
        guard verified.published.key == runtime.key,
              verified.published.namespace == runtime.namespace,
              verified.published.bundleRelativePath == runtime.bundleRelativePath else {
            throw HostLifecycleIssue.wrongOwner
        }
        // The publication authentication above suspends. The original lock and
        // the durable generation/receipt authority are checked again after that
        // await and before any service effect can be attempted.
        try ownership.validateOriginalIdentity()
        try await requireCurrentAuthority(runtime, receipt: receipt, directory: directory)
        return RetirementEvidence(ownership: ownership, verified: verified)
    }

    /// Recheck the exact original runtime/phase, active-selection exclusion,
    /// durable receipt and persisted executing generation. The checks are used
    /// after every awaited authentication boundary so a stale guard or changed
    /// owner generation cannot authorize unregistration or deletion.
    private func requireCurrentAuthority(_ runtime: HostRuntimeRecord,
                                         receipt: HostRetirementReceipt,
                                         directory: HostDirectoryStore) async throws {
        let snapshot = try await directory.snapshot()
        guard let current = snapshot.runtimes.first(where: { $0.key == runtime.key }),
              current.hostID == runtime.hostID,
              current.namespace == runtime.namespace,
              current.bundleRelativePath == runtime.bundleRelativePath,
              current.phase == .retiring || current.phase == .retired else {
            throw HostLifecycleIssue.wrongOwner
        }
        guard snapshot.active != runtime.key else {
            throw HostLifecycleIssue.cleanupIncomplete
        }
        guard try await directory.selectedMaintenanceTarget() != runtime.key else {
            throw HostLifecycleIssue.cleanupIncomplete
        }
        guard receipt.host.hostID == runtime.hostID,
              try await directory.retirement(receipt.host) == receipt else {
            throw HostLifecycleIssue.staleReview
        }
        guard try await directory.executingGeneration(build: runtime.key) == receipt.host else {
            throw HostLifecycleIssue.wrongOwner
        }
    }

    /// Authenticate the exact pinned publication and only then admit the service
    /// effect. The original lock is checked again synchronously at the final
    /// effect boundary, after the last awaited authentication.
    private func retirementService(
        _ action: HostServiceAction, bundle: URL,
        expected: HostVerifiedPublishedRuntime,
        ownership: HostServiceOwnership,
        preEffect: @escaping @Sendable () async throws -> Void
    ) async throws -> HostServiceRegistration {
        let verified = try await verifiedPublished(bundle)
        guard verified.app.standardizedFileURL
                == expected.published.bundleURL.standardizedFileURL,
              verified.inspected.key == expected.published.key,
              verified.inspected.namespace == expected.published.namespace,
              verified.identity == expected.identity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        try await preEffect()
        try ownership.validateOriginalIdentity()
        let executable = verified.app.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let result = try await serviceRunner(executable, action, verified.identity, verified.trust)
        guard result.status == 0 else { throw HostRuntimeDeploymentError.serviceFailed }
        let output = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let registration = HostServiceRegistration(rawValue: output) else {
            throw HostRuntimeDeploymentError.invalidServiceResponse
        }
        return registration
    }

    private func requireUnchangedPublication(_ verified: HostVerifiedPublishedRuntime) async throws {
        guard FileManager.default.fileExists(atPath: verified.published.bundleURL.path) else {
            throw HostLifecycleIssue.unavailable
        }
        let current = try await verifiedPublishedRuntime(verified.published.bundleURL)
        guard current == verified else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
    }

    /// Delete only the exact pinned published bundle. This private leaf is
    /// reachable exclusively from the guarded retirement sequence.
    private func deleteVerifiedBundle(_ verified: HostVerifiedPublishedRuntime,
                                      ownership: HostServiceOwnership,
                                      preRemove: @escaping @Sendable () async throws -> Void)
        async throws {
        try ownership.validateOriginalIdentity()
        guard FileManager.default.fileExists(atPath: verified.published.bundleURL.path) else {
            throw HostLifecycleIssue.unavailable
        }
        let current = try await verifiedPublishedRuntime(verified.published.bundleURL)
        guard current == verified else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        guard try HostRuntimeTreeIdentity.capture(verified.published.bundleURL)
                == verified.identity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        // The authenticated publication above and the authority callback below
        // are awaited boundaries. Re-capture the exact pinned tree synchronously
        // after the callback returns, then check the original lock immediately
        // before the destructive leaf. No await may intervene.
        try await preRemove()
        guard try HostRuntimeTreeIdentity.capture(verified.published.bundleURL)
                == verified.identity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        try ownership.validateOriginalIdentity()
        // The tree verification above used the authenticated signed bundle. The
        // deletion itself targets only that exact bundle path, never the key
        // directory or its catalogue/history.
        do { try FileManager.default.removeItem(at: verified.published.bundleURL) }
        catch { throw HostRuntimeDeploymentError.stagingFailed }
    }

    private func retirementIssue(_ error: any Error) -> HostLifecycleIssue {
        if let issue = error as? HostLifecycleIssue { return issue }
        if error is HostServiceOwnershipError { return .unavailable }
        if case TerminalHostError.launchFailed(let raw) = error,
           let issue = HostLifecycleIssue(rawValue: raw) {
            return issue
        }
        if let deployment = error as? HostRuntimeDeploymentError {
            switch deployment {
            case .invalidBundle, .invalidSignature, .invalidManifest,
                 .invalidDeploymentMetadata, .untrustedPublisher, .foreignRuntime,
                 .changedDuringStaging:
                return .invalidRuntime
            case .serviceFailed, .timedOut, .invalidServiceResponse:
                return .unavailable
            case .unsafeStorage, .stagingFailed, .publicationFailed:
                return .storageUnavailable
            }
        }
        return .unavailable
    }

    private func verifiedPublishedRuntime(_ bundle: URL) async throws
        -> HostVerifiedPublishedRuntime {
        let verified = try await verifiedPublished(bundle)
        let base = baseDirectory.standardizedFileURL.path
        let path = verified.app.standardizedFileURL.path
        let prefix = base + "/"
        guard path.hasPrefix(prefix) else { throw HostRuntimeDeploymentError.foreignRuntime }
        let relative = String(path.dropFirst(prefix.count))
        guard Self.isSafeRelativeBundlePath(relative) else {
            throw HostRuntimeDeploymentError.invalidBundle
        }
        return HostVerifiedPublishedRuntime(
            published: HostPublishedRuntime(key: verified.inspected.key,
                                            namespace: verified.inspected.namespace,
                                            bundleRelativePath: relative,
                                            bundleURL: verified.app),
            identity: verified.identity)
    }

    private struct VerifiedPublished {
        let app: URL
        let inspected: Inspected
        let identity: HostRuntimeTreeIdentity
        let trust: HostSupportBundleTrust
    }

    private func verifiedPublished(_ bundle: URL) async throws -> VerifiedPublished {
        let app = try Self.validatedBundleURL(bundle)
        let appIdentity = try HostRuntimeTreeIdentity.capture(app)
        try Self.validateTree(app)
        let inspected = try Self.inspect(app)
        let contract = try await publicationContract(namespace: inspected.namespace)
        let trust = try await verifiedTrust(app, inspected, contract)
        guard try HostRuntimeTreeIdentity.capture(app) == appIdentity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        try Self.validateTree(app)
        guard try Self.inspect(app) == inspected else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }

        let root = try Self.namespaceRoot(base: baseDirectory, namespace: inspected.namespace,
                                          contract: contract)
        let expected = root.appendingPathComponent(inspected.key.rawValue, isDirectory: true)
            .appendingPathComponent(Self.runtimeAppName, isDirectory: true)
        guard app.standardizedFileURL == expected.standardizedFileURL else {
            throw HostRuntimeDeploymentError.foreignRuntime
        }
        return VerifiedPublished(app: app, inspected: inspected,
                                 identity: appIdentity, trust: trust)
    }

    private static func isSafeRelativeBundlePath(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("/"), !value.contains("\\") else { return false }
        return value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    private struct Inspected: Equatable {
        let namespace: String
        let key: HostBuildKey
        let identifier: String
    }

    private struct PublicationContract: Equatable, Sendable {
        let kind: HostCodeSignatureKind
        let teamIdentifier: String?
    }

    private enum PathKind {
        case absent
        case directory
        case other
    }

    private enum Layout {
        case bundled
        case privateCopy

        func allowsOwner(_ uid: uid_t) -> Bool {
            uid == geteuid() || (self == .bundled && uid == 0)
        }

        func allowsMode(_ mode: mode_t, ownerOnly: mode_t, distributed: mode_t) -> Bool {
            mode == ownerOnly || (self == .bundled && mode == distributed)
        }
    }

    private func publicationContract(namespace: String) async throws -> PublicationContract {
        switch namespace {
        case HostDeploymentNamespace.production:
            let team: String
            do { team = try await publisherProvider() }
            catch { throw HostRuntimeDeploymentError.untrustedPublisher }
            guard Self.isSafePublisher(team) else {
                throw HostRuntimeDeploymentError.untrustedPublisher
            }
            return PublicationContract(kind: .developerID, teamIdentifier: team)
        case HostDeploymentNamespace.development:
            return PublicationContract(kind: .adHoc, teamIdentifier: nil)
        default:
            throw HostRuntimeDeploymentError.invalidDeploymentMetadata
        }
    }

    private func verifiedTrust(_ app: URL,
                               _ inspected: Inspected,
                               _ contract: PublicationContract) async throws -> HostSupportBundleTrust {
        let expectation = HostCodeSignatureExpectation(identifier: inspected.identifier,
                                                        kind: contract.kind,
                                                        teamIdentifier: contract.teamIdentifier)
        let trust: HostSupportBundleTrust
        do { trust = try await signatureVerifier(app, expectation) }
        catch { throw HostRuntimeDeploymentError.invalidSignature }
        guard trust.main.kind == contract.kind,
              trust.main.identifier == inspected.identifier,
              trust.main.teamIdentifier == contract.teamIdentifier,
              trust.hostExecutable.kind == contract.kind,
              trust.hookExecutable.kind == contract.kind,
              trust.hostExecutable.teamIdentifier == contract.teamIdentifier,
              trust.hookExecutable.teamIdentifier == contract.teamIdentifier,
              trust.hostExecutableIdentity.isWellFormed
        else { throw HostRuntimeDeploymentError.untrustedPublisher }
        return trust
    }

    private func validatePublished(_ app: URL, namespace: String, key: HostBuildKey,
                                   contract: PublicationContract) async throws -> URL {
        let identity = try HostRuntimeTreeIdentity.capture(app)
        try Self.validateTree(app)
        let inspected = try Self.inspect(app)
        guard inspected.namespace == namespace, inspected.key == key else {
            throw HostRuntimeDeploymentError.foreignRuntime
        }
        _ = try await verifiedTrust(app, inspected, contract)
        guard try HostRuntimeTreeIdentity.capture(app) == identity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        try Self.validateTree(app)
        guard try Self.inspect(app) == inspected else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        return app
    }

    private static func namespaceRoot(base: URL, namespace: String,
                                      contract: PublicationContract) throws -> URL {
        let appRoot = try privateDirectory(base)
        switch contract.kind {
        case .developerID:
            guard namespace == HostDeploymentNamespace.production else {
                throw HostRuntimeDeploymentError.foreignRuntime
            }
            return try privateDirectory(appRoot.appendingPathComponent("Runtimes", isDirectory: true))
        case .adHoc:
            guard namespace == HostDeploymentNamespace.development else {
                throw HostRuntimeDeploymentError.foreignRuntime
            }
            let development = try privateDirectory(appRoot.appendingPathComponent("Development", isDirectory: true))
            let namespaced = try privateDirectory(development.appendingPathComponent(namespace, isDirectory: true))
            return try privateDirectory(namespaced.appendingPathComponent("Runtimes", isDirectory: true))
        }
    }

    private static func validatedBundleURL(_ value: URL) throws -> URL {
        guard value.isFileURL, value.host == nil || value.host == "",
              value.path.hasPrefix("/"), !value.absoluteString.contains("%00") else {
            throw HostRuntimeDeploymentError.invalidBundle
        }
        let url = value.standardizedFileURL
        guard url.path != "/", url.pathExtension == "app" else {
            throw HostRuntimeDeploymentError.invalidBundle
        }
        return URL(fileURLWithPath: url.path, isDirectory: true)
    }

    private static func pathKind(_ url: URL) throws -> PathKind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return .absent }
            throw HostRuntimeDeploymentError.unsafeStorage
        }
        return info.st_mode & S_IFMT == S_IFDIR ? .directory : .other
    }

    private static func privateDirectory(_ url: URL) throws -> URL {
        switch try pathKind(url) {
        case .absent:
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                throw HostRuntimeDeploymentError.unsafeStorage
            }
        case .directory:
            break
        case .other:
            throw HostRuntimeDeploymentError.unsafeStorage
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            throw HostRuntimeDeploymentError.unsafeStorage
        }
        return url
    }

    // Finder-installed Developer ID bundles may be root-owned and readable by
    // other users. Service commands still use only the strictly private copy.
    private static func inspectBundled(_ app: URL) throws -> Inspected {
        try validateTree(app, layout: .bundled)
        let inspected = try inspect(app, layout: .bundled)
        if inspected.namespace != HostDeploymentNamespace.production {
            try validateTree(app)
        }
        return inspected
    }

    private static func makePrivateCopy(_ copy: URL) throws {
        try validateTree(copy, layout: .bundled)
        for entry in try HostRuntimeTreeIdentity.capture(copy).entries {
            let path = entry.path.isEmpty ? copy : copy.appendingPathComponent(entry.path)
            let mode = entry.mode & 0o700
            guard entry.mode & 0o7777 != mode else { continue }
            // Pin the copied node before changing its mode, including when an
            // ancestor or the leaf has been replaced since the tree capture.
            let fd = open(path.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
            guard fd >= 0 else { throw HostRuntimeDeploymentError.changedDuringStaging }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
                  info.st_dev == entry.device, info.st_ino == entry.inode,
                  info.st_mode == entry.mode, info.st_nlink == entry.linkCount else {
                throw HostRuntimeDeploymentError.changedDuringStaging
            }
            guard fchmod(fd, mode) == 0 else {
                throw HostRuntimeDeploymentError.stagingFailed
            }
        }
    }

    private static func inspect(_ app: URL, layout: Layout = .privateCopy) throws -> Inspected {
        let infoData = try regularData(app.appendingPathComponent("Contents/Info.plist"), limit: 65_536,
                                       layout: layout)
        guard let info = (try PropertyListSerialization.propertyList(from: infoData, format: nil)) as? [String: Any],
              info["CFBundleExecutable"] as? String == "muxhaven-host",
              info["CFBundlePackageType"] as? String == "APPL",
              let namespace = info["MuxHavenDeploymentNamespace"] as? String,
              isSafeNamespace(namespace),
              HostDeploymentNamespace.isSupported(namespace)
        else { throw HostRuntimeDeploymentError.invalidDeploymentMetadata }

        let manifest = try regularData(app.appendingPathComponent("Contents/Resources/host-build.json"),
                                       limit: manifestLimit, layout: layout)
        guard let identity = try? JSONDecoder().decode(HostBuildIdentity.self, from: manifest),
              identity.inputsSchema == 1 else { throw HostRuntimeDeploymentError.invalidManifest }

        let label = "\(namespace).host.\(identity.key.rawValue)"
        let expectedIdentifier = "\(namespace).hostruntime.\(identity.key.rawValue)"
        guard info["CFBundleIdentifier"] as? String == expectedIdentifier else {
            throw HostRuntimeDeploymentError.invalidDeploymentMetadata
        }
        try executable(app.appendingPathComponent("Contents/MacOS/muxhaven-host"), layout: layout)
        try executable(app.appendingPathComponent("Contents/Helpers/muxhaven-hook"), layout: layout)

        let agentDirectory = app.appendingPathComponent("Contents/Library/LaunchAgents")
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: agentDirectory.path),
              entries.sorted() == ["\(label).plist"] else {
            throw HostRuntimeDeploymentError.invalidDeploymentMetadata
        }
        let agentData = try regularData(agentDirectory.appendingPathComponent("\(label).plist"),
                                        limit: 65_536, layout: layout)
        guard let agent = (try PropertyListSerialization.propertyList(from: agentData, format: nil)) as? [String: Any],
              agent["Label"] as? String == label,
              agent["BundleProgram"] as? String == "Contents/MacOS/muxhaven-host",
              let arguments = agent["ProgramArguments"] as? [String],
              arguments == ["muxhaven-host", "--namespace", namespace]
        else { throw HostRuntimeDeploymentError.invalidDeploymentMetadata }
        return Inspected(namespace: namespace, key: identity.key, identifier: expectedIdentifier)
    }

    private static func executable(_ url: URL, layout: Layout) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              layout.allowsOwner(info.st_uid), info.st_nlink == 1,
              layout.allowsMode(info.st_mode & 0o7777, ownerOnly: 0o700, distributed: 0o755) else {
            throw HostRuntimeDeploymentError.invalidBundle
        }
    }

    private static func regularData(_ url: URL, limit: Int, layout: Layout) throws -> Data {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              layout.allowsOwner(info.st_uid), info.st_nlink == 1,
              layout.allowsMode(info.st_mode & 0o7777, ownerOnly: 0o600, distributed: 0o644),
              info.st_size >= 0, info.st_size <= off_t(limit),
              let data = try? Data(contentsOf: url) else {
            throw HostRuntimeDeploymentError.invalidBundle
        }
        return data
    }

    private static func validateTree(_ root: URL, layout: Layout = .privateCopy) throws {
        try validateTree(root, relativePath: "", layout: layout)
    }

    private static func validateTree(_ url: URL, relativePath: String, layout: Layout) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, layout.allowsOwner(info.st_uid) else {
            throw HostRuntimeDeploymentError.invalidBundle
        }
        let mode = info.st_mode & 0o7777
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            guard layout.allowsMode(mode, ownerOnly: 0o700, distributed: 0o755) else {
                throw HostRuntimeDeploymentError.invalidBundle
            }
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() }
            catch { throw HostRuntimeDeploymentError.invalidBundle }
            for name in names {
                try validateTree(url.appendingPathComponent(name),
                                 relativePath: relativePath.isEmpty ? name : "\(relativePath)/\(name)",
                                 layout: layout)
            }
        case S_IFREG:
            guard info.st_nlink == 1 else { throw HostRuntimeDeploymentError.invalidBundle }
            if relativePath.hasPrefix("Contents/_CodeSignature/") {
                guard mode == 0o600 || mode == 0o644 else {
                    throw HostRuntimeDeploymentError.invalidBundle
                }
            } else {
                guard layout.allowsMode(mode, ownerOnly: 0o600, distributed: 0o644)
                        || layout.allowsMode(mode, ownerOnly: 0o700, distributed: 0o755) else {
                    throw HostRuntimeDeploymentError.invalidBundle
                }
            }
        default:
            throw HostRuntimeDeploymentError.invalidBundle
        }
    }

    private static func isSafeNamespace(_ value: String) -> Bool {
        guard HostDeploymentNamespace.isSupported(value), value.utf8.count <= 150 else { return false }
        return value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && component.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar.value == 45)
            }
        }
    }

    private static func isSafePublisher(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 64 else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return value.unicodeScalars.allSatisfy(allowed.contains)
    }

    private static func verifyCodeSignature(_ bundle: URL,
                                            _ expectation: HostCodeSignatureExpectation) async throws -> HostSupportBundleTrust {
        do {
            return try HostCodeSignatureVerifier.supportBundle(at: bundle, expectation: expectation)
        } catch {
            throw HostRuntimeDeploymentError.invalidSignature
        }
    }

    private static func runningDesktopPublisher() async throws -> String {
        let application = NSRunningApplication.current
        guard application.bundleIdentifier == HostDeploymentNamespace.production,
              let bundle = application.bundleURL else {
            throw HostRuntimeDeploymentError.untrustedPublisher
        }
        do { return try HostCodeSignatureVerifier.desktopPublisher(at: bundle) }
        catch { throw HostRuntimeDeploymentError.untrustedPublisher }
    }

    static func runServiceProcess(_ executable: URL,
                                  _ action: HostServiceAction,
                                  _ identity: HostRuntimeTreeIdentity,
                                  _ trust: HostSupportBundleTrust) async throws -> HostServiceProcessResult {
        let result: HostServiceProcessResult
        do {
            result = try await HostServiceProcessLauncher.run(
                executable: executable,
                arguments: ["--service", action.rawValue],
                identity: identity,
                expectedHostExecutable: trust.hostExecutable,
                expectedHostIdentity: trust.hostExecutableIdentity,
                timeout: .seconds(30))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HostRuntimeDeploymentError {
            throw error
        } catch {
            throw HostRuntimeDeploymentError.serviceFailed
        }
        guard result.status == 0 else { throw HostRuntimeDeploymentError.serviceFailed }
        return result
    }
}
#endif
