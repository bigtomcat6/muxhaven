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
    /// A managed directory database already exists. Its contents and active
    /// owner remain the directory's authority; discovery only proves it is
    /// present before composition opens it.
    case managed
    /// A verified pre-managed source (held writer, valid schema-1 catalogue or
    /// matching service registration) that must remain authoritative.
    case legacy(HostServiceEndpoints?, catalogue: URL)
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
            let endpoints: HostServiceEndpoints?
            do {
                endpoints = try HostServicePaths.existingEndpoints(
                    namespace: namespace, temporaryBase: temporaryBase, cacheRoot: cacheRoot)
            } catch {
                return .unresolved(.storageUnavailable)
            }
            let catalogue = try HostServicePaths.cataloguePath(
                namespace: namespace, base: applicationSupport)
            let catalogueEvidence = LegacyHostAdoption.catalogueEvidence(at: catalogue)
            if let endpoints {
                var held = false
                for paths in endpoints.all {
                    switch HostServiceOwnership.executionState(paths: paths) {
                    case .held: held = true
                    case .unknown: return .unresolved(.storageUnavailable)
                    case .idle: continue
                    }
                }
                if held { return .legacy(endpoints, catalogue: catalogue) }
            }
            switch catalogueEvidence {
            case .schema1:
                return .legacy(endpoints, catalogue: catalogue)
            case .sentinel, .unresolved:
                return .unresolved(.incompatibleSchema)
            case .absent:
                break
            }
            if endpoints != nil {
                // An idle runtime directory or lock without a catalogue or
                // registration is neither an installation nor affirmative
                // absence; leave it untouched and require repair.
                return .unresolved(.unavailable)
            }
            switch await registration() {
            case .enabled, .requiresApproval:
                return .legacy(nil, catalogue: catalogue)
            case .notRegistered:
                return .clean
            case .unavailable:
                return .unresolved(.unavailable)
            }
        } catch {
            return .unresolved(.storageUnavailable)
        }
    }

    private static func managedState(namespace: String, base: URL) throws -> HostServiceDiscovery? {
        let managed = try HostServicePaths.managedHostDirectoryPath(
            namespace: namespace, base: base)
        var info = stat()
        if lstat(managed.path, &info) != 0 {
            guard errno == ENOENT else { throw HostLifecycleIssue.storageUnavailable }
            return nil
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
        return false
    }
}
#endif
