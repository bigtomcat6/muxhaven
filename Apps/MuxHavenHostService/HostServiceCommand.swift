import Foundation
import MuxHavenCore
import MuxHavenHost
#if canImport(Darwin)
import Darwin
import ServiceManagement

/// Parses the support executable's own bounded command modes. Service commands
/// never accept a namespace or another bundle: registration belongs to the
/// signed support bundle that launched this executable.
enum HostServiceCommand: Equatable {
    struct ServeOptions: Equatable {
        var namespace = HostDeploymentNamespace.production
        var storagePath: String?
        var socketBase: String?
        var stopIfIdle = false
    }

    struct ServiceDeployment: Equatable {
        let namespace: String
        let label: String
        let plistName: String
    }

    typealias SignatureVerifier = (URL, HostCodeSignatureExpectation) throws -> HostSupportBundleTrust

    case serve(ServeOptions)
    case service(HostServiceAction)

    /// Resolves the legacy desktop serve mode's launch preferences. An explicit
    /// storage override owns the catalogue this legacy Host serves, so it owns
    /// the preferences root as well; resolving it first keeps the lazy
    /// application-support lookup unopened. Without an override the existing
    /// per-namespace locations stay intact.
    static func preferencesDirectory(namespace: String, storagePath: String?,
                                     applicationSupport: () -> URL) throws -> URL {
        if let storagePath {
            return URL(fileURLWithPath: storagePath, isDirectory: true)
        }
        if namespace == HostDeploymentNamespace.production {
            return applicationSupport().appendingPathComponent("MuxHaven", isDirectory: true)
        }
        return try HostServicePaths.catalogueDirectory(namespace: namespace,
                                                       base: applicationSupport())
    }

    /// A signed managed support build owns one canonical socket/catalogue pair.
    /// The legacy desktop serve mode keeps accepting its explicit test/layout
    /// overrides, but they must never redirect a managed build's sole writer or
    /// migration to another namespace, base or storage path.
    static func validateManagedServe(_ options: ServeOptions) throws {
        guard options.storagePath == nil else {
            throw TerminalHostError.launchFailed("A managed Host derives its catalogue from its signed build")
        }
        guard options.socketBase == nil else {
            throw TerminalHostError.launchFailed("A managed Host derives its socket from its signed build")
        }
    }

    static func parse(_ arguments: [String]) throws -> HostServiceCommand {
        if arguments.first == "--service" {
            guard arguments.count == 2 else {
                throw TerminalHostError.launchFailed("Host service commands accept one action and no other arguments")
            }
            guard let action = HostServiceAction(rawValue: arguments[1]) else {
                throw TerminalHostError.launchFailed("Unknown Host service action")
            }
            return .service(action)
        }

        var options = ServeOptions()
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--namespace":
                guard let value = iterator.next() else { throw TerminalHostError.notRunning }
                options.namespace = value
            case "--storage-path":
                guard let value = iterator.next(), value.hasPrefix("/") else { throw TerminalHostError.notRunning }
                options.storagePath = value
            case "--socket-base":
                guard let value = iterator.next(), value.hasPrefix("/") else { throw TerminalHostError.notRunning }
                options.socketBase = value
            case "--stop-if-idle":
                options.stopIfIdle = true
            default:
                throw TerminalHostError.launchFailed("Unknown Host option")
            }
        }
        return .serve(options)
    }

    /// A top-level legacy desktop bundle has no signed deployment namespace and
    /// keeps the existing serve/stop behavior. A named support app without its
    /// nested metadata is not allowed to fall through to that legacy mode.
    static func deploymentNamespace(for bundle: Bundle) throws -> String? {
        guard bundle.bundleURL.pathExtension == "app" else { return nil }
        guard let value = bundle.object(forInfoDictionaryKey: "MuxHavenDeploymentNamespace") as? String else {
            let manifest = bundle.bundleURL.appendingPathComponent("Contents/Resources/host-build.json")
            if bundle.bundleURL.lastPathComponent == "MuxHavenHostRuntime.app"
                || FileManager.default.fileExists(atPath: manifest.path) {
                throw TerminalHostError.launchFailed("The Host support bundle has no signed deployment namespace")
            }
            return nil
        }
        guard HostDeploymentNamespace.isSupported(value), isSafeNamespace(value) else {
            throw TerminalHostError.launchFailed("The Host support bundle has an invalid deployment namespace")
        }
        return value
    }

    /// Validates that the plist this executable asks ServiceManagement to use is
    /// inside its own bundle and names this exact executable. Security verifies the
    /// actual executing bundle and both nested executables before any service API
    /// is constructed; an ad-hoc production-namespace app is never accepted.
    static func deployment(for bundle: Bundle,
                           signatureVerifier: SignatureVerifier? = nil,
                           executingExecutable: URL? = nil) throws -> ServiceDeployment {
        guard let namespace = try deploymentNamespace(for: bundle),
              let bundleIdentifier = bundle.bundleIdentifier,
              let executable = bundle.executableURL?.standardizedFileURL,
              bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == "muxhaven-host",
              bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL"
        else { throw TerminalHostError.launchFailed("Host service commands require a staged support app") }
        try validateSupportTree(bundle.bundleURL)
        _ = try regularData(bundle.bundleURL.appendingPathComponent("Contents/Info.plist"), limit: 65_536)

        let manifest = try regularData(bundle.bundleURL.appendingPathComponent("Contents/Resources/host-build.json"),
                                       limit: 1_048_576)
        let identity = try JSONDecoder().decode(HostBuildIdentity.self, from: manifest)
        guard identity.inputsSchema == 1 else {
            throw TerminalHostError.launchFailed("The Host support bundle has an unsupported input manifest")
        }
        let label = "\(namespace).host.\(identity.key.rawValue)"
        let expectedIdentifier = "\(namespace).hostruntime.\(identity.key.rawValue)"
        guard bundleIdentifier == expectedIdentifier else {
            throw TerminalHostError.launchFailed("The Host support bundle identity does not match its build")
        }

        let ownExecutable = bundle.bundleURL.appendingPathComponent("Contents/MacOS/muxhaven-host").standardizedFileURL
        guard executable == ownExecutable else {
            throw TerminalHostError.launchFailed("The Host support bundle does not own its executable")
        }
        let actualExecutable = try (executingExecutable ?? currentExecutableURL()).standardizedFileURL
        guard actualExecutable == ownExecutable else {
            throw TerminalHostError.launchFailed("The Host service command is not running from its own support app")
        }
        try executableFile(ownExecutable)
        try executableFile(bundle.bundleURL.appendingPathComponent("Contents/Helpers/muxhaven-hook"))

        let plistName = "\(label).plist"
        let plistURL = bundle.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(plistName)")
        let plistData = try regularData(plistURL, limit: 65_536)
        guard let plist = (try PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any],
              plist["Label"] as? String == label,
              plist["BundleProgram"] as? String == "Contents/MacOS/muxhaven-host",
              let arguments = plist["ProgramArguments"] as? [String],
              arguments == ["muxhaven-host", "--namespace", namespace]
        else { throw TerminalHostError.launchFailed("The Host support agent plist is invalid") }

        let kind: HostCodeSignatureKind = namespace == HostDeploymentNamespace.production ? .developerID : .adHoc
        let expectation = HostCodeSignatureExpectation(identifier: expectedIdentifier,
                                                        kind: kind,
                                                        teamIdentifier: nil)
        let verify = signatureVerifier ?? { bundle, expectation in
            try HostCodeSignatureVerifier.supportBundle(at: bundle, expectation: expectation)
        }
        let trust: HostSupportBundleTrust
        do { trust = try verify(bundle.bundleURL, expectation) }
        catch { throw TerminalHostError.launchFailed("The Host support bundle signature is not trusted") }
        guard trust.main.identifier == expectedIdentifier,
              trust.main.kind == kind,
              trust.hostExecutable.kind == kind,
              trust.hookExecutable.kind == kind
        else { throw TerminalHostError.launchFailed("The Host support bundle signature is inconsistent") }
        if kind == .developerID {
            guard let team = trust.main.teamIdentifier, !team.isEmpty,
                  trust.hostExecutable.teamIdentifier == team,
                  trust.hookExecutable.teamIdentifier == team
            else { throw TerminalHostError.launchFailed("The Host support bundle publisher is inconsistent") }
        } else {
            guard trust.main.teamIdentifier == nil,
                  trust.hostExecutable.teamIdentifier == nil,
                  trust.hookExecutable.teamIdentifier == nil
            else { throw TerminalHostError.launchFailed("The Host support bundle publisher is inconsistent") }
        }
        return ServiceDeployment(namespace: namespace, label: label, plistName: plistName)
    }

    static func performService(_ action: HostServiceAction, bundle: Bundle = .main) throws -> HostServiceRegistration {
        let deployment = try deployment(for: bundle)
        let service = SMAppService.agent(plistName: deployment.plistName)
        switch action {
        case .status:
            return registration(for: service.status)
        case .register:
            switch service.status {
            case .enabled:
                return .enabled
            case .requiresApproval:
                return .requiresApproval
            case .notRegistered, .notFound:
                try service.register()
                return registration(for: service.status)
            @unknown default:
                return .unavailable
            }
        case .unregister:
            switch service.status {
            case .notRegistered, .notFound:
                return .notRegistered
            case .enabled, .requiresApproval:
                try service.unregister()
                switch service.status {
                case .notRegistered, .notFound: return .notRegistered
                default: return .unavailable
                }
            @unknown default:
                return .unavailable
            }
        }
    }

    static func registration(for status: SMAppService.Status) -> HostServiceRegistration {
        switch status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered, .notFound: .notRegistered
        @unknown default: .unavailable
        }
    }

    private static func isSafeNamespace(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 150 else { return false }
        return value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && component.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar.value == 45)
            }
        }
    }

    private static func executableFile(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7777 == 0o700 else {
            throw TerminalHostError.launchFailed("The Host support bundle has an unsafe executable")
        }
    }

    private static func validateSupportTree(_ root: URL) throws {
        try validateSupportTree(root, relativePath: "")
    }

    private static func validateSupportTree(_ url: URL, relativePath: String) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid() else {
            throw TerminalHostError.launchFailed("The Host support bundle has an unsafe file")
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            guard info.st_mode & 0o7777 == 0o700 else {
                throw TerminalHostError.launchFailed("The Host support bundle has a public directory")
            }
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() }
            catch { throw TerminalHostError.launchFailed("The Host support bundle is unreadable") }
            for name in names {
                try validateSupportTree(url.appendingPathComponent(name),
                                         relativePath: relativePath.isEmpty ? name : "\(relativePath)/\(name)")
            }
        case S_IFREG:
            guard info.st_nlink == 1 else {
                throw TerminalHostError.launchFailed("The Host support bundle has a linked file")
            }
            let mode = info.st_mode & 0o7777
            if relativePath.hasPrefix("Contents/_CodeSignature/") {
                guard mode == 0o600 || mode == 0o644 else {
                    throw TerminalHostError.launchFailed("The Host support bundle has an unsafe signature resource")
                }
            } else {
                guard mode == 0o600 || mode == 0o700 else {
                    throw TerminalHostError.launchFailed("The Host support bundle has a public file")
                }
            }
        default:
            throw TerminalHostError.launchFailed("The Host support bundle has an unsafe entry")
        }
    }

    private static func regularData(_ url: URL, limit: Int) throws -> Data {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o7777 == 0o600,
              info.st_size >= 0, info.st_size <= off_t(limit),
              let data = try? Data(contentsOf: url)
        else { throw TerminalHostError.launchFailed("The Host support bundle has an unreadable resource") }
        return data
    }

    private static func currentExecutableURL() throws -> URL {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        var size = UInt32(buffer.count)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else {
            throw TerminalHostError.launchFailed("The Host service command cannot resolve its executable")
        }
        guard let resolved = buffer.withUnsafeBufferPointer({ realpath($0.baseAddress, nil) }) else {
            throw TerminalHostError.launchFailed("The Host service command cannot resolve its executable")
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }
}
#endif
