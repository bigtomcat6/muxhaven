#if os(macOS)
import Darwin
import Foundation
import Security
import ServiceManagement
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac
@testable import MuxHavenHostService

/// Native signing tests compile and sign real bundles or reach the real
/// Security/ServiceManagement boundaries. They stay opt-in so a default
/// `swift test` neither needs a signing identity nor registers a service.
private final class AuthAccessCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

enum NativeSigningTests {
    static let enabled = ProcessInfo.processInfo.environment["MUXHAVEN_NATIVE_SIGNING_TESTS"] == "1"
    static let reason: Comment = "requires MUXHAVEN_NATIVE_SIGNING_TESTS=1: native signing, Security and service boundaries"
}

struct HostRuntimeDeploymentTests {
    private static let productionNamespace = HostDeploymentNamespace.production
    private static let developmentNamespace = HostDeploymentNamespace.development
    private static let publisher = "TEAMID1234"
    private static let hostExecutableIdentity = HostExecutableCodeIdentity(
        architecture: .arm64, codeDirectoryHash: String(repeating: "a", count: 40))

    final class Fixture {
        let base: URL
        /// A short disposable cache root: the durable runtime directory appends
        /// `mh/mh-<hash>/c`, so the test base itself cannot be used here.
        let cacheRoot: URL

        init(namespace: String = HostRuntimeDeploymentTests.developmentNamespace,
             key: HostBuildKey) throws {
            guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
                throw CocoaError(.fileNoSuchFile)
            }
            defer { free(resolved) }
            base = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
                .appendingPathComponent("host-runtime a'b 雪-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path)
            cacheRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("mhc-" + UUID().uuidString.prefix(8),
                                        isDirectory: true)
            try FileManager.default.createDirectory(
                at: cacheRoot, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            self.namespace = namespace
            self.key = key
        }

        private let namespace: String
        private let key: HostBuildKey

        deinit {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        static func key(_ character: Character) throws -> HostBuildKey {
            try HostBuildKey(rawValue: String(repeating: String(character), count: 64))
        }

        var label: String { "\(namespace).host.\(key.rawValue)" }
        var bundleIdentifier: String { "\(namespace).hostruntime.\(key.rawValue)" }

        func makeInspectableCandidate() throws -> (URL, HostRuntimeDeployment) {
            let app = try makeApp(at: "BundledCandidate.app")
            let deployment = HostRuntimeDeployment(
                baseDirectory: base,
                signatureVerifier: { _, expectation in
                    HostRuntimeDeploymentTests.matchingTrust(expectation)
                },
                publisherProvider: { HostRuntimeDeploymentTests.publisher })
            return (app, deployment)
        }

        func makeApp(at relativePath: String,
                     namespace: String? = nil,
                     key: HostBuildKey? = nil) throws -> URL {
            let namespace = namespace ?? self.namespace
            let key = key ?? self.key
            let app = base.appendingPathComponent(relativePath, isDirectory: true)
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: app.path)
            try directory(app.appendingPathComponent("Contents"))
            try directory(app.appendingPathComponent("Contents/MacOS"))
            try directory(app.appendingPathComponent("Contents/Helpers"))
            try directory(app.appendingPathComponent("Contents/Resources"))
            try directory(app.appendingPathComponent("Contents/Library"))
            try directory(app.appendingPathComponent("Contents/Library/LaunchAgents"))

            let info: [String: Any] = [
                "CFBundleIdentifier": "\(namespace).hostruntime.\(key.rawValue)",
                "CFBundleExecutable": "muxhaven-host",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "MuxHavenDeploymentNamespace": namespace,
            ]
            try write(PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0),
                      to: app.appendingPathComponent("Contents/Info.plist"), mode: 0o600)

            let identity = HostBuildIdentity(key: key, inputsSchema: 1)
            try write(JSONEncoder().encode(identity),
                      to: app.appendingPathComponent("Contents/Resources/host-build.json"), mode: 0o600)
            try write(Data("synthetic Host executable; never run".utf8),
                      to: app.appendingPathComponent("Contents/MacOS/muxhaven-host"), mode: 0o700)
            try write(Data("synthetic hook; never run".utf8),
                      to: app.appendingPathComponent("Contents/Helpers/muxhaven-hook"), mode: 0o700)

            let label = "\(namespace).host.\(key.rawValue)"
            let agent: [String: Any] = [
                "Label": label,
                "BundleProgram": "Contents/MacOS/muxhaven-host",
                "ProgramArguments": ["muxhaven-host", "--namespace", namespace],
                "RunAtLoad": true,
            ]
            try write(PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0),
                      to: app.appendingPathComponent("Contents/Library/LaunchAgents/\(label).plist"),
                      mode: 0o600)
            return app
        }

        private func directory(_ url: URL) throws {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }

        private func write(_ data: Data, to url: URL, mode: Int) throws {
            try data.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
    }

    private actor Probe {
        private var verifications: [(URL, HostCodeSignatureExpectation)] = []
        private var invocations: [(URL, HostServiceAction)] = []

        func verified(_ url: URL, _ expectation: HostCodeSignatureExpectation) {
            verifications.append((url, expectation))
        }
        func invoked(_ url: URL, _ action: HostServiceAction) { invocations.append((url, action)) }
        func verificationCount() -> Int { verifications.count }
        func expectations() -> [HostCodeSignatureExpectation] { verifications.map(\.1) }
        func invocationCount() -> Int { invocations.count }
        func lastInvocation() -> (URL, HostServiceAction)? { invocations.last }
    }

    private static func matchingTrust(_ expectation: HostCodeSignatureExpectation) -> HostSupportBundleTrust {
        HostSupportBundleTrust(
            main: HostCodeSignatureTrust(kind: expectation.kind,
                                         identifier: expectation.identifier ?? "",
                                         teamIdentifier: expectation.teamIdentifier),
            hostExecutable: HostCodeSignatureTrust(kind: expectation.kind,
                                                    identifier: "host-executable",
                                                    teamIdentifier: expectation.teamIdentifier),
            hookExecutable: HostCodeSignatureTrust(kind: expectation.kind,
                                                    identifier: "hook-executable",
                                                    teamIdentifier: expectation.teamIdentifier),
            hostExecutableIdentity: Self.hostExecutableIdentity)
    }

    private func deployment(_ fixture: Fixture,
                            publisher: String = HostRuntimeDeploymentTests.publisher,
                            probe: Probe,
                            output: String = "enabled\n",
                            status: Int32 = 0,
                            verifier: HostRuntimeDeployment.SignatureVerifier? = nil) -> HostRuntimeDeployment {
        HostRuntimeDeployment(
            baseDirectory: fixture.base,
            signatureVerifier: verifier ?? { url, expectation in
                await probe.verified(url, expectation)
                return Self.matchingTrust(expectation)
            },
            publisherProvider: { publisher },
            serviceRunner: { url, action, _, _ in
                await probe.invoked(url, action)
                return HostServiceProcessResult(status: status, standardOutput: output, standardError: "")
            })
    }

    private func expectedDevelopmentURL(_ fixture: Fixture, namespace: String, key: HostBuildKey) -> URL {
        fixture.base
            .appendingPathComponent("Development", isDirectory: true)
            .appendingPathComponent(namespace, isDirectory: true)
            .appendingPathComponent("Runtimes", isDirectory: true)
            .appendingPathComponent(key.rawValue, isDirectory: true)
            .appendingPathComponent("MuxHavenHostRuntime.app", isDirectory: true)
    }

    private func expectedProductionURL(_ fixture: Fixture, key: HostBuildKey) -> URL {
        fixture.base
            .appendingPathComponent("Runtimes", isDirectory: true)
            .appendingPathComponent(key.rawValue, isDirectory: true)
            .appendingPathComponent("MuxHavenHostRuntime.app", isDirectory: true)
    }

    private func bytes(of url: URL) throws -> Data { try Data(contentsOf: url) }

    private func replaceRoot(_ url: URL, with source: URL) throws {
        let backup = url.deletingLastPathComponent().appendingPathComponent(
            ".replacement-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: source, to: backup)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: backup, to: url)
    }

    // MARK: - Native Mach-O launch fixtures

    private struct FixtureFailure: Error {
        let reason: String
    }

    private func bundleInfo(of app: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any] else {
            throw FixtureFailure(reason: "the fixture Info.plist is not a dictionary")
        }
        return plist
    }

    private func compile(_ source: String, to url: URL) throws {
        let sourceURL = url.deletingLastPathComponent()
            .appendingPathComponent(".fixture-" + UUID().uuidString + ".c")
        try Data(source.utf8).write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["clang", "-arch", "arm64", "-framework", "CoreFoundation",
                             sourceURL.path, "-o", url.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw FixtureFailure(reason: "the native fixture did not compile")
        }
    }

    private func sign(_ url: URL, identifier: String? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        var arguments = ["--force", "--sign", "-"]
        if let identifier { arguments += ["--identifier", identifier] }
        arguments.append(url.path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw FixtureFailure(reason: "the native fixture was not signed")
        }
    }

    private func spawnSuspended(_ executable: URL, arguments: [String]) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw FixtureFailure(reason: "the fixture spawn actions were not created")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw FixtureFailure(reason: "the fixture spawn attributes were not created")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = Int16(POSIX_SPAWN_START_SUSPENDED) | Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0 else {
            throw FixtureFailure(reason: "the fixture spawn flags were not set")
        }

        let argumentPointers: [UnsafeMutablePointer<CChar>?] =
            ([executable.path] + arguments).map { strdup($0) } + [nil]
        defer { for pointer in argumentPointers { free(pointer) } }
        let environmentStrings: [String] = ["PATH=/usr/bin:/bin"]
        let environmentPointers: [UnsafeMutablePointer<CChar>?] =
            environmentStrings.map { strdup($0) } + [nil]
        defer { for pointer in environmentPointers { free(pointer) } }
        guard argumentPointers.dropLast().allSatisfy({ $0 != nil }),
              environmentPointers.dropLast().allSatisfy({ $0 != nil }) else {
            throw FixtureFailure(reason: "the fixture spawn strings were not created")
        }

        var pid: pid_t = 0
        let status = executable.path.withCString { path in
            argumentPointers.withUnsafeBufferPointer { argv in
                environmentPointers.withUnsafeBufferPointer { environment in
                    posix_spawn(&pid, path, &actions, &attributes,
                                UnsafeMutablePointer(mutating: argv.baseAddress),
                                UnsafeMutablePointer(mutating: environment.baseAddress))
                }
            }
        }
        guard status == 0, pid > 0 else {
            throw FixtureFailure(reason: "the fixture did not spawn")
        }
        return pid
    }

    private func killAndReap(_ pid: pid_t) {
        _ = Darwin.kill(pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
    }

    private func requirementText(_ requirement: SecRequirement) throws -> String {
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess,
              let text else {
            throw FixtureFailure(reason: "the fixture requirement was not readable")
        }
        return text as String
    }

    private func privatize(_ root: URL) throws {
        var urls = [root]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
            throw FixtureFailure(reason: "the fixture tree is unreadable")
        }
        for case let url as URL in enumerator { urls.append(url) }
        let executables = [
            root.appendingPathComponent("Contents/MacOS/muxhaven-host").path,
            root.appendingPathComponent("Contents/Helpers/muxhaven-hook").path,
        ]
        for url in urls {
            let isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            let mode = isDirectory || executables.contains(url.path) ? 0o700 : 0o600
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
    }

    private func makeNativeApp(in fixture: Fixture,
                               at relativePath: String,
                               hostSource: String) throws -> URL {
        let app = try fixture.makeApp(at: relativePath)
        let hostURL = app.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let hookURL = app.appendingPathComponent("Contents/Helpers/muxhaven-hook")
        try FileManager.default.removeItem(at: hostURL)
        try FileManager.default.removeItem(at: hookURL)
        try compile(hostSource, to: hostURL)
        try compile("int main(void) { return 0; }\n", to: hookURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hostURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hookURL.path)
        let identifier = try #require(try bundleInfo(of: app)["CFBundleIdentifier"] as? String)
        // Sign the nested helper first: signing a bundle-associated executable
        // makes codesign validate the enclosing bundle's other nested code.
        try sign(hookURL, identifier: "muxhaven-hook")
        try sign(hostURL, identifier: "muxhaven-host")
        try sign(app, identifier: identifier)
        try privatize(app)
        return app
    }

    private func verifiedBundleTrust(at app: URL) throws -> HostSupportBundleTrust {
        let info = try bundleInfo(of: app)
        let identifier = try #require(info["CFBundleIdentifier"] as? String)
        let namespace = try #require(info["MuxHavenDeploymentNamespace"] as? String)
        let kind: HostCodeSignatureKind = namespace == Self.productionNamespace ? .developerID : .adHoc
        return try HostCodeSignatureVerifier.supportBundle(
            at: app,
            expectation: HostCodeSignatureExpectation(identifier: identifier, kind: kind,
                                                      teamIdentifier: nil))
    }

    private func cString(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func reportSource(marker: URL) -> String {
        """
        #include <CoreFoundation/CoreFoundation.h>
        #include <limits.h>
        #include <stdio.h>
        __attribute__((constructor)) static void fixture_marker(void) {
            FILE *file = fopen("\(cString(marker.path))", "w");
            if (file != NULL) { fputs("executed\\n", file); fclose(file); }
        }
        int main(int argc, char **argv) {
            CFBundleRef bundle = CFBundleGetMainBundle();
            if (bundle == NULL) { return 3; }
            CFURLRef url = CFBundleCopyBundleURL(bundle);
            char path[PATH_MAX];
            if (url == NULL || !CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof(path))) {
                return 4;
            }
            CFStringRef identifier = CFBundleGetIdentifier(bundle);
            char identifierText[512] = {0};
            if (identifier != NULL) {
                CFStringGetCString(identifier, identifierText, sizeof(identifierText), kCFStringEncodingUTF8);
            }
            printf("bundle=%s\\n", path);
            printf("identifier=%s\\n", identifierText);
            for (int index = 0; index < argc; index++) { printf("argv%d=%s\\n", index, argv[index]); }
            fflush(stdout);
            return 0;
        }
        """
    }

    private func markerSource(marker: URL) -> String {
        """
        #include <stdio.h>
        __attribute__((constructor)) static void fixture_marker(void) {
            FILE *file = fopen("\(cString(marker.path))", "w");
            if (file != NULL) { fputs("executed\\n", file); fclose(file); }
        }
        int main(void) { return 0; }
        """
    }

    private func longRunningSource(marker: URL, ready: URL) -> String {
        """
        #include <stdio.h>
        #include <unistd.h>
        __attribute__((constructor)) static void fixture_marker(void) {
            FILE *file = fopen("\(cString(marker.path))", "w");
            if (file != NULL) { fputs("executed\\n", file); fclose(file); }
        }
        int main(void) {
            FILE *readyFile = fopen("\(cString(ready.path))", "w");
            if (readyFile != NULL) { fputs("ready\\n", readyFile); fclose(readyFile); }
            sleep(60);
            return 0;
        }
        """
    }

    private func excessOutputSource() -> String {
        """
        #include <stdio.h>
        #include <string.h>
        int main(void) {
            char block[4096];
            memset(block, 'o', sizeof(block));
            for (int index = 0; index < 1024; index++) { fwrite(block, 1, sizeof(block), stdout); }
            memset(block, 'e', sizeof(block));
            for (int index = 0; index < 512; index++) { fwrite(block, 1, sizeof(block), stderr); }
            fflush(stdout);
            fflush(stderr);
            return 0;
        }
        """
    }

    private func expectReaped(_ pid: pid_t) {
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        let error = errno
        #expect(result == -1)
        #expect(error == ECHILD)
    }

    private func waitForFile(_ url: URL, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private actor PIDGate {
        private var pid: pid_t?

        func reached(_ value: pid_t) { pid = value }

        func wait(timeout: Duration = .seconds(5)) async -> pid_t? {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if let pid { return pid }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return pid
        }
    }

    @Test func candidateInspectionAuthenticatesWithoutPublishingOrRegistering() async throws {
        let key = try Fixture.key("d")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "bundled candidate.app")
        let probe = Probe()
        let deployment = deployment(fixture, probe: probe)

        let candidate = try await deployment.inspectCandidate(source)

        #expect(candidate.key == key)
        #expect(candidate.namespace == Self.developmentNamespace)
        #expect(candidate.bundleIdentifier == "\(Self.developmentNamespace).hostruntime.\(key.rawValue)")
        #expect(await probe.verificationCount() == 1)
        #expect(await probe.invocationCount() == 0)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent("Development").path))
    }

    @Test func distributedCandidatePublishesAPrivateCopyWithoutChangingTheSource() async throws {
        let key = try Fixture.key("d")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let source = try fixture.makeApp(at: "bundled candidate.app")
        let paths = ["": 0o755, "Contents": 0o755, "Contents/MacOS/muxhaven-host": 0o755,
                     "Contents/Helpers/muxhaven-hook": 0o755, "Contents/Info.plist": 0o644,
                     "Contents/Resources/host-build.json": 0o644]
        for (path, mode) in paths {
            try FileManager.default.setAttributes(
                [.posixPermissions: mode], ofItemAtPath: source.appendingPathComponent(path).path)
        }
        let probe = Probe()
        let deployment = deployment(fixture, probe: probe)

        let candidate = try await deployment.inspectCandidate(source)
        #expect(candidate.key == key)
        let published = try await deployment.stage(source)
        #expect(published == expectedProductionURL(fixture, key: key))
        let verified = try await deployment.inspectPublished(published)
        #expect(verified.key == key)

        for (path, mode) in paths {
            let original = try FileManager.default.attributesOfItem(
                atPath: source.appendingPathComponent(path).path)
            let copy = try FileManager.default.attributesOfItem(
                atPath: published.appendingPathComponent(path).path)
            #expect((original[.posixPermissions] as? Int) == mode)
            #expect((copy[.posixPermissions] as? Int) == (mode & 0o700))
        }
        #expect(await probe.invocationCount() == 0)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: published.appendingPathComponent("Contents/Info.plist").path)
        await #expect(throws: HostRuntimeDeploymentError.invalidBundle) {
            try await deployment.inspectPublished(published)
        }
    }

    @Test @MainActor func earlyStartupAllowsTheAuthenticatedHostAndPreferencesToBeInstalled() async throws {
        let fixture = try Fixture(key: Fixture.key("d"))
        let preferences = PreferencesStore(directory: fixture.base)
        try preferences.save(Preferences(appearance: .nightSlate))
        let model = AppModel(host: UnavailableTerminalHost(reason: Strings.hostAuthenticating), isDemo: false)

        await model.start()

        let host = DemoTerminalHost(seedDirectory: fixture.base)
        model.installAuthenticatedComposition(host: host, preferencesStore: preferences,
                                              hostLifecycle: nil, hostUpgrades: nil)
        await model.start()

        #expect(model.preferences.appearance == .nightSlate)
        #expect(await model.host.sessions().isEmpty == false)
        try await model.prepareToQuit(ending: nil)
    }

    @Test func authenticatedCandidateInspectionPrecedesNamespaceStorageAndPreferences() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        let gate = MaintenancePeerGate()
        let access = AuthAccessCounter()
        let deployment = HostRuntimeDeployment(
            baseDirectory: fixture.base,
            signatureVerifier: { _, expectation in
                try await gate.arriveAndWait()
                return Self.matchingTrust(expectation)
            },
            publisherProvider: { Self.publisher })

        let task = Task {
            try await BackgroundHostService.prepareComposition(
                desktopNamespace: Self.productionNamespace,
                supportBundle: app,
                applicationSupport: fixture.base,
                cacheRoot: fixture.cacheRoot,
                temporaryBase: fixture.base.appendingPathComponent("Temporary"),
                deployment: deployment,
                onNamespaceAccess: { _ in access.increment() },
                registrationEvidence: { _ in .notRegistered })
        }
        try await gate.waitUntilEntered()
        #expect(access.count == 0)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent("MuxHaven").path))
        await gate.release()
        let composition = try await task.value
        #expect(access.count == 1)
        #expect(composition.lifecycle != nil)
        #expect(FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent("MuxHaven").path))
    }

    @Test func cleanCompositionBootstrapsManagedWithoutCreatingLegacyPaths() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        let temporary = fixture.base.appendingPathComponent("Temporary", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let probe = Probe()

        let composition = try await BackgroundHostService.prepareComposition(
            desktopNamespace: Self.productionNamespace,
            supportBundle: app,
            applicationSupport: fixture.base,
            cacheRoot: fixture.cacheRoot,
            temporaryBase: temporary,
            deployment: deployment(fixture, probe: probe),
            registrationEvidence: { _ in .notRegistered })

        #expect(composition.lifecycle != nil)
        let managed = fixture.base.appendingPathComponent("MuxHaven/Hosts/\(Self.productionNamespace)")
        #expect(FileManager.default.fileExists(
            atPath: managed.appendingPathComponent("directory.sqlite").path))
        // A first managed bootstrap must not create the legacy singleton's
        // durable or temporary runtime directory or its catalogue.
        #expect(!FileManager.default.fileExists(
            atPath: fixture.cacheRoot.appendingPathComponent("mh").path))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent("MuxHaven/Sessions").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.cacheRoot.path).isEmpty)
    }

    @Test func malformedCandidateDoesNotHideExistingManagedIncumbent() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        try FileManager.default.removeItem(
            at: app.appendingPathComponent("Contents/Resources/host-build.json"))
        let managed = try HostServicePaths.managedHostDirectory(
            namespace: Self.productionNamespace, base: fixture.base)
        let store = try HostDirectoryStore(directory: managed, verifiedFreshNamespace: true)
        _ = store
        let temporary = fixture.base.appendingPathComponent("Temporary", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let access = AuthAccessCounter()

        let composition = try await BackgroundHostService.prepareComposition(
            desktopNamespace: Self.productionNamespace,
            supportBundle: app,
            applicationSupport: fixture.base,
            cacheRoot: fixture.cacheRoot,
            temporaryBase: temporary,
            deployment: deployment(fixture, probe: Probe()),
            onNamespaceAccess: { _ in access.increment() },
            registrationEvidence: { _ in .notRegistered })

        #expect(composition.lifecycle != nil)
        #expect(access.count == 1,
                "The authenticated desktop namespace and incumbent are independent of the candidate")
        #expect(FileManager.default.fileExists(
            atPath: managed.appendingPathComponent("directory.sqlite").path))
    }

    @Test func malformedCandidateDoesNotHideExistingLegacyOwner() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        try FileManager.default.removeItem(
            at: app.appendingPathComponent("Contents/Resources/host-build.json"))
        let catalogue = try HostServicePaths.catalogueDirectory(
            namespace: Self.productionNamespace, base: fixture.base)
        _ = try SessionStore(directory: catalogue)
        let temporary = fixture.base.appendingPathComponent("Temporary", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let access = AuthAccessCounter()

        let composition = try await BackgroundHostService.prepareComposition(
            desktopNamespace: Self.productionNamespace,
            supportBundle: app,
            applicationSupport: fixture.base,
            cacheRoot: fixture.cacheRoot,
            temporaryBase: temporary,
            deployment: deployment(fixture, probe: Probe()),
            onNamespaceAccess: { _ in access.increment() },
            registrationEvidence: { _ in .notRegistered })

        #expect(composition.lifecycle != nil)
        #expect(access.count == 1)
        #expect(try SessionStore(directory: catalogue, readOnly: true).count() == 0)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.cacheRoot.appendingPathComponent("mh").path))
    }

    @Test func malformedCandidateKeepsRegisteredWALRecoveryOnTheLegacyRoute() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        try FileManager.default.removeItem(
            at: app.appendingPathComponent("Contents/Resources/host-build.json"))
        // A donor left open while copying leaves the newest record in an
        // uncheckpointed WAL, so discovery cannot certify the catalogue without
        // the registered legacy owner's own recovery.
        let donor = try HostServicePaths.catalogueDirectory(
            namespace: Self.productionNamespace + ".donor", base: fixture.base)
        _ = try SessionStore(directory: donor)
        let store = try SessionStore(directory: donor)
        try store.save(RetainedSession(
            generation: UUID(),
            terminal: TerminalSession(title: "Only in WAL", workingDirectory: "/tmp",
                                      harness: .shell, process: .exited(code: 0))))
        let catalogue = try HostServicePaths.catalogueDirectory(
            namespace: Self.productionNamespace, base: fixture.base)
        for suffix in ["", "-wal"] {
            let source = donor.appendingPathComponent("sessions.sqlite" + suffix)
            let destination = catalogue.appendingPathComponent("sessions.sqlite" + suffix)
            try FileManager.default.copyItem(at: source, to: destination)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }
        withExtendedLifetime(store) {}
        #expect(LegacyHostAdoption.catalogueEvidence(at: catalogue) == .walRecoveryRequired)
        let temporary = fixture.base.appendingPathComponent("Temporary", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let discovery = await HostServiceDiscovery.inspect(
            namespace: Self.productionNamespace, applicationSupport: fixture.base,
            cacheRoot: fixture.cacheRoot, temporaryBase: temporary,
            registration: { .enabled })
        #expect(discovery == .legacyRoutingOnly(.registered, catalogue: catalogue))
        let access = AuthAccessCounter()

        let composition = try await BackgroundHostService.prepareComposition(
            desktopNamespace: Self.productionNamespace,
            supportBundle: app,
            applicationSupport: fixture.base,
            cacheRoot: fixture.cacheRoot,
            temporaryBase: temporary,
            deployment: deployment(fixture, probe: Probe()),
            onNamespaceAccess: { _ in access.increment() },
            registrationEvidence: { _ in .enabled })

        #expect(composition.lifecycle != nil)
        #expect(access.count == 1)
        // Positive routing evidence composes the compatibility layout. It is
        // neither affirmative absence for a first managed bootstrap nor
        // authority to import the legacy catalogue.
        let managed = try HostServicePaths.managedHostDirectory(
            namespace: Self.productionNamespace, base: fixture.base)
        let directory = try HostDirectoryStore(directory: managed, create: false)
        #expect(!directory.supportsSurfaceLifecycle)
        #expect(try await directory.managedOrigin().isCleanBootstrap == false)
        #expect(try await directory.legacyAdoption() == nil)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.cacheRoot.appendingPathComponent("mh").path))
    }

    @Test func malformedCandidateCannotBootstrapACleanNamespace() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        try FileManager.default.removeItem(
            at: app.appendingPathComponent("Contents/Resources/host-build.json"))
        let access = AuthAccessCounter()

        await #expect(throws: (any Error).self) {
            try await BackgroundHostService.prepareComposition(
                desktopNamespace: Self.productionNamespace,
                supportBundle: app,
                applicationSupport: fixture.base,
                cacheRoot: fixture.cacheRoot,
                temporaryBase: fixture.base.appendingPathComponent("Temporary"),
                deployment: deployment(fixture, probe: Probe()),
                onNamespaceAccess: { _ in access.increment() },
                registrationEvidence: { _ in .notRegistered })
        }
        #expect(access.count == 0)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent("MuxHaven").path))
    }

    @Test func damagedLegacyCatalogueFailsClosedBeforeCreatingManagedState() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        let temporary = fixture.base.appendingPathComponent("Temporary", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let catalogue = try HostServicePaths.catalogueDirectory(
            namespace: Self.productionNamespace, base: fixture.base)
        let database = catalogue.appendingPathComponent("sessions.sqlite")
        try Data("not sqlite".utf8).write(to: database)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: database.path)
        let probe = Probe()

        await #expect(throws: HostLifecycleIssue.self) {
            try await BackgroundHostService.prepareComposition(
                desktopNamespace: Self.productionNamespace,
                supportBundle: app,
                applicationSupport: fixture.base,
                cacheRoot: fixture.cacheRoot,
                temporaryBase: temporary,
                deployment: self.deployment(fixture, probe: probe),
                registrationEvidence: { _ in .notRegistered })
        }

        #expect(!FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent(
                "MuxHaven/Hosts/\(Self.productionNamespace)").path))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.cacheRoot.appendingPathComponent("mh").path))
    }

    @Test func existingLegacyCatalogueDoesNotCreateTheDurableEndpoint() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        let temporary = fixture.base.appendingPathComponent("Temporary", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let catalogue = try HostServicePaths.catalogueDirectory(
            namespace: Self.productionNamespace, base: fixture.base)
        _ = try SessionStore(directory: catalogue)
        let probe = Probe()

        let composition = try await BackgroundHostService.prepareComposition(
            desktopNamespace: Self.productionNamespace,
            supportBundle: app,
            applicationSupport: fixture.base,
            cacheRoot: fixture.cacheRoot,
            temporaryBase: temporary,
            deployment: deployment(fixture, probe: probe),
            registrationEvidence: { _ in .notRegistered })

        #expect(composition.lifecycle != nil)
        // Describing the incumbent must not prepare the durable endpoint that
        // the legacy writer would guard on its next launch.
        #expect(!FileManager.default.fileExists(
            atPath: fixture.cacheRoot.appendingPathComponent("mh").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
    }

    @Test func heldTemporaryOwnerKeepsPrecedenceWithoutADurableEndpoint() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        // The pre-upgrade socket path is length-limited; use a short disposable
        // base instead of the descriptive application-support path.
        let temporary = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("mht-" + UUID().uuidString.prefix(8), isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        let temporaryPaths = try HostServicePaths(
            namespace: Self.productionNamespace, base: temporary)
        let owner = try HostServiceOwnership(paths: temporaryPaths)
        let probe = Probe()

        let composition = try await BackgroundHostService.prepareComposition(
            desktopNamespace: Self.productionNamespace,
            supportBundle: app,
            applicationSupport: fixture.base,
            cacheRoot: fixture.cacheRoot,
            temporaryBase: temporary,
            deployment: deployment(fixture, probe: probe),
            registrationEvidence: { _ in .notRegistered })

        #expect(composition.lifecycle != nil)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.cacheRoot.appendingPathComponent("mh").path))
        withExtendedLifetime(owner) {}
    }

    @Test func failedAuthenticationNeverTouchesNamespaceStorageOrPreferences() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        let access = AuthAccessCounter()
        let deployment = HostRuntimeDeployment(
            baseDirectory: fixture.base,
            signatureVerifier: { _, _ in throw HostCodeSignatureError.invalidSignature },
            publisherProvider: { Self.publisher })

        await #expect(throws: (any Error).self) {
            try await BackgroundHostService.prepareComposition(
                desktopNamespace: Self.productionNamespace,
                supportBundle: app,
                applicationSupport: fixture.base,
                cacheRoot: fixture.cacheRoot,
                temporaryBase: fixture.base.appendingPathComponent("Temporary"),
                deployment: deployment,
                onNamespaceAccess: { _ in access.increment() })
        }
        #expect(access.count == 0)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent("MuxHaven").path))
    }

    @Test func mismatchedAuthenticatedNamespaceNeverTouchesDesktopStorage() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let app = try fixture.makeApp(at: "Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        let access = AuthAccessCounter()
        let deployment = HostRuntimeDeployment(
            baseDirectory: fixture.base,
            signatureVerifier: { _, expectation in Self.matchingTrust(expectation) },
            publisherProvider: { Self.publisher })

        await #expect(throws: HostNamespaceBindingError.mixed) {
            try await BackgroundHostService.prepareComposition(
                desktopNamespace: Self.developmentNamespace,
                supportBundle: app,
                applicationSupport: fixture.base,
                cacheRoot: fixture.cacheRoot,
                temporaryBase: fixture.base.appendingPathComponent("Temporary"),
                deployment: deployment,
                onNamespaceAccess: { _ in access.increment() })
        }
        #expect(access.count == 0)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent("MuxHaven").path))
    }

    @Test func sameKeyReusesPublishedRuntimeWithoutDesktopMutationOrServiceInvocation() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "desktop a'b 雪/Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        let probe = Probe()
        let deployment = deployment(fixture, probe: probe)

        let first = try await deployment.stage(source)
        let expected = expectedDevelopmentURL(fixture, namespace: Self.developmentNamespace, key: key)
        #expect(first.standardizedFileURL == expected.standardizedFileURL)
        let manifestBefore = try bytes(of: first.appendingPathComponent("Contents/Resources/host-build.json"))
        let hostBefore = try bytes(of: first.appendingPathComponent("Contents/MacOS/muxhaven-host"))
        let rootIdentity = try #require(
            try FileManager.default.attributesOfItem(atPath: first.path)[.systemFileNumber] as? NSNumber)
            .intValue

        let second = try await deployment.stage(source)
        #expect(second.standardizedFileURL == first.standardizedFileURL)
        #expect(try bytes(of: first.appendingPathComponent("Contents/Resources/host-build.json")) == manifestBefore)
        #expect(try bytes(of: first.appendingPathComponent("Contents/MacOS/muxhaven-host")) == hostBefore)
        #expect(try #require(
            try FileManager.default.attributesOfItem(atPath: first.path)[.systemFileNumber] as? NSNumber)
            .intValue == rootIdentity)
        #expect(await probe.invocationCount() == 0)

        // A desktop-only replacement rebuilds the same support source elsewhere;
        // the published runtime keeps its identity and bytes.
        try FileManager.default.removeItem(at: fixture.base.appendingPathComponent("desktop a'b 雪"))
        let replacement = try fixture.makeApp(at: "replacement desktop/Desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        let third = try await deployment.stage(replacement)
        #expect(third.standardizedFileURL == first.standardizedFileURL)
        #expect(try bytes(of: first.appendingPathComponent("Contents/Resources/host-build.json")) == manifestBefore)
        #expect(try bytes(of: first.appendingPathComponent("Contents/MacOS/muxhaven-host")) == hostBefore)
        #expect(await probe.invocationCount() == 0)
        let inspected = try await deployment.inspectPublished(first)
        #expect(inspected.key == key)
        #expect(inspected.namespace == Self.developmentNamespace)
        #expect(inspected.bundleURL.standardizedFileURL == expected.standardizedFileURL)
        #expect(inspected.bundleRelativePath ==
                "Development/\(Self.developmentNamespace)/Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app")
    }

    @Test func tamperedOrForeignRuntimeIsRejectedWithoutInvocation() async throws {
        let key = try Fixture.key("b")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "source.app")
        let probe = Probe()
        let deployment = deployment(fixture, probe: probe)
        let published = try await deployment.stage(source)

        let manifest = published.appendingPathComponent("Contents/Resources/host-build.json")
        let replacement = try JSONEncoder().encode(HostBuildIdentity(key: Fixture.key("c"), inputsSchema: 1))
        try replacement.write(to: manifest)
        await #expect(throws: HostRuntimeDeploymentError.self) {
            try await deployment.service(.status, bundle: published)
        }
        #expect(await probe.invocationCount() == 0)

        let foreign = try fixture.makeApp(at: "foreign.app")
        let info = foreign.appendingPathComponent("Contents/Info.plist")
        var object = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any])
        object["CFBundleIdentifier"] = "org.example.foreign"
        try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0).write(to: info)
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(foreign) }
        #expect(await probe.invocationCount() == 0)

        let unsigned = try fixture.makeApp(at: "unsigned.app")
        let rejecting = HostRuntimeDeployment(
            baseDirectory: fixture.base,
            signatureVerifier: { _, _ in throw HostRuntimeDeploymentError.invalidSignature },
            publisherProvider: { Self.publisher },
            serviceRunner: { _, _, _, _ in
                await probe.invoked(URL(fileURLWithPath: "/unused"), .register)
                return HostServiceProcessResult(status: 0, standardOutput: "enabled\n", standardError: "")
            })
        await #expect(throws: HostRuntimeDeploymentError.self) { try await rejecting.stage(unsigned) }
        #expect(await probe.invocationCount() == 0)
    }

    @Test func unsafeLinksPermissionsAndPartialStagingAreRejected() async throws {
        let key = try Fixture.key("d")
        let fixture = try Fixture(key: key)
        let probe = Probe()
        let deployment = deployment(fixture, probe: probe)

        let linked = try fixture.makeApp(at: "linked.app")
        try FileManager.default.createSymbolicLink(
            at: linked.appendingPathComponent("Contents/Resources/foreign"),
            withDestinationURL: fixture.base.appendingPathComponent("outside"))
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(linked) }

        let hardlinked = try fixture.makeApp(at: "hardlinked.app")
        #expect(link(hardlinked.appendingPathComponent("Contents/MacOS/muxhaven-host").path,
                     hardlinked.appendingPathComponent("Contents/Resources/host-link").path) == 0)
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(hardlinked) }

        let writable = try fixture.makeApp(at: "writable.app", namespace: Self.productionNamespace,
                                           key: Fixture.key("9"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o777],
            ofItemAtPath: writable.appendingPathComponent("Contents/MacOS/muxhaven-host").path)
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(writable) }

        let publicExecutable = try fixture.makeApp(at: "public executable.app", key: Fixture.key("8"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: publicExecutable.appendingPathComponent("Contents/MacOS/muxhaven-host").path)
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(publicExecutable) }

        let publicMetadata = try fixture.makeApp(at: "public metadata.app", key: Fixture.key("7"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: publicMetadata.appendingPathComponent("Contents/Resources/host-build.json").path)
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(publicMetadata) }

        let publicDirectory = try fixture.makeApp(at: "public directory.app", key: Fixture.key("6"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: publicDirectory.appendingPathComponent("Contents/MacOS").path)
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(publicDirectory) }

        let partialRoot = expectedDevelopmentURL(fixture, namespace: Self.developmentNamespace, key: key)
        try FileManager.default.createDirectory(at: partialRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let sentinel = partialRoot.appendingPathComponent("sentinel")
        try Data("preserve".utf8).write(to: sentinel)
        let source = try fixture.makeApp(at: "source.app", key: key)
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(source) }
        #expect(try String(contentsOf: sentinel, encoding: .utf8) == "preserve")
        #expect(await probe.invocationCount() == 0)
    }

    @Test func sourceReplacementDuringVerificationIsRejected() async throws {
        let key = try Fixture.key("e")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "source.app")
        let backup = fixture.base.appendingPathComponent("source-backup.app")
        let swapped = SwappedOnce()
        let deployment = HostRuntimeDeployment(
            baseDirectory: fixture.base,
            signatureVerifier: { url, expectation in
                if await swapped.takeFirst() {
                    try FileManager.default.moveItem(at: url, to: backup)
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                }
                return Self.matchingTrust(expectation)
            },
            publisherProvider: { Self.publisher },
            serviceRunner: { _, _, _, _ in
                HostServiceProcessResult(status: 0, standardOutput: "enabled\n", standardError: "")
            })
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(source) }
        #expect(!FileManager.default.fileExists(atPath: expectedDevelopmentURL(
            fixture, namespace: Self.developmentNamespace, key: key).path))
    }

    private actor SwappedOnce {
        private var used = false
        func takeFirst() -> Bool {
            guard !used else { return false }
            used = true
            return true
        }
    }

    @Test func copiedStageReplacementDuringVerificationIsRejected() async throws {
        let key = try Fixture.key("6")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "source.app")
        let replacement = try fixture.makeApp(at: "replacement.app", key: key)
        let probe = Probe()
        let deployment = deployment(fixture, probe: probe, verifier: { url, expectation in
            await probe.verified(url, expectation)
            if url.path.contains("/.stage-") {
                try self.replaceRoot(url, with: replacement)
            }
            return Self.matchingTrust(expectation)
        })
        await #expect(throws: HostRuntimeDeploymentError.self) { try await deployment.stage(source) }
        #expect(!FileManager.default.fileExists(atPath: expectedDevelopmentURL(
            fixture, namespace: Self.developmentNamespace, key: key).path))
        #expect(await probe.invocationCount() == 0)
    }

    @Test func existingRuntimeReplacementDuringValidationIsRejected() async throws {
        let key = try Fixture.key("5")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "source.app")
        let probe = Probe()
        let initial = deployment(fixture, probe: probe)
        let published = try await initial.stage(source)
        let replacing = deployment(fixture, probe: probe, verifier: { url, expectation in
            await probe.verified(url, expectation)
            if url.standardizedFileURL == published.standardizedFileURL {
                try self.replaceRoot(url, with: source)
            }
            return Self.matchingTrust(expectation)
        })
        await #expect(throws: HostRuntimeDeploymentError.self) { try await replacing.stage(source) }
        await #expect(throws: HostRuntimeDeploymentError.self) {
            try await replacing.service(.status, bundle: published)
        }
        #expect(await probe.invocationCount() == 0)
    }

    @Test func serviceReplacementDuringVerificationIsRejected() async throws {
        let key = try Fixture.key("4")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "source.app")
        let probe = Probe()
        let initial = deployment(fixture, probe: probe)
        let published = try await initial.stage(source)
        let replacing = deployment(fixture, probe: probe, verifier: { url, expectation in
            await probe.verified(url, expectation)
            if url.standardizedFileURL == published.standardizedFileURL {
                try self.replaceRoot(url, with: source)
            }
            return Self.matchingTrust(expectation)
        })
        await #expect(throws: HostRuntimeDeploymentError.self) {
            try await replacing.service(.register, bundle: published)
        }
        #expect(await probe.invocationCount() == 0)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func serviceHandoffReplacementIsRejectedBeforeLaunch() async throws {
        let key = try Fixture.key("9")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "source.app")
        try installLaunchScript(at: source, marker: "executed-original")
        let probe = Probe()
        let initial = deployment(fixture, probe: probe)
        let published = try await initial.stage(source)

        let replacement = try fixture.makeApp(at: "replacement.app", key: key)
        try installLaunchScript(at: replacement, marker: "executed-replacement")

        // The injected wrapper suspends after all deployment verification but
        // before the production launch worker. Replacing the published tree in
        // that window must fail at the worker's immediate pre-exec check.
        let gate = HandoffGate()
        let handoff = HostRuntimeDeployment(
            baseDirectory: fixture.base,
            signatureVerifier: { url, expectation in
                await probe.verified(url, expectation)
                return Self.matchingTrust(expectation)
            },
            publisherProvider: { Self.publisher },
            serviceRunner: { executable, action, identity, trust in
                await gate.suspend()
                return try await HostRuntimeDeployment.runServiceProcess(executable, action, identity, trust)
            })
        let task = Task { try await handoff.service(.status, bundle: published) }
        guard await gate.waitUntilSuspended() else {
            await gate.resume()
            Issue.record("the service handoff did not suspend")
            return
        }
        try replaceRoot(published, with: replacement)
        await gate.resume()
        await #expect(throws: HostRuntimeDeploymentError.changedDuringStaging) {
            try await task.value
        }
        #expect(!FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent("executed-original").path))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.base.appendingPathComponent("executed-replacement").path))
    }

    private func installLaunchScript(at app: URL, marker: String) throws {
        let executable = app.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let script = """
        #!/bin/sh
        : > "$(dirname "$0")/../../../../../../../\(marker)" || exit 9
        printf 'enabled\\n'
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    private actor HandoffGate {
        private var suspended = false
        private var continuation: CheckedContinuation<Void, Never>?

        func suspend() async {
            suspended = true
            await withCheckedContinuation { self.continuation = $0 }
        }

        func waitUntilSuspended() async -> Bool {
            for _ in 0..<2000 {
                if suspended { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    @Test func signingIdentityAndNamespaceAreIsolated() async throws {
        let productionKey = try Fixture.key("f")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: productionKey)
        let probe = Probe()

        let productionSource = try fixture.makeApp(at: "production.app")
        let production = deployment(fixture, probe: probe)
        let productionURL = try await production.stage(productionSource)
        #expect(productionURL.standardizedFileURL ==
                expectedProductionURL(fixture, key: productionKey).standardizedFileURL)
        let expectations = await probe.expectations()
        #expect(expectations.last?.identifier == "\(Self.productionNamespace).hostruntime.\(productionKey.rawValue)")
        #expect(expectations.last?.kind == .developerID)
        #expect(expectations.last?.teamIdentifier == Self.publisher)

        let adHocProduction = deployment(fixture, probe: probe, verifier: { _, expectation in
            HostSupportBundleTrust(
                main: HostCodeSignatureTrust(kind: .adHoc,
                                             identifier: expectation.identifier ?? "",
                                             teamIdentifier: nil),
                hostExecutable: HostCodeSignatureTrust(kind: .adHoc, identifier: "host", teamIdentifier: nil),
                hookExecutable: HostCodeSignatureTrust(kind: .adHoc, identifier: "hook", teamIdentifier: nil),
                hostExecutableIdentity: Self.hostExecutableIdentity)
        })
        let secondProduction = try fixture.makeApp(at: "ad hoc production.app", key: Fixture.key("1"))
        await #expect(throws: HostRuntimeDeploymentError.self) {
            try await adHocProduction.stage(secondProduction)
        }

        let developmentKey = try Fixture.key("2")
        let developmentFixture = try Fixture(key: developmentKey)
        let development = deployment(developmentFixture, probe: probe, verifier: { _, expectation in
            HostSupportBundleTrust(
                main: HostCodeSignatureTrust(kind: .developerID,
                                             identifier: expectation.identifier ?? "",
                                             teamIdentifier: Self.publisher),
                hostExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "host",
                                                       teamIdentifier: Self.publisher),
                hookExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "hook",
                                                       teamIdentifier: Self.publisher),
                hostExecutableIdentity: Self.hostExecutableIdentity)
        })
        let developmentSource = try developmentFixture.makeApp(at: "development.app")
        await #expect(throws: HostRuntimeDeploymentError.self) {
            try await development.stage(developmentSource)
        }
        #expect(!FileManager.default.fileExists(atPath: expectedDevelopmentURL(
            developmentFixture, namespace: Self.developmentNamespace, key: developmentKey).path))

        let adHocFixture = try Fixture(key: try Fixture.key("3"))
        let adHoc = deployment(adHocFixture, probe: probe)
        let adHocSource = try adHocFixture.makeApp(at: "ad hoc.app")
        let adHocURL = try await adHoc.stage(adHocSource)
        #expect(adHocURL.standardizedFileURL == expectedDevelopmentURL(
            adHocFixture, namespace: Self.developmentNamespace, key: try Fixture.key("3")).standardizedFileURL)
        #expect(await probe.invocationCount() == 0)
    }

    @Test func foreignPublisherAndMisleadingCandidateIdentityAreRejected() async throws {
        let key = try Fixture.key("0")
        let fixture = try Fixture(namespace: Self.productionNamespace, key: key)
        let source = try fixture.makeApp(at: "production.app")
        let probe = Probe()

        let foreign = deployment(fixture, probe: probe, verifier: { _, expectation in
            HostSupportBundleTrust(
                main: HostCodeSignatureTrust(kind: .developerID,
                                             identifier: expectation.identifier ?? "",
                                             teamIdentifier: "FOREIGNTEAM"),
                hostExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "host",
                                                       teamIdentifier: "FOREIGNTEAM"),
                hookExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "hook",
                                                       teamIdentifier: "FOREIGNTEAM"),
                hostExecutableIdentity: Self.hostExecutableIdentity)
        })
        await #expect(throws: HostRuntimeDeploymentError.self) { try await foreign.stage(source) }
        #expect(!FileManager.default.fileExists(atPath: expectedProductionURL(fixture, key: key).path))

        let misleading = deployment(fixture, probe: probe, verifier: { _, expectation in
            HostSupportBundleTrust(
                main: HostCodeSignatureTrust(kind: .developerID,
                                             identifier: "org.example.foreign",
                                             teamIdentifier: Self.publisher),
                hostExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "host",
                                                       teamIdentifier: Self.publisher),
                hookExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "hook",
                                                       teamIdentifier: Self.publisher),
                hostExecutableIdentity: Self.hostExecutableIdentity)
        })
        await #expect(throws: HostRuntimeDeploymentError.self) { try await misleading.stage(source) }
        #expect(!FileManager.default.fileExists(atPath: expectedProductionURL(fixture, key: key).path))

        let missingPublisher = HostRuntimeDeployment(
            baseDirectory: fixture.base,
            signatureVerifier: { _, expectation in Self.matchingTrust(expectation) },
            publisherProvider: { throw HostRuntimeDeploymentError.untrustedPublisher },
            serviceRunner: { _, _, _, _ in
                HostServiceProcessResult(status: 0, standardOutput: "enabled\n", standardError: "")
            })
        await #expect(throws: HostRuntimeDeploymentError.self) { try await missingPublisher.stage(source) }
        #expect(await probe.invocationCount() == 0)
    }

    @Test func publishedRuntimeUsesPrivateModesAndRejectsPublicMutations() async throws {
        let key = try Fixture.key("b")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "source.app")
        let probe = Probe()
        let deployment = deployment(fixture, probe: probe)
        let published = try await deployment.stage(source)

        for relative in ["", "Contents", "Contents/MacOS", "Contents/Helpers",
                         "Contents/Resources", "Contents/Library", "Contents/Library/LaunchAgents"] {
            let path = relative.isEmpty ? published.path : published.appendingPathComponent(relative).path
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber == 0o700)
        }
        #expect(try FileManager.default.attributesOfItem(
            atPath: published.appendingPathComponent("Contents/Info.plist").path)[.posixPermissions] as? NSNumber == 0o600)
        #expect(try FileManager.default.attributesOfItem(
            atPath: published.appendingPathComponent("Contents/Resources/host-build.json").path)[.posixPermissions] as? NSNumber == 0o600)
        #expect(try FileManager.default.attributesOfItem(
            atPath: published.appendingPathComponent("Contents/MacOS/muxhaven-host").path)[.posixPermissions] as? NSNumber == 0o700)

        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: published.appendingPathComponent("Contents/MacOS").path)
        await #expect(throws: HostRuntimeDeploymentError.self) {
            try await deployment.service(.status, bundle: published)
        }
        #expect(await probe.invocationCount() == 0)
    }

    @Test func serviceUsesOnlyTheStagedExecutableAndDecodesObservedStatus() async throws {
        let key = try Fixture.key("3")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "source.app")
        let probe = Probe()
        let primary = deployment(fixture, probe: probe,
                                 output: HostServiceRegistration.requiresApproval.rawValue + "\n")
        let published = try await primary.stage(source)
        let registration = try await primary.service(.register, bundle: published)
        #expect(registration == .requiresApproval)
        let invocation = try #require(await probe.lastInvocation())
        #expect(invocation.0.standardizedFileURL ==
                published.appendingPathComponent("Contents/MacOS/muxhaven-host").standardizedFileURL)
        #expect(invocation.1 == .register)
        #expect(await probe.invocationCount() == 1)

        let failing = deployment(fixture, probe: probe, output: "enabled\n", status: 64)
        await #expect(throws: HostRuntimeDeploymentError.self) {
            try await failing.service(.unregister, bundle: published)
        }

        let malformed = deployment(fixture, probe: probe, output: "not-a-registration\n")
        await #expect(throws: HostRuntimeDeploymentError.self) {
            try await malformed.service(.status, bundle: published)
        }

        let foreign = fixture.base.appendingPathComponent("foreign published.app", isDirectory: true)
        try FileManager.default.copyItem(at: published, to: foreign)
        await #expect(throws: HostRuntimeDeploymentError.self) {
            try await primary.service(.status, bundle: foreign)
        }
        #expect(await probe.invocationCount() == 3)
    }

    // MARK: - Suspended launch and dynamic code identity

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func suspendedServiceLaunchRejectsWholeValidReplacementBundleAfterFinalTreeInspection() async throws {
        let key = try Fixture.key("a")
        let fixture = try Fixture(key: key)
        let originalMarker = fixture.base.appendingPathComponent("original-executed")
        let replacementMarker = fixture.base.appendingPathComponent("replacement-executed")
        let source = try makeNativeApp(in: fixture, at: "native source.app",
                                       hostSource: reportSource(marker: originalMarker))
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.base)
        let published = try await deployment.stage(source)
        let trust = try verifiedBundleTrust(at: published)
        let treeIdentity = try HostRuntimeTreeIdentity.capture(published)
        let executable = published.appendingPathComponent("Contents/MacOS/muxhaven-host")

        // A and B are complete, separately ad-hoc-signed support bundles with the
        // same bundle/signing identifiers and different arm64 CodeDirectory hashes.
        let replacement = try makeNativeApp(in: fixture, at: "native replacement.app",
                                            hostSource: reportSource(marker: replacementMarker))
        let replacementTrust = try verifiedBundleTrust(at: replacement)
        #expect(replacementTrust.main.identifier == trust.main.identifier)
        #expect(replacementTrust.hostExecutable.identifier == trust.hostExecutable.identifier)
        #expect(replacementTrust.hostExecutableIdentity != trust.hostExecutableIdentity)

        let originalBundle = fixture.base.appendingPathComponent("original-bundle.app", isDirectory: true)
        let gate = PIDGate()
        let hooks = HostServiceProcessLauncher.Hooks(
            afterTreeCheckBeforeSpawn: {
                // Replace the whole valid bundle after the final tree inspection.
                try FileManager.default.moveItem(at: published, to: originalBundle)
                try FileManager.default.copyItem(at: replacement, to: published)
            },
            afterSpawnBeforeValidation: { pid in
                await gate.reached(pid)
                // The suspended child is B, but the pathname again contains the
                // exact A bundle whose CodeDirectory hash was verified. Only the
                // exact dynamic requirement can reject the loaded B.
                try FileManager.default.removeItem(at: published)
                try FileManager.default.moveItem(at: originalBundle, to: published)
            })

        await #expect(throws: HostRuntimeDeploymentError.invalidSignature) {
            try await HostServiceProcessLauncher.run(
                executable: executable,
                arguments: ["--service", HostServiceAction.status.rawValue],
                identity: treeIdentity,
                expectedHostExecutable: trust.hostExecutable,
                expectedHostIdentity: trust.hostExecutableIdentity,
                timeout: .seconds(5),
                hooks: hooks)
        }
        #expect(!FileManager.default.fileExists(atPath: originalMarker.path))
        #expect(!FileManager.default.fileExists(atPath: replacementMarker.path))
        let pid = try #require(await gate.wait())
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func dynamicRequirementRejectsSameIdentifierCodeWithDifferentCodeDirectoryHash() throws {
        let key = try Fixture.key("8")
        let fixture = try Fixture(key: key)
        let originalMarker = fixture.base.appendingPathComponent("requirement-original-executed")
        let replacementMarker = fixture.base.appendingPathComponent("requirement-replacement-executed")
        let original = try makeNativeApp(in: fixture, at: "requirement original.app",
                                         hostSource: reportSource(marker: originalMarker))
        let replacement = try makeNativeApp(in: fixture, at: "requirement replacement.app",
                                            hostSource: reportSource(marker: replacementMarker))
        let originalTrust = try verifiedBundleTrust(at: original)
        let replacementTrust = try verifiedBundleTrust(at: replacement)
        #expect(replacementTrust.main.identifier == originalTrust.main.identifier)
        #expect(replacementTrust.hostExecutable.identifier == originalTrust.hostExecutable.identifier)
        #expect(replacementTrust.hostExecutableIdentity != originalTrust.hostExecutableIdentity)

        let executable = replacement.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let pid = try spawnSuspended(executable, arguments: ["--service", HostServiceAction.status.rawValue])
        var needsCleanup = true
        defer { if needsCleanup { killAndReap(pid) } }

        // B is a complete valid bundle and satisfies its own exact dynamic
        // requirement. Only A's CodeDirectory hash must distinguish it.
        try HostCodeSignatureVerifier.validateDynamicRequirement(
            pid: pid,
            expected: replacementTrust.hostExecutable,
            identity: replacementTrust.hostExecutableIdentity)

        #expect(throws: HostCodeSignatureError.invalidSignature) {
            try HostCodeSignatureVerifier.validateDynamicRequirement(
                pid: pid,
                expected: originalTrust.hostExecutable,
                identity: originalTrust.hostExecutableIdentity)
        }
        #expect(!FileManager.default.fileExists(atPath: originalMarker.path))
        #expect(!FileManager.default.fileExists(atPath: replacementMarker.path))
        killAndReap(pid)
        needsCleanup = false
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func dynamicRequirementConjoinsCDHashWithPublisherAndIdentifier() throws {
        let identity = HostExecutableCodeIdentity(
            architecture: .arm64, codeDirectoryHash: String(repeating: "b", count: 40))
        let adHoc = try HostCodeSignatureVerifier.dynamicRequirement(
            expected: HostCodeSignatureTrust(kind: .adHoc, identifier: "muxhaven-host",
                                             teamIdentifier: nil),
            identity: identity)
        let adHocText = try requirementText(adHoc)
        #expect(adHocText.contains("identifier \"muxhaven-host\""))
        #expect(adHocText.contains("cdhash H\"\(identity.codeDirectoryHash)\""))

        let developerID = try HostCodeSignatureVerifier.dynamicRequirement(
            expected: HostCodeSignatureTrust(kind: .developerID,
                                             identifier: "org.example.host",
                                             teamIdentifier: "TEAMID1234"),
            identity: identity)
        let developerIDText = try requirementText(developerID)
        #expect(developerIDText.contains("anchor apple generic"))
        #expect(developerIDText.contains("certificate leaf[field.1.2.840.113635.100.6.1.13]"))
        #expect(developerIDText.contains("identifier \"org.example.host\""))
        #expect(developerIDText.contains("certificate leaf[subject.OU] = TEAMID1234"))
        #expect(developerIDText.contains("cdhash H\"\(identity.codeDirectoryHash)\""))
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func pathReplacementAfterSpawnNeverAuthorizesReplacementExecutable() async throws {
        let key = try Fixture.key("b")
        let fixture = try Fixture(key: key)
        let originalMarker = fixture.base.appendingPathComponent("loaded-executed")
        let replacementMarker = fixture.base.appendingPathComponent("path-executed")
        let source = try makeNativeApp(in: fixture, at: "loaded source.app",
                                       hostSource: reportSource(marker: originalMarker))
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.base)
        let published = try await deployment.stage(source)
        let trust = try verifiedBundleTrust(at: published)
        let treeIdentity = try HostRuntimeTreeIdentity.capture(published)
        let executable = published.appendingPathComponent("Contents/MacOS/muxhaven-host")

        let replacement = try makeNativeApp(in: fixture, at: "path replacement.app",
                                            hostSource: reportSource(marker: replacementMarker))
        let replacementTrust = try verifiedBundleTrust(at: replacement)
        #expect(replacementTrust.main.identifier == trust.main.identifier)
        #expect(replacementTrust.hostExecutable.identifier == trust.hostExecutable.identifier)
        #expect(replacementTrust.hostExecutableIdentity != trust.hostExecutableIdentity)
        let gate = PIDGate()
        let hooks = HostServiceProcessLauncher.Hooks(
            afterSpawnBeforeValidation: { pid in
                await gate.reached(pid)
                try self.replaceRoot(published, with: replacement)
            })

        // Loading A then replacing the path with whole valid B may reject A
        // because its enclosing bundle seal changed; if it authenticates the
        // loaded A image, the output must belong to A and never execute B.
        var launchedOriginal = false
        do {
            let result = try await HostServiceProcessLauncher.run(
                executable: executable,
                arguments: ["--service", HostServiceAction.status.rawValue],
                identity: treeIdentity,
                expectedHostExecutable: trust.hostExecutable,
                expectedHostIdentity: trust.hostExecutableIdentity,
                timeout: .seconds(5),
                hooks: hooks)
            launchedOriginal = true
            #expect(result.status == 0)
            #expect(result.standardOutput.contains("bundle=\(published.path)\n"))
            #expect(result.standardOutput.contains("identifier=\(trust.main.identifier)\n"))
            #expect(result.standardOutput.contains("argv0=\(executable.path)\n"))
            #expect(result.standardOutput.contains("argv1=--service\n"))
            #expect(result.standardOutput.contains("argv2=status\n"))
        } catch let error as HostRuntimeDeploymentError {
            #expect(error == .invalidSignature)
        }
        #expect(!FileManager.default.fileExists(atPath: replacementMarker.path))
        if launchedOriginal {
            #expect(FileManager.default.fileExists(atPath: originalMarker.path))
        }
        let pid = try #require(await gate.wait())
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func unchangedServiceLaunchReportsOwnBundleAndArguments() async throws {
        let key = try Fixture.key("3")
        let fixture = try Fixture(key: key)
        let marker = fixture.base.appendingPathComponent("unchanged-executed")
        let source = try makeNativeApp(in: fixture, at: "unchanged source.app",
                                       hostSource: reportSource(marker: marker))
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.base)
        let published = try await deployment.stage(source)
        let trust = try verifiedBundleTrust(at: published)
        let treeIdentity = try HostRuntimeTreeIdentity.capture(published)
        let executable = published.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let gate = PIDGate()
        let hooks = HostServiceProcessLauncher.Hooks(
            afterResume: { pid in await gate.reached(pid) })

        let result = try await HostServiceProcessLauncher.run(
            executable: executable,
            arguments: ["--service", HostServiceAction.status.rawValue],
            identity: treeIdentity,
            expectedHostExecutable: trust.hostExecutable,
            expectedHostIdentity: trust.hostExecutableIdentity,
            timeout: .seconds(5),
            hooks: hooks)
        #expect(result.status == 0)
        #expect(result.standardOutput.contains("bundle=\(published.path)\n"))
        #expect(result.standardOutput.contains("identifier=\(trust.main.identifier)\n"))
        #expect(result.standardOutput.contains("argv0=\(executable.path)\n"))
        #expect(result.standardOutput.contains("argv1=--service\n"))
        #expect(result.standardOutput.contains("argv2=status\n"))
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let pid = try #require(await gate.wait())
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func cancellationWhileSuspendedKillsAndReapsWithoutResume() async throws {
        let key = try Fixture.key("c")
        let fixture = try Fixture(key: key)
        let marker = fixture.base.appendingPathComponent("suspended-executed")
        let source = try makeNativeApp(in: fixture, at: "cancel source.app",
                                       hostSource: markerSource(marker: marker))
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.base)
        let published = try await deployment.stage(source)
        let trust = try verifiedBundleTrust(at: published)
        let treeIdentity = try HostRuntimeTreeIdentity.capture(published)
        let executable = published.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let gate = PIDGate()
        let hooks = HostServiceProcessLauncher.Hooks(
            afterSpawnBeforeValidation: { pid in
                await gate.reached(pid)
                try await Task.sleep(for: .seconds(60))
            })

        let task = Task {
            try await HostServiceProcessLauncher.run(
                executable: executable,
                arguments: ["--service", HostServiceAction.status.rawValue],
                identity: treeIdentity,
                expectedHostExecutable: trust.hostExecutable,
                expectedHostIdentity: trust.hostExecutableIdentity,
                timeout: .seconds(30),
                hooks: hooks)
        }
        let pid = try #require(await gate.wait())
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func cancellationAfterValidationBeforeResumeDecisionKillsWithoutResume() async throws {
        let key = try Fixture.key("7")
        let fixture = try Fixture(key: key)
        let marker = fixture.base.appendingPathComponent("post-validation-executed")
        let source = try makeNativeApp(in: fixture, at: "post validation source.app",
                                       hostSource: markerSource(marker: marker))
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.base)
        let published = try await deployment.stage(source)
        let trust = try verifiedBundleTrust(at: published)
        let treeIdentity = try HostRuntimeTreeIdentity.capture(published)
        let executable = published.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let pidGate = PIDGate()
        let validationGate = HandoffGate()
        let hooks = HostServiceProcessLauncher.Hooks(
            afterSpawnBeforeValidation: { pid in await pidGate.reached(pid) },
            afterValidationBeforeResumeDecision: {
                await validationGate.suspend()
            })

        let task = Task {
            try await HostServiceProcessLauncher.run(
                executable: executable,
                arguments: ["--service", HostServiceAction.status.rawValue],
                identity: treeIdentity,
                expectedHostExecutable: trust.hostExecutable,
                expectedHostIdentity: trust.hostExecutableIdentity,
                timeout: .seconds(30),
                hooks: hooks)
        }
        #expect(await validationGate.waitUntilSuspended())
        task.cancel()
        await validationGate.resume()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        let pid = try #require(await pidGate.wait())
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func deadlineWhileSuspendedKillsAndReapsWithoutResume() async throws {
        let key = try Fixture.key("d")
        let fixture = try Fixture(key: key)
        let marker = fixture.base.appendingPathComponent("deadline-executed")
        let source = try makeNativeApp(in: fixture, at: "deadline source.app",
                                       hostSource: markerSource(marker: marker))
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.base)
        let published = try await deployment.stage(source)
        let trust = try verifiedBundleTrust(at: published)
        let treeIdentity = try HostRuntimeTreeIdentity.capture(published)
        let executable = published.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let gate = PIDGate()
        let hooks = HostServiceProcessLauncher.Hooks(
            afterSpawnBeforeValidation: { pid in
                await gate.reached(pid)
                try await Task.sleep(for: .milliseconds(500))
            })

        let start = ContinuousClock.now
        await #expect(throws: HostRuntimeDeploymentError.timedOut) {
            try await HostServiceProcessLauncher.run(
                executable: executable,
                arguments: ["--service", HostServiceAction.status.rawValue],
                identity: treeIdentity,
                expectedHostExecutable: trust.hostExecutable,
                expectedHostIdentity: trust.hostExecutableIdentity,
                timeout: .milliseconds(100),
                hooks: hooks)
        }
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        let pid = try #require(await gate.wait())
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func deadlineAfterResumeTerminatesAndReapsChild() async throws {
        let key = try Fixture.key("e")
        let fixture = try Fixture(key: key)
        let marker = fixture.base.appendingPathComponent("running-executed")
        let ready = fixture.base.appendingPathComponent("running-ready")
        let source = try makeNativeApp(in: fixture, at: "running source.app",
                                       hostSource: longRunningSource(marker: marker, ready: ready))
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.base)
        let published = try await deployment.stage(source)
        let trust = try verifiedBundleTrust(at: published)
        let treeIdentity = try HostRuntimeTreeIdentity.capture(published)
        let executable = published.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let gate = PIDGate()
        let hooks = HostServiceProcessLauncher.Hooks(
            afterResume: { pid in
                await gate.reached(pid)
                _ = await self.waitForFile(ready, timeout: .seconds(2))
            })

        let start = ContinuousClock.now
        await #expect(throws: HostRuntimeDeploymentError.timedOut) {
            try await HostServiceProcessLauncher.run(
                executable: executable,
                arguments: ["--service", HostServiceAction.status.rawValue],
                identity: treeIdentity,
                expectedHostExecutable: trust.hostExecutable,
                expectedHostIdentity: trust.hostExecutableIdentity,
                timeout: .milliseconds(500),
                hooks: hooks)
        }
        #expect(await waitForFile(ready))
        #expect(FileManager.default.fileExists(atPath: marker.path))
        #expect(ContinuousClock.now - start < .seconds(5))
        let pid = try #require(await gate.wait())
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func cancellationAfterResumeTerminatesAndReapsChild() async throws {
        let key = try Fixture.key("f")
        let fixture = try Fixture(key: key)
        let marker = fixture.base.appendingPathComponent("cancelled-running-executed")
        let ready = fixture.base.appendingPathComponent("cancelled-running-ready")
        let source = try makeNativeApp(in: fixture, at: "cancelled running source.app",
                                       hostSource: longRunningSource(marker: marker, ready: ready))
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.base)
        let published = try await deployment.stage(source)
        let trust = try verifiedBundleTrust(at: published)
        let treeIdentity = try HostRuntimeTreeIdentity.capture(published)
        let executable = published.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let gate = PIDGate()
        let hooks = HostServiceProcessLauncher.Hooks(
            afterResume: { pid in
                await gate.reached(pid)
                try await Task.sleep(for: .seconds(60))
            })

        let task = Task {
            try await HostServiceProcessLauncher.run(
                executable: executable,
                arguments: ["--service", HostServiceAction.status.rawValue],
                identity: treeIdentity,
                expectedHostExecutable: trust.hostExecutable,
                expectedHostIdentity: trust.hostExecutableIdentity,
                timeout: .seconds(30),
                hooks: hooks)
        }
        let pid = try #require(await gate.wait())
        #expect(await waitForFile(ready))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func serviceLaunchDrainsBoundedConcurrentOutputWithoutDeadlock() async throws {
        let key = try Fixture.key("1")
        let fixture = try Fixture(key: key)
        let source = try makeNativeApp(in: fixture, at: "output source.app",
                                       hostSource: excessOutputSource())
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.base)
        let published = try await deployment.stage(source)
        let trust = try verifiedBundleTrust(at: published)
        let treeIdentity = try HostRuntimeTreeIdentity.capture(published)
        let executable = published.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let gate = PIDGate()
        let hooks = HostServiceProcessLauncher.Hooks(
            afterResume: { pid in await gate.reached(pid) })

        let result = try await HostServiceProcessLauncher.run(
            executable: executable,
            arguments: ["--service", HostServiceAction.status.rawValue],
            identity: treeIdentity,
            expectedHostExecutable: trust.hostExecutable,
            expectedHostIdentity: trust.hostExecutableIdentity,
            timeout: .seconds(10),
            hooks: hooks)
        #expect(result.status == 0)
        #expect(result.standardOutput.utf8.count == HostServiceProcessLauncher.retainedOutputLimit)
        #expect(result.standardError.utf8.count == HostServiceProcessLauncher.retainedOutputLimit)
        let pid = try #require(await gate.wait())
        expectReaped(pid)
    }

    @Test(.enabled(if: NativeSigningTests.enabled, NativeSigningTests.reason))
    func signedNonMachOHostExecutableHasNoLaunchIdentity() throws {
        let key = try Fixture.key("2")
        let fixture = try Fixture(key: key)
        let app = try fixture.makeApp(at: "text host.app")
        try sign(app.appendingPathComponent("Contents/Helpers/muxhaven-hook"),
                 identifier: "muxhaven-hook")
        try sign(app.appendingPathComponent("Contents/MacOS/muxhaven-host"),
                 identifier: "muxhaven-host")
        try sign(app, identifier: fixture.bundleIdentifier)
        #expect(throws: HostCodeSignatureError.invalidSignature) {
            try verifiedBundleTrust(at: app)
        }
    }

    @Test func serviceCommandParsingPreservesServeAndStopModes() throws {
        #expect(try HostServiceCommand.parse([]) ==
                .serve(HostServiceCommand.ServeOptions(namespace: Self.productionNamespace, storagePath: nil,
                                                       socketBase: nil, stopIfIdle: false)))
        #expect(try HostServiceCommand.parse([
            "--namespace", Self.developmentNamespace, "--storage-path", "/private/tmp/db",
            "--socket-base", "/private/tmp", "--stop-if-idle",
        ]) == .serve(HostServiceCommand.ServeOptions(namespace: Self.developmentNamespace, storagePath: "/private/tmp/db",
                                                      socketBase: "/private/tmp", stopIfIdle: true)))
        #expect(try HostServiceCommand.parse(["--service", "status"]) == .service(.status))
        #expect(try HostServiceCommand.parse(["--service", "register"]) == .service(.register))
        #expect(try HostServiceCommand.parse(["--service", "unregister"]) == .service(.unregister))

        for arguments in [
            ["--storage-path", "relative"],
            ["--socket-base", "relative"],
            ["--namespace"],
            ["--unknown"],
            ["--service"],
            ["--service", "unknown"],
            ["--service", "status", "--namespace", Self.developmentNamespace],
            ["--namespace", Self.developmentNamespace, "--service", "status"],
        ] {
            #expect(throws: TerminalHostError.self) { try HostServiceCommand.parse(arguments) }
        }
    }

    @Test func managedServeRejectsCatalogueAndSocketOverridesBeforeOpening() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-managed-overrides-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let foreignStorage = base.appendingPathComponent("foreign-db")
        for options in [
            HostServiceCommand.ServeOptions(storagePath: foreignStorage.path),
            HostServiceCommand.ServeOptions(socketBase: base.path),
        ] {
            #expect(throws: TerminalHostError.self) {
                try HostServiceCommand.validateManagedServe(options)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: foreignStorage.path))
        try HostServiceCommand.validateManagedServe(HostServiceCommand.ServeOptions())
    }

    @Test func legacyServePreferencesFollowStorageOverrideWithoutOpeningDefaultApplicationSupport() throws {
        // The injected base is the only application-support location this test
        // can touch. No default application-support lookup is performed.
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("MH-preference-root-" + UUID().uuidString,
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let storage = base.appendingPathComponent("override-store", isDirectory: true)
        let support = { base }

        // A storage override names the catalogue this legacy Host serves, so its
        // launch preferences must not stay in any other application-support
        // location. This applies to production and development namespaces.
        for namespace in [Self.productionNamespace, Self.developmentNamespace] {
            #expect(try HostServiceCommand.preferencesDirectory(
                namespace: namespace, storagePath: storage.path,
                applicationSupport: support) == storage,
                "a legacy storage override must own both the catalogue and its launch preferences")
        }
        // Without an override the existing per-namespace locations stay intact.
        #expect(try HostServiceCommand.preferencesDirectory(
            namespace: Self.developmentNamespace, storagePath: nil,
            applicationSupport: support) == base
                .appendingPathComponent("MuxHaven/Instances/\(Self.developmentNamespace)",
                                        isDirectory: true))
        #expect(try HostServiceCommand.preferencesDirectory(
            namespace: Self.productionNamespace, storagePath: nil,
            applicationSupport: support) == base
                .appendingPathComponent("MuxHaven", isDirectory: true))
        #expect(!FileManager.default.fileExists(atPath: storage.path),
                "the decision must not create or migrate the preference directory")
    }

    @Test func ownBundleServiceMetadataMustMatchItsAgentPlist() throws {
        let key = try Fixture.key("c")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "source.app")
        let bundle = try #require(Bundle(url: source))
        let verifier: HostServiceCommand.SignatureVerifier = { bundleURL, expectation in
            #expect(bundleURL.standardizedFileURL == source.standardizedFileURL)
            #expect(expectation.kind == .adHoc)
            return HostSupportBundleTrust(
                main: HostCodeSignatureTrust(kind: .adHoc,
                                             identifier: "\(Self.developmentNamespace).hostruntime.\(key.rawValue)",
                                             teamIdentifier: nil),
                hostExecutable: HostCodeSignatureTrust(kind: .adHoc, identifier: "host", teamIdentifier: nil),
                hookExecutable: HostCodeSignatureTrust(kind: .adHoc, identifier: "hook", teamIdentifier: nil),
                hostExecutableIdentity: Self.hostExecutableIdentity)
        }
        let deployment = try HostServiceCommand.deployment(
            for: bundle, signatureVerifier: verifier,
            executingExecutable: source.appendingPathComponent("Contents/MacOS/muxhaven-host"))
        #expect(deployment.namespace == Self.developmentNamespace)
        #expect(deployment.label == "\(Self.developmentNamespace).host.\(key.rawValue)")
        #expect(deployment.plistName == "\(Self.developmentNamespace).host.\(key.rawValue).plist")
        #expect(HostServiceCommand.registration(for: .enabled) == .enabled)
        #expect(HostServiceCommand.registration(for: .requiresApproval) == .requiresApproval)
        #expect(HostServiceCommand.registration(for: .notRegistered) == .notRegistered)
        #expect(HostServiceCommand.registration(for: .notFound) == .notRegistered)
        #expect(HostServiceCommand.registration(for: .notRegistered) != .unavailable)

        let plist = source.appendingPathComponent("Contents/Library/LaunchAgents/\(deployment.plistName)")
        var object = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        object["Label"] = "org.example.foreign"
        try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0).write(to: plist)
        #expect(throws: (any Error).self) {
            try HostServiceCommand.deployment(for: bundle, signatureVerifier: verifier,
                                              executingExecutable: source.appendingPathComponent("Contents/MacOS/muxhaven-host"))
        }

        let missing = try fixture.makeApp(at: "missing.app")
        try FileManager.default.removeItem(at: missing.appendingPathComponent("Contents/Resources/host-build.json"))
        #expect(throws: (any Error).self) {
            try HostServiceCommand.deployment(for: Bundle(url: missing)!, signatureVerifier: verifier,
                                              executingExecutable: missing.appendingPathComponent("Contents/MacOS/muxhaven-host"))
        }
    }

    @Test func serviceBoundaryRejectsAdHocProductionAndMismatchedNestedPublisher() throws {
        let key = try Fixture.key("d")
        let production = try Fixture(namespace: Self.productionNamespace, key: key)
        let productionApp = try production.makeApp(at: "production.app")
        let productionBundle = try #require(Bundle(url: productionApp))
        let executable = productionApp.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let adHoc: HostServiceCommand.SignatureVerifier = { _, expectation in
            HostSupportBundleTrust(
                main: HostCodeSignatureTrust(kind: .adHoc, identifier: expectation.identifier ?? "",
                                             teamIdentifier: nil),
                hostExecutable: HostCodeSignatureTrust(kind: .adHoc, identifier: "host", teamIdentifier: nil),
                hookExecutable: HostCodeSignatureTrust(kind: .adHoc, identifier: "hook", teamIdentifier: nil),
                hostExecutableIdentity: Self.hostExecutableIdentity)
        }
        #expect(throws: (any Error).self) {
            try HostServiceCommand.deployment(for: productionBundle, signatureVerifier: adHoc,
                                              executingExecutable: executable)
        }

        let distribution: HostServiceCommand.SignatureVerifier = { _, expectation in
            HostSupportBundleTrust(
                main: HostCodeSignatureTrust(kind: .developerID, identifier: expectation.identifier ?? "",
                                             teamIdentifier: Self.publisher),
                hostExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "host",
                                                       teamIdentifier: Self.publisher),
                hookExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "hook",
                                                       teamIdentifier: "FOREIGNTEAM"),
                hostExecutableIdentity: Self.hostExecutableIdentity)
        }
        #expect(throws: (any Error).self) {
            try HostServiceCommand.deployment(for: productionBundle, signatureVerifier: distribution,
                                              executingExecutable: executable)
        }

        let development = try Fixture(key: try Fixture.key("e"))
        let developmentApp = try development.makeApp(at: "development.app")
        let developmentBundle = try #require(Bundle(url: developmentApp))
        let developerIDDevelopment: HostServiceCommand.SignatureVerifier = { _, expectation in
            HostSupportBundleTrust(
                main: HostCodeSignatureTrust(kind: .developerID, identifier: expectation.identifier ?? "",
                                             teamIdentifier: Self.publisher),
                hostExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "host",
                                                       teamIdentifier: Self.publisher),
                hookExecutable: HostCodeSignatureTrust(kind: .developerID, identifier: "hook",
                                                       teamIdentifier: Self.publisher),
                hostExecutableIdentity: Self.hostExecutableIdentity)
        }
        #expect(throws: (any Error).self) {
            try HostServiceCommand.deployment(
                for: developmentBundle, signatureVerifier: developerIDDevelopment,
                executingExecutable: developmentApp.appendingPathComponent("Contents/MacOS/muxhaven-host"))
        }
    }

    @Test func missingNestedSupportMetadataFailsClosedButLegacyDesktopDoesNot() throws {
        let key = try Fixture.key("f")
        let fixture = try Fixture(key: key)
        let source = try fixture.makeApp(at: "desktop.app/Contents/Helpers/MuxHavenHostRuntime.app")
        let info = source.appendingPathComponent("Contents/Info.plist")
        var object = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any])
        object.removeValue(forKey: "MuxHavenDeploymentNamespace")
        try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0).write(to: info)
        #expect(throws: (any Error).self) {
            try HostServiceCommand.deploymentNamespace(for: Bundle(url: source)!)
        }

        let renamed = try fixture.makeApp(at: "renamed support.app", key: Fixture.key("1"))
        let renamedInfo = renamed.appendingPathComponent("Contents/Info.plist")
        var renamedObject = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: renamedInfo), format: nil) as? [String: Any])
        renamedObject.removeValue(forKey: "MuxHavenDeploymentNamespace")
        try PropertyListSerialization.data(fromPropertyList: renamedObject, format: .xml, options: 0).write(to: renamedInfo)
        #expect(throws: (any Error).self) {
            try HostServiceCommand.deploymentNamespace(for: Bundle(url: renamed)!)
        }

        let legacy = try fixture.makeApp(at: "MuxHaven.app")
        try FileManager.default.removeItem(at: legacy.appendingPathComponent("Contents/Resources/host-build.json"))
        let legacyInfo = legacy.appendingPathComponent("Contents/Info.plist")
        var legacyObject = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: legacyInfo), format: nil) as? [String: Any])
        legacyObject.removeValue(forKey: "MuxHavenDeploymentNamespace")
        try PropertyListSerialization.data(fromPropertyList: legacyObject, format: .xml, options: 0).write(to: legacyInfo)
        #expect(try HostServiceCommand.deploymentNamespace(for: Bundle(url: legacy)!) == nil)
    }

    @Test func inspectionCannotAuthorizeRemoval() async throws {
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
            let deployment = fixture.deployment(MaintenanceScript(), probe: probe)
            let inspected = try await deployment.inspectForRetirement(
                fixture.sourceVerified.published.bundleURL)
            #expect(inspected.published.key == fixture.sourceKey)

            // Inspection's authenticity evidence cannot be paired with a forged
            // receipt to authorize deletion; only the guarded retirement call
            // exists and it revalidates the durable exact receipt.
            let forged = HostRetirementReceipt(
                host: HostReference(hostID: fixture.sourceRuntime.hostID,
                                    generation: UUID()),
                directoryRevision: receipt.directoryRevision)
            let result = await deployment.retire(
                fixture.sourceRuntime, receipt: forged, directory: fixture.directory)
            #expect(result == .deferred(fixture.sourceKey, .staleReview))
            #expect(await probe.removeCount() == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementRemovalDeletesOnlyTheVerifiedPublishedTree() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let before = try fixture.sourceStore.count()
            let reference = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: fixture.sourceGeneration)
            let receipt = try await fixture.sourceHost.prepareRetirement(expected: reference)
            let probe = MaintenanceProbe()
            let deployment = fixture.deployment(MaintenanceScript(), probe: probe)

            let result = await deployment.retire(
                fixture.sourceRuntime, receipt: receipt, directory: fixture.directory)
            #expect(result == .retired(fixture.sourceKey))
            #expect(!FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
            #expect(try fixture.sourceStore.count() == before)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func replacementPublicationCannotBeRemoved() async throws {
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
            let script = MaintenanceScript(proofReplacesPublicationBeforeRemoval: true)
            let deployment = fixture.deployment(script, probe: probe)

            let result = await deployment.retire(
                fixture.sourceRuntime, receipt: receipt, directory: fixture.directory)
            #expect(result == .deferred(fixture.sourceKey, .invalidRuntime))
            #expect(await probe.removeCount() == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func serviceValuesHaveStableWireRepresentations() throws {
        #expect(HostServiceAction.register.rawValue == "register")
        #expect(HostServiceAction.status.rawValue == "status")
        #expect(HostServiceAction.unregister.rawValue == "unregister")
        #expect(HostServiceRegistration.enabled.rawValue == "enabled")
        #expect(HostServiceRegistration.requiresApproval.rawValue == "requiresApproval")
        #expect(HostServiceRegistration.notRegistered.rawValue == "notRegistered")
        #expect(HostServiceRegistration.unavailable.rawValue == "unavailable")
        #expect(String(decoding: try JSONEncoder().encode(HostServiceAction.register), as: UTF8.self) == "\"register\"")
        #expect(try JSONDecoder().decode(HostServiceRegistration.self,
                                        from: Data("\"requiresApproval\"".utf8)) == .requiresApproval)
    }
}
#endif
