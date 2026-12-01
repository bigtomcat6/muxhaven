// Disposable feasibility fixture for the Host service-layout gate.
//
// It is not a product entry point and not installed. It only manages agents in the
// test namespace, refuses every other identifier, and its service mode writes a
// bounded heartbeat/identity marker instead of owning a PTY or any other process.
import CryptoKit
import Darwin
import Foundation
import ServiceManagement

private let testPrefix = "org.muxhaven.test.hostlayout."
private let maximumMarkerWrites = 240

private enum FixtureError: Error {
    case usage(String)
    case invalid(String)
}

/// Dotted identifiers only; no empty, leading or trailing component and no path syntax.
private func isSafeIdentifier(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 160 else { return false }
    var previousWasDot = false
    for character in value {
        if character == "." {
            if previousWasDot { return false }
            previousWasDot = true
        } else if (character.isASCII && (character.isLetter || character.isNumber)) || character == "-" {
            previousWasDot = false
        } else {
            return false
        }
    }
    return !previousWasDot
}

private func isTestPlistName(_ value: String) -> Bool {
    // The legacy singleton filename is modelled as well; its label must still be
    // inside the test namespace, so the guard cannot reach production services.
    if value == "MuxHavenHost.plist" { return true }
    guard value.hasPrefix(testPrefix), value.hasSuffix(".plist") else { return false }
    let stem = String(value.dropLast(".plist".count))
    return isSafeIdentifier(stem)
}

private func parseArguments() throws -> (mode: String, plistName: String, marker: String?) {
    var arguments = Array(CommandLine.arguments.dropFirst())
    guard let first = arguments.first else { throw FixtureError.usage("missing mode") }
    let mode: String
    if ["register", "status", "unregister", "serve"].contains(first) {
        mode = first
        arguments.removeFirst()
    } else if first == "--namespace" {
        // The immutable support agent starts its own Host as `muxhaven-host
        // --namespace <test-namespace>` with no explicit mode. That is the
        // marker-writing serve path; its namespace and owning plist remain
        // subject to the strict checks below.
        mode = "serve"
    } else {
        throw FixtureError.usage("unknown mode")
    }
    var plistName: String?
    var marker: String?
    var namespace: String?
    while let key = arguments.first {
        arguments.removeFirst()
        guard arguments.count >= 1 else { throw FixtureError.usage("missing option value") }
        let value = arguments.removeFirst()
        switch key {
        case "--plist-name": plistName = value
        case "--marker": marker = value
        case "--namespace": namespace = value
        default: throw FixtureError.usage("unknown option")
        }
    }
    if let namespace {
        guard namespace.hasPrefix(testPrefix), isSafeIdentifier(namespace) else {
            throw FixtureError.invalid("namespace-outside-test-namespace")
        }
    }
    if plistName == nil, mode == "serve" {
        let directory = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchAgents")
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
              entries.count == 1, let only = entries.first else {
            throw FixtureError.invalid("serve-agent-plist-is-not-unique")
        }
        plistName = only
        marker = ProcessInfo.processInfo.environment["MUXHAVEN_FIXTURE_MARKER"]
    }
    guard let plist = plistName else { throw FixtureError.usage("missing --plist-name") }
    guard isTestPlistName(plist) else { throw FixtureError.invalid("plist-name-outside-test-namespace") }
    return (mode, plist, marker)
}

private struct AgentPlist {
    let label: String
    let bundleProgram: String
}

private struct Identity {
    let bundleID: String
    let label: String
    let hostID: String
}

private func loadAgentPlist(_ name: String, bundle: Bundle) throws -> AgentPlist {
    let url = bundle.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(name)")
    guard FileManager.default.fileExists(atPath: url.path) else { throw FixtureError.invalid("agent-plist-missing") }
    let data = try Data(contentsOf: url)
    guard let object = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let label = object["Label"] as? String,
          let bundleProgram = object["BundleProgram"] as? String
    else { throw FixtureError.invalid("agent-plist-shape") }
    guard label.hasPrefix(testPrefix), isSafeIdentifier(label) else {
        throw FixtureError.invalid("label-outside-test-namespace")
    }
    guard !bundleProgram.hasPrefix("/"), bundleProgram.hasPrefix("Contents/MacOS/") else {
        throw FixtureError.invalid("bundle-program-not-bundle-relative")
    }
    return AgentPlist(label: label, bundleProgram: bundleProgram)
}

private func makeIdentity(_ agent: AgentPlist, bundle: Bundle) throws -> Identity {
    guard let bundleID = bundle.bundleIdentifier, bundleID.hasPrefix(testPrefix), isSafeIdentifier(bundleID) else {
        throw FixtureError.invalid("bundle-identifier-outside-test-namespace")
    }
    let declared = bundle.bundleURL.appendingPathComponent(agent.bundleProgram).resolvingSymlinksInPath()
    guard let executable = bundle.executableURL?.resolvingSymlinksInPath(), executable.path == declared.path else {
        throw FixtureError.invalid("bundle-program-is-not-own-executable")
    }
    let version = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    // Host identity is derived from the signed deployment identity, not from a
    // caller-supplied value, so collapsing the deployment namespace collapses it.
    let digest = SHA256.hash(data: Data("\(bundleID)\n\(agent.label)\n\(version)".utf8))
    let hostID = digest.map { String(format: "%02x", $0) }.joined()
    return Identity(bundleID: bundleID, label: agent.label, hostID: hostID)
}

private func emit(_ key: String, _ value: String) {
    print("\(key)=\(value)")
}

private func statusName(_ status: SMAppService.Status) -> String {
    switch status {
    case .notRegistered: "not-registered"
    case .enabled: "enabled"
    case .requiresApproval: "requires-approval"
    case .notFound: "not-found"
    @unknown default: "unknown"
    }
}

private func writeMarker(identity: Identity, path: String) throws {
    // The marker is the fixture's entire persistent footprint. Accept only an
    // absolute path in an existing, user-owned, private directory that is not
    // application or library storage; the harness owns creating and removing it.
    guard path.hasPrefix("/"), path.hasSuffix(".json"), !path.contains("/../") else {
        throw FixtureError.invalid("marker-path-not-absolute")
    }
    let url = URL(fileURLWithPath: path)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isDirectory),
          isDirectory.boolValue
    else { throw FixtureError.invalid("marker-directory-missing") }
    let directory = url.deletingLastPathComponent().resolvingSymlinksInPath()
    guard directory.path != "/", !directory.path.hasPrefix("/Library/") else {
        throw FixtureError.invalid("marker-directory-outside-disposable-root")
    }
    let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
    guard (attributes[.ownerAccountID] as? NSNumber)?.intValue == Int(geteuid()) else {
        throw FixtureError.invalid("marker-directory-foreign-owner")
    }
    let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    guard mode & 0o077 == 0 else { throw FixtureError.invalid("marker-directory-not-private") }

    let startedAt = Date().timeIntervalSince1970
    let pid = Int(getpid())
    // One running service instance is one generation; reuse must not restart it.
    let generation = String(format: "%d-%.3f", pid, startedAt)
    for sequence in 0..<maximumMarkerWrites {
        let payload: [String: Any] = [
            "bundleID": identity.bundleID,
            "generation": generation,
            "hostID": identity.hostID,
            "label": identity.label,
            "pid": pid,
            "seq": sequence,
            "startedAt": startedAt,
            "updatedAt": Date().timeIntervalSince1970,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try publishRestricted(data, to: url, sequence: sequence)
        Thread.sleep(forTimeInterval: 0.5)
    }
}

private func publishRestricted(_ data: Data, to url: URL, sequence: Int) throws {
    // launchd does not reliably pass the shell umask to a service, and Foundation's
    // atomic write publishes its temporary file with default (often 0644/0666)
    // permissions. Create a fresh temporary file with 0600 and rename it into place,
    // so the marker is never visible with a broader mode, not even between creation
    // and a later chmod. O_EXCL guarantees this creation supplies the mode instead
    // of truncating a pre-existing, possibly broader, file.
    let temporary = url.deletingLastPathComponent()
        .appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(sequence).tmp")
    let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw FixtureError.invalid("marker-temporary-create-failed") }
    var closed = false
    defer { if !closed { close(descriptor) } }
    let written = data.withUnsafeBytes { buffer -> Int in
        guard let base = buffer.baseAddress else { return 0 }
        var offset = 0
        while offset < buffer.count {
            let count = write(descriptor, base.advanced(by: offset), buffer.count - offset)
            if count <= 0 { return -1 }
            offset += count
        }
        return offset
    }
    guard written == data.count else {
        closed = true
        close(descriptor)
        unlink(temporary.path)
        throw FixtureError.invalid("marker-write-failed")
    }
    guard close(descriptor) == 0 else {
        closed = true
        unlink(temporary.path)
        throw FixtureError.invalid("marker-write-failed")
    }
    closed = true
    guard rename(temporary.path, url.path) == 0 else {
        unlink(temporary.path)
        throw FixtureError.invalid("marker-publish-failed")
    }
}

private func emitMarker(_ path: String, identity: Identity) {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else {
        emit("marker", "missing")
        return
    }
    let sequence = object["seq"] as? Int ?? -1
    let updatedAt = object["updatedAt"] as? Double ?? 0
    let pid = object["pid"] as? Int ?? -1
    let hostID = object["hostID"] as? String ?? ""
    let generation = object["generation"] as? String ?? ""
    emit("marker-seq", String(sequence))
    emit("marker-updated-at", String(format: "%.3f", updatedAt))
    emit("marker-pid", String(pid))
    emit("marker-generation", generation)
    emit("marker-alive", pid > 0 && kill(pid_t(pid), 0) == 0 ? "true" : "false")
    emit("marker-host-id-matches", hostID == identity.hostID ? "true" : "false")
}

private func run() throws {
    let arguments = try parseArguments()
    let bundle = Bundle.main
    guard bundle.bundleURL.pathExtension == "app" else { throw FixtureError.invalid("not-an-app-bundle") }
    let agent = try loadAgentPlist(arguments.plistName, bundle: bundle)
    let identity = try makeIdentity(agent, bundle: bundle)

    emit("bundle-id", identity.bundleID)
    emit("label", identity.label)
    emit("plist-name", arguments.plistName)
    emit("host-id", identity.hostID)

    if arguments.mode == "serve" {
        guard let marker = arguments.marker else { throw FixtureError.usage("missing --marker") }
        try writeMarker(identity: identity, path: marker)
        return
    }

    let service = SMAppService.agent(plistName: arguments.plistName)
    emit("status-before", statusName(service.status))
    // A mutation is only successful when the requested state was observed. The
    // operator and the harness must see pending approval as a stop, not as success.
    var mutationFailed = false
    switch arguments.mode {
    case "register":
        if service.status == .enabled {
            // The identical key is already registered: reuse must not restart it.
            emit("result", "reused")
        } else {
            do {
                try service.register()
                switch service.status {
                case .enabled: emit("result", "registered")
                case .requiresApproval:
                    emit("result", "registered-requires-approval")
                    mutationFailed = true
                default:
                    emit("result", "not-enabled")
                    mutationFailed = true
                }
            } catch {
                let error = error as NSError
                emit("result", "error")
                emit("error-domain", error.domain)
                emit("error-code", String(error.code))
                mutationFailed = true
            }
        }
    case "unregister":
        let before = service.status
        if before == .notRegistered {
            emit("result", "already-unregistered")
        } else {
            do {
                try service.unregister()
                // Success is acknowledged only after the explicit final status
                // below. not-found is not an acknowledgment.
            } catch {
                let error = error as NSError
                emit("result", "error")
                emit("error-domain", error.domain)
                emit("error-code", String(error.code))
                mutationFailed = true
            }
        }
        if !mutationFailed {
            switch service.status {
            case .notRegistered:
                if before != .notRegistered { emit("result", "unregistered") }
            case .notFound:
                emit("result", "not-found")
                mutationFailed = true
            case .enabled:
                emit("result", "unregistered-not-confirmed")
                mutationFailed = true
            case .requiresApproval:
                emit("result", "unregistered-not-confirmed")
                mutationFailed = true
            @unknown default:
                emit("result", "unregistered-not-confirmed")
                mutationFailed = true
            }
        }
    default:
        emit("result", "observed")
    }
    emit("status-after", statusName(service.status))
    if let marker = arguments.marker { emitMarker(marker, identity: identity) }
    if mutationFailed { exit(4) }
}

do {
    try run()
} catch let error as FixtureError {
    switch error {
    case .usage:
        emit("result", "usage-error")
        exit(2)
    case .invalid(let reason):
        emit("result", "invalid")
        emit("error", reason)
        exit(2)
    }
} catch {
    let error = error as NSError
    emit("result", "error")
    emit("error-domain", error.domain)
    emit("error-code", String(error.code))
    exit(3)
}
