#if canImport(Darwin)
import Foundation
import Darwin
import MuxHavenCore
import MuxHavenIngress

/// Read-only evidence about the sources that could already own this deployment
/// namespace. Discovery never creates a runtime directory, lock, socket,
/// catalogue or service registration, so a verified clean bootstrap can be
/// distinguished from an incumbent that must keep serving and from damaged
/// state that must not be overwritten.
public enum HostServiceDiscovery: Equatable, Sendable {
    public enum LegacyRoute: Equatable, Sendable {
        /// The durable owner is held, but its companion cannot be excluded.
        case heldDurable(HostServicePaths)
        /// Registration is verified, but discovery cannot confirm the catalogue
        /// without WAL recovery by the owner.
        case registered
    }

    /// A managed directory database already exists. Its contents and active
    /// owner remain the directory's authority; discovery only proves it is
    /// present before composition opens it.
    case managed
    /// A verified pre-managed source (held writer, valid schema-1 catalogue or
    /// matching service registration) that must remain authoritative.
    case legacy(HostServiceEndpoints?, catalogue: URL)
    /// Positive routing evidence only: no clean catalogue or complete
    /// exclusion set for a migration was established.
    case legacyRoutingOnly(LegacyRoute, catalogue: URL)
    /// Affirmative absence of a pre-managed service, writer and catalogue, and
    /// no managed database or published runtime that would contradict a first
    /// bootstrap.
    case clean
    /// Evidence exists but cannot be trusted. Callers must not treat this as
    /// absence, bootstrap over it, or open a writer.
    case unresolved(HostLifecycleIssue)

    /// Probe in preference order: existing managed state, published runtimes,
    /// a held endpoint, a valid legacy catalogue, then service registration.
    /// An idle endpoint or empty catalogue directory alone is not installation
    /// evidence, but it is also not affirmative absence.
    public static func inspect(
        namespace: String,
        applicationSupport: URL,
        cacheRoot: URL,
        temporaryBase: URL = FileManager.default.temporaryDirectory,
        registration: @Sendable () async -> HostServiceRegistration
    ) async -> HostServiceDiscovery {
        do {
            if let managed = try managedState(namespace: namespace, base: applicationSupport) {
                return managed
            }
            if try publishedRuntimeExists(namespace: namespace, base: applicationSupport) {
                return .unresolved(.storageUnavailable)
            }
            let catalogue = try HostServicePaths.cataloguePath(
                namespace: namespace, base: applicationSupport)
            let endpoints: HostServiceEndpoints?
            do {
                endpoints = try HostServicePaths.existingEndpoints(
                    namespace: namespace, temporaryBase: temporaryBase, cacheRoot: cacheRoot)
            } catch {
                if let durable = try HostServicePaths.heldDurableEndpoint(
                    namespace: namespace, cacheRoot: cacheRoot) {
                    return .legacyRoutingOnly(.heldDurable(durable), catalogue: catalogue)
                }
                return .unresolved(.storageUnavailable)
            }
            var verifiedEndpoints: HostServiceEndpoints?
            if let endpoints {
                switch endpointOwnership(endpoints) {
                case .held(let verified):
                    return .legacy(verified, catalogue: catalogue)
                case .heldDurableWithUnknownCompanion:
                    return .legacyRoutingOnly(.heldDurable(endpoints.primary), catalogue: catalogue)
                case .unresolved:
                    return .unresolved(.storageUnavailable)
                case .idle(let verified):
                    verifiedEndpoints = verified
                }
            }
            switch LegacyHostAdoption.catalogueEvidence(at: catalogue) {
            case .schema1:
                return .legacy(verifiedEndpoints, catalogue: catalogue)
            case .sentinel, .unresolved:
                return .unresolved(.incompatibleSchema)
            case .walRecoveryRequired:
                let observedRegistration = await registration()
                guard observedRegistration == .enabled || observedRegistration == .requiresApproval,
                      LegacyHostAdoption.catalogueEvidence(at: catalogue) == .walRecoveryRequired else {
                    return .unresolved(.incompatibleSchema)
                }
                return .legacyRoutingOnly(.registered, catalogue: catalogue)
            case .absent:
                break
            }
            switch await registration() {
            case .enabled, .requiresApproval:
                // A same-namespace registration is installation evidence even
                // beside idle runtime debris or an empty catalogue location.
                return .legacy(nil, catalogue: catalogue)
            case .notRegistered:
                // An idle runtime directory or lock without a catalogue or
                // registration is neither an installation nor affirmative
                // absence; leave it untouched and require repair.
                return verifiedEndpoints == nil ? .clean : .unresolved(.unavailable)
            case .unavailable:
                return .unresolved(.unavailable)
            }
        } catch {
            return .unresolved(.storageUnavailable)
        }
    }

    private enum EndpointOwnership {
        case idle(HostServiceEndpoints)
        case held(HostServiceEndpoints)
        case heldDurableWithUnknownCompanion
        case unresolved
    }

    private static func endpointOwnership(_ endpoints: HostServiceEndpoints) -> EndpointOwnership {
        switch HostServiceOwnership.executionState(paths: endpoints.primary) {
        case .unknown:
            return .unresolved
        case .held:
            // A companion cannot veto routing to the held primary, but it
            // must be included (and later excluded) for a handoff.
            return endpoints.companions.contains {
                HostServiceOwnership.executionState(paths: $0) == .unknown
            } ? .heldDurableWithUnknownCompanion : .held(endpoints)
        case .idle:
            var readable: [HostServicePaths] = []
            var held = false
            var unknown = false
            for companion in endpoints.companions {
                switch HostServiceOwnership.executionState(paths: companion) {
                case .held:
                    held = true
                    readable.append(companion)
                case .idle:
                    readable.append(companion)
                case .unknown:
                    unknown = true
                }
            }
            if held {
                return .held(HostServiceEndpoints(
                    primary: endpoints.primary, companions: readable))
            }
            return unknown ? .unresolved : .idle(HostServiceEndpoints(
                primary: endpoints.primary, companions: readable))
        }
    }

    private static func managedState(namespace: String, base: URL) throws -> HostServiceDiscovery? {
        let managed = try HostServicePaths.managedHostDirectoryPath(
            namespace: namespace, base: base)
        var info = stat()
        if lstat(managed.path, &info) != 0 {
            guard errno == ENOENT else { throw HostLifecycleIssue.storageUnavailable }
            return try isAbsent(managed, under: base) ? nil : .unresolved(.storageUnavailable)
        }
        let directory: IngressDirectory
        do { directory = try IngressDirectory(managed, create: false) }
        catch { return .unresolved(.storageUnavailable) }
        var database = stat()
        if fstatat(directory.fd, "directory.sqlite", &database, AT_SYMLINK_NOFOLLOW) == 0 {
            guard database.st_mode & S_IFMT == S_IFREG else {
                return .unresolved(.storageUnavailable)
            }
            return .managed
        }
        guard errno == ENOENT else { return .unresolved(.storageUnavailable) }
        if try HostDirectoryStore.hasNonBootstrapEntries(in: managed) {
            return .unresolved(.storageUnavailable)
        }
        return nil
    }

    private static func publishedRuntimeExists(namespace: String, base: URL) throws -> Bool {
        let relative = namespace == HostDeploymentNamespace.production
            ? "Runtimes" : "Development/\(namespace)/Runtimes"
        let url = base.appendingPathComponent("MuxHaven", isDirectory: true)
            .appendingPathComponent(relative, isDirectory: true)
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw HostLifecycleIssue.storageUnavailable }
        guard try isAbsent(url, under: base) else {
            throw HostLifecycleIssue.storageUnavailable
        }
        return false
    }

    /// `true` only when `url` is missing and every existing ancestor between
    /// `base` and it is one of our private directories. A dangling or foreign
    /// intermediate symlink otherwise collapses the final probe into ENOENT
    /// and would be mistaken for affirmative absence.
    private static func isAbsent(_ url: URL, under base: URL) throws -> Bool {
        let basePath = base.path.hasSuffix("/") ? String(base.path.dropLast()) : base.path
        guard url.path.hasPrefix(basePath + "/") else {
            throw HostLifecycleIssue.storageUnavailable
        }
        var current = base
        let relative = url.path.dropFirst(basePath.count + 1)
        for component in relative.split(separator: "/", omittingEmptySubsequences: true) {
            current.appendPathComponent(String(component), isDirectory: true)
            var info = stat()
            if lstat(current.path, &info) != 0 {
                return errno == ENOENT
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                  info.st_mode & 0o7777 == 0o700 else {
                return false
            }
        }
        return false
    }
}
#endif
