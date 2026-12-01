import Foundation
import MuxHavenCore
import MuxHavenIngress
#if canImport(Darwin)
import CoreFoundation
import Darwin

private enum QueryError: Error { case invalid, unmanaged }

private func harness(_ name: String) -> HarnessKind? {
    switch name {
    case "claude": .claudeCode
    case "codex": .codexCLI
    case "opencode": .opencode
    default: nil
    }
}

private func absolutePath(_ path: String?) throws -> URL {
    guard let path, path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
          path.utf8.count <= StatusIngressMessage.maximumEncodedBytes,
          !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw QueryError.invalid }
    let url = URL(fileURLWithPath: path)
    guard HarnessLaunchArguments.isLocalFileURL(url) else { throw QueryError.invalid }
    return url
}

private func checkDeadline(_ deadline: ContinuousClock.Instant) throws {
    guard ContinuousClock.now < deadline else { throw QueryError.invalid }
}

private func nulFields(_ fields: [String]) throws -> Data {
    var bytes = Data()
    for field in fields {
        guard !field.utf8.contains(0), field.utf8.count < StatusIngressMessage.maximumEncodedBytes - bytes.count else {
            throw QueryError.invalid
        }
        bytes.append(contentsOf: field.utf8)
        bytes.append(0)
    }
    return bytes
}

private func launchArguments(_ arguments: [String], environment: [String: String],
                             until deadline: ContinuousClock.Instant) throws -> Data {
    guard arguments.count >= 3, arguments[1] == "launch-args", let kind = harness(arguments[2]),
          let rawID = environment[MuxHavenEnvironment.terminalID], let id = UUID(uuidString: rawID) else { throw QueryError.invalid }
    // Claude may receive the existing startup arguments after `--`, so a resume/continue or
    // explicit session ID can suppress a fresh one. OpenCode keeps its bridge switch;
    // Codex launch args stay exactly its two notification overrides.
    var openCodeBridge = false
    var claudeArguments: [String] = []
    switch kind {
    case .opencode:
        guard arguments.count == 3 || (arguments.count == 4 && arguments[3] == "--tui-bridge-v1") else { throw QueryError.invalid }
        openCodeBridge = arguments.count == 4
    case .claudeCode:
        guard arguments.count == 3 || arguments[3] == "--" else { throw QueryError.invalid }
        claudeArguments = Array(arguments.dropFirst(4))
    case .codexCLI, .shell:
        guard arguments.count == 3 else { throw QueryError.invalid }
    }
    let runtime = try absolutePath(environment[MuxHavenEnvironment.terminalRuntime])
    let hook = try absolutePath(environment[MuxHavenEnvironment.hook])
    let directory = try IngressDirectory(runtime, create: false)
    let notify: CodexNotifyConfiguration
    if kind == .codexCLI {
        // Custom configuration discovery is unverified; do not replace a notify we did not read.
        guard environment["CODEX_HOME", default: ""].isEmpty else { throw QueryError.invalid }
        let home = try absolutePath(environment["HOME"])
        notify = CodexNotifyConfiguration.read(from: home.appendingPathComponent(".codex/config.toml"))
    } else { notify = .absent }
    try checkDeadline(deadline)
    let result = try HarnessLaunchArguments.make(for: kind, terminalID: TerminalSessionID(id),
        terminalDirectory: directory.url, hookExecutable: hook, codexNotify: notify,
        openCodeBridge: openCodeBridge, environment: environment,
        claudeResumesSession: HarnessLaunchArguments.claudeResumesSession(arguments: claudeArguments))
    var metadata: [String] = []
    if let id = result.environment["MUXHAVEN_OPENCODE_BRIDGE_ID"], let config = result.environment["OPENCODE_TUI_CONFIG"] {
        metadata = ["bridge=" + id, "tui=" + config]
    } else if result.environment["MUXHAVEN_OPENCODE_BRIDGE_UNAVAILABLE"] != nil { metadata = ["bridge-unavailable=1"] }
    let output = try nulFields(["port=" + (result.port.map(String.init) ?? "")] + metadata + result.arguments)
    for file in result.generatedFiles { try directory.writePrivateFile(file, until: deadline) }
    try directory.validateIdentity()
    try checkDeadline(deadline)
    return output
}

/// Revision 2 is data only. Legacy launch-args retains its original 250 ms contract.
private func openCodeLaunch(_ arguments: [String], environment original: [String: String],
                            until deadline: ContinuousClock.Instant, shared: Bool = false) throws -> Data {
    guard arguments.count >= 4, arguments[3] == "--" else { throw QueryError.invalid }
    let argv = Array(arguments.dropFirst(4))
    guard OpenCodeInvocation.isManagedTUI(argv) else { throw QueryError.unmanaged }
    let executable = try absolutePath(arguments[2])
    let runtime: OpenCodeRuntime
    do { runtime = try OpenCodeVersionProbe.read(executable: executable, environment: original,
        workingDirectory: FileManager.default.currentDirectoryPath, until: min(deadline, .now + .seconds(2))) }
    catch { throw QueryError.unmanaged }
    guard let profile = runtime.profile, let version = runtime.version else { throw QueryError.unmanaged }
    if profile.isV2 && !shared { throw OpenCodeLaunchIssue.sharedServiceUnavailable }
    guard let rawID = original[MuxHavenEnvironment.terminalID], let id = UUID(uuidString: rawID) else { throw QueryError.invalid }
    let directory = try IngressDirectory(absolutePath(original[MuxHavenEnvironment.terminalRuntime]), create: false)
    let hook = try absolutePath(original[MuxHavenEnvironment.hook])
    var environment = original
    environment["PWD"] = FileManager.default.currentDirectoryPath
    let result: HarnessLaunchArguments.Result
    if shared && profile.isV2 {
        _ = try absolutePath(environment[MuxHavenEnvironment.openCodeServiceSocket])
        _ = try OpenCodeServiceClient.authorization(in: directory, until: min(deadline, .now + .milliseconds(250)))
        result = try HarnessLaunchArguments.makeSharedOpenCode(terminalID: TerminalSessionID(id), terminalDirectory: directory.url,
            hookExecutable: hook, environment: environment)
    } else {
        result = try HarnessLaunchArguments.make(for: .opencode, terminalID: TerminalSessionID(id),
            terminalDirectory: directory.url, hookExecutable: hook, codexNotify: .absent, openCodeBridge: true,
            environment: environment, openCodeProfile: profile)
    }
    guard let bridge = result.environment["MUXHAVEN_OPENCODE_BRIDGE_ID"] else { throw QueryError.invalid }
    let key = profile == .v1 ? "OPENCODE_TUI_CONFIG" : "OPENCODE_CLI_CONFIG_CONTENT"
    guard let value = result.environment[key] else { throw QueryError.invalid }
    let extra = result.arguments
    let output = try nulFields([shared ? "revision=3" : "revision=2", "executable=" + executable.path, "profile=" + profile.rawValue,
        "version=" + version, "port=" + (result.port.map(String.init) ?? ""), "bridge=" + bridge,
        "configuration-key=" + key, "configuration-value=" + value, "--"] + extra + argv)
    let filesDeadline = min(deadline, .now + .milliseconds(250))
    for file in result.generatedFiles { try directory.writePrivateFile(file, until: filesDeadline) }
    if let plugin = result.pluginDirectory { try directory.writeOpenCodePlugin(plugin, until: filesDeadline) }
    guard let bridgeID = UUID(uuidString: bridge) else { throw QueryError.invalid }
    try directory.writePrivateFile(OpenCodeExecution.file(runtime: runtime, bridge: bridgeID, directory: directory.url), until: filesDeadline)
    try runtime.validateExecutable()
    try directory.validateIdentity()
    try checkDeadline(deadline)
    return output
}

private func executeOpenCode(_ arguments: [String], environment: [String: String]) throws -> Never {
    guard arguments.count >= 5, let bridge = UUID(uuidString: arguments[2]), arguments[3] == "--" else { throw QueryError.invalid }
    let directory = try IngressDirectory(absolutePath(environment[MuxHavenEnvironment.terminalRuntime]), create: false)
    let runtime = try OpenCodeExecution.read(bridge: bridge, directory: directory, until: .now + .milliseconds(250))
    guard runtime.executable == (try absolutePath(arguments[4])) else { throw QueryError.invalid }
    if runtime.profile?.isV2 == true { throw OpenCodeLaunchIssue.sharedServiceUnavailable }
    let args = arguments.dropFirst(4).map { strdup($0) }, env = environment.map { strdup($0.key + "=" + $0.value) }
    defer { for value in args + env { free(value) } }
    guard (args + env).allSatisfy({ $0 != nil }) else { throw QueryError.invalid }
    var argv = args + [nil], envp = env + [nil]
    try runtime.validateExecutable()
    execve(runtime.executable.path, &argv, &envp)
    throw QueryError.invalid
}

private func startupArguments(_ arguments: [String], environment: [String: String]) throws -> Data {
    guard arguments.count == 2, let encoded = environment[MuxHavenEnvironment.startup],
          encoded.utf8.count <= StatusIngressMessage.maximumEncodedBytes,
          let json = Data(base64Encoded: encoded), json.count <= StatusIngressMessage.maximumEncodedBytes else { throw QueryError.invalid }
    let fields = try JSONDecoder().decode([String].self, from: json)
    guard let command = fields.first, !command.isEmpty else { throw QueryError.invalid }
    return try nulFields(fields)
}

private func announce(_ arguments: [String]) {
    let deadline = ContinuousClock.now + .milliseconds(250)
    guard arguments.count >= 4, let kind = harness(arguments[3]) else { return }
    let event: ShellIntegrationEvent
    switch arguments[2] {
    case "start-v2":
        guard kind == .opencode, arguments.count == 4 else { return }
        let context = OpenCodeLaunchContext.capture(directory: FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment)
        guard context.isValid, context.profile?.isV2 == true,
              context.profile?.accepts(context.reportedVersion) == true, context.bridgeID != nil else { return }
        event = .openCodeStartV2(context: context)
    case "start":
        if kind == .opencode {
            guard arguments.count == 5, arguments[4].allSatisfy(\.isASCII),
                  arguments[4].allSatisfy(\.isNumber), let port = Int(arguments[4]), (1...65535).contains(port) else { return }
            let context = OpenCodeLaunchContext.capture(directory: FileManager.default.currentDirectoryPath,
                environment: ProcessInfo.processInfo.environment)
            event = context.isValid ? .openCodeStart(port: port, context: context) : .start(kind, port: port)
        } else {
            guard arguments.count == 4 else { return }
            event = .start(kind, port: nil)
        }
    case "end":
        guard arguments.count == 5, arguments[4].allSatisfy(\.isASCII), arguments[4].allSatisfy(\.isNumber),
              let status = Int32(arguments[4]), (0...255).contains(status) else { return }
        event = .end(kind, exitStatus: status)
    default: return
    }
    let environment = ProcessInfo.processInfo.environment
    guard let rawID = environment[MuxHavenEnvironment.terminalID], let id = UUID(uuidString: rawID),
          let path = try? absolutePath(environment[MuxHavenEnvironment.statusSocket]),
          let payload = try? JSONEncoder().encode(event), ContinuousClock.now < deadline else { return }
    try? StatusIngressClient.send(StatusIngressMessage(terminalID: TerminalSessionID(id), source: .shellIntegration, payload: payload),
                                to: path, timeout: ContinuousClock.now.duration(to: deadline))
}

private func boundedStdin(until deadline: ContinuousClock.Instant) -> Data? {
    let flags = fcntl(STDIN_FILENO, F_GETFL)
    guard flags >= 0, fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }
    defer { _ = fcntl(STDIN_FILENO, F_SETFL, flags) }
    var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
    while ContinuousClock.now < deadline {
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let milliseconds = Int32(max(1, remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000))
        var item = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = poll(&item, 1, milliseconds)
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0 else { return nil }
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count == 0 { return bytes }
        if count < 0 {
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
            return nil
        }
        guard bytes.count + count <= StatusIngressMessage.maximumEncodedBytes else { return nil }
        bytes.append(contentsOf: buffer.prefix(count))
    }
    return nil
}

private func forward(_ arguments: [String]) {
    // Share one budget across stdin and send, so a stalled producer cannot delay its harness indefinitely.
    let deadline = ContinuousClock.now + .milliseconds(250)
    guard arguments.count == 3 || arguments.count == 5, arguments[1] == "--source" else { return }
    let source: StatusSource
    switch arguments[2] {
    case "claude-code": source = .claudeCode
    case "codex": source = .codex
    default: return
    }
    let environment = ProcessInfo.processInfo.environment
    guard let rawID = environment[MuxHavenEnvironment.terminalID], let id = UUID(uuidString: rawID),
          let path = environment[MuxHavenEnvironment.statusSocket], !path.isEmpty,
          path.hasPrefix("/"), !path.utf8.contains(0) else { return }
    let payload: Data
    if arguments.count == 5 {
        guard arguments[3] == "--payload-arg",
              arguments[4].utf8.count <= StatusIngressMessage.maximumEncodedBytes else { return }
        payload = Data(arguments[4].utf8)
    } else {
        guard let input = boundedStdin(until: deadline) else { return }
        payload = input
    }
    guard ContinuousClock.now < deadline else { return }
    let message = StatusIngressMessage(terminalID: TerminalSessionID(id), source: source, payload: payload)
    try? StatusIngressClient.send(message, to: URL(fileURLWithPath: path),
                                 timeout: min(.milliseconds(250), ContinuousClock.now.duration(to: deadline)))
}

/// One Claude `PermissionRequest`: try the ordinary status path, then the narrow
/// admission socket if time remains. stdout carries only a real decision;
/// every failure (old Host, remote viewer, timeout, malformed reply) is silence.
private func permission(_ arguments: [String], until admissionDeadline: ContinuousClock.Instant) {
    guard arguments.count == 2 else { return }
    let environment = ProcessInfo.processInfo.environment
    guard let rawID = environment[MuxHavenEnvironment.terminalID], let id = UUID(uuidString: rawID),
          let statusPath = environment[MuxHavenEnvironment.statusSocket], statusPath.hasPrefix("/"),
          !statusPath.utf8.contains(0) else { return }
    guard let input = boundedStdin(until: admissionDeadline), ContinuousClock.now < admissionDeadline else { return }
    // A synchronous Security call must not hold the helper past admission.
    // Arm after stdin restores its flags; only a timely verified ACK lifts this limit.
    let watchdog = Task.detached(priority: .high) {
        do { try await Task.sleep(until: admissionDeadline, tolerance: .zero, clock: .continuous) }
        catch { return }
        if !Task.isCancelled { _exit(0) }
    }
    defer { watchdog.cancel() }
    let envelope = StatusIngressMessage(terminalID: TerminalSessionID(id), source: .claudeCode, payload: input)
    let statusSocket = URL(fileURLWithPath: statusPath)
    guard ContinuousClock.now < admissionDeadline else { return }
    try? StatusIngressClient.send(envelope, to: statusSocket, until: admissionDeadline)
    guard ContinuousClock.now < admissionDeadline else { return }
    // Only the managed Host launch may pin this identity; there is no PID or
    // ambient-shell fallback. A missing value still leaves the ordinary status.
    guard let expectedHostIdentity = environment[ClaudePermissionIngress.hostIdentityEnvironmentKey],
          !expectedHostIdentity.isEmpty else { return }
    // Peer-only question/safe-permission admission requires this exact
    // launch-scoped credential. Existing GUI permission admission does not.
    let launchCredential = environment[MuxHavenEnvironment.agentMessagingToken].flatMap {
        !$0.isEmpty && $0.utf8.count <= 512
            && $0.rangeOfCharacter(from: .controlCharacters) == nil ? $0 : nil
    }
    let request = ClaudePermissionIngress.Request(requestID: UUID(), envelope: envelope,
                                                  launchCredential: launchCredential)
    guard let reply = ClaudePermissionIngressClient.reply(
        request, to: ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket),
        expectedHostIdentity: expectedHostIdentity, until: admissionDeadline,
        onAccepted: { watchdog.cancel() })
    else { return }
    // A typed question answer is a complete PermissionRequest allow with the
    // validated questions and answers. It is separate from the #111 allow/deny
    // shape below, which stays byte-for-byte unchanged.
    if let questionAnswers = reply.questionAnswers {
        guard reply.kind == .allow, let data = questionAnswers.hookOutput else { return }
        try? FileHandle.standardOutput.write(contentsOf: data)
        return
    }
    let behavior: String
    switch reply.kind {
    case .allow: behavior = "allow"
    case .deny: behavior = "deny"
    case .accepted, .unavailable, .stop: return
    }
    let output: [String: Any] = ["hookSpecificOutput": [
        "hookEventName": "PermissionRequest",
        "decision": ["behavior": behavior],
    ]]
    guard let data = try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]) else { return }
    try? FileHandle.standardOutput.write(contentsOf: data)
}

private func agentMessagingIdentity(environment: [String: String],
                                    credential: String) -> AgentMessagingIdentity? {
    // An explicit terminal ID is authoritative. An invalid value must not fall
    // back to an OpenCode hint or another sender.
    if let rawID = environment[MuxHavenEnvironment.terminalID] {
        guard let id = UUID(uuidString: rawID) else { return nil }
        let identity = AgentMessagingIdentity.terminal(id: id.uuidString, credential: credential)
        return identity.isValid ? identity : nil
    }
    if let session = environment["OPENCODE_SESSION_ID"] {
        let identity = AgentMessagingIdentity.openCode(sessionID: session, credential: credential)
        return identity.isValid ? identity : nil
    }
    return nil
}

private func writeAgentError(_ text: String) {
    try? FileHandle.standardError.write(contentsOf: Data(("MuxHaven: " + text + "\n").utf8))
}

private func renderAgentSessions(_ sessions: [AgentMessagingSession], json: Bool) -> Int32 {
    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(sessions) else {
            writeAgentError("The agent list could not be encoded.")
            return 1
        }
        try? FileHandle.standardOutput.write(contentsOf: data + Data([0x0A]))
        return 0
    }
    var text = "NAME\tID\tHARNESS\tSTATUS\tRECEIVE\tPENDING\tDIRECTORY\tBRANCH\n"
    if sessions.isEmpty { text += "No other live MuxHaven terminals.\n" }
    for session in sessions {
        let branch = session.branch ?? "-"
        let receive = session.canReceive ? "receive" : "no receive"
        text += "\(session.name)\t\(session.shortID)\t\(session.harness.rawValue)\t"
        text += "\(session.status.rawValue)\t\(receive)\t\(agentPendingLabel(session.pending))\t"
        text += "\(session.directory)\t\(branch)\n"
    }
    try? FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
    return 0
}

/// Fixed human labels only. Untrusted question text stays in `--json`; a
/// permission request never renders provider input or an ID it does not have.
private func agentPendingLabel(_ pending: AgentMessagingPending?) -> String {
    guard let pending else { return "-" }
    switch pending.kind {
    case .question:
        return "question " + (pending.requestID ?? "-")
    case .permission:
        guard !pending.humanOnly, let requestID = pending.requestID else {
            return "permission human-only"
        }
        return "permission " + requestID
    }
}

private func renderAgentClientError(_ error: AgentMessagingClientError) -> Int32 {
    switch error {
    case .unsupportedPlatform:
        writeAgentError("Agent messaging is unavailable on this platform.")
    case .invalidRequest:
        writeAgentError("The agent messaging request is invalid.")
    case .unavailable:
        writeAgentError("The Host agent messaging endpoint is unavailable. It was launched by an older Host or is stopping.")
    case .unsupportedVersion:
        writeAgentError("The Host uses a different agent messaging version. Update the Host and relaunch the terminal.")
    case .outcomeUnknown:
        writeAgentError("The request may have been delivered, but the Host did not confirm the result. Do not retry automatically.")
    }
    return 1
}

private func renderAgentResponse(_ response: AgentMessagingResponse, json: Bool) -> Int32 {
    if let sessions = response.sessions {
        return renderAgentSessions(sessions, json: json)
    }
    if let receipt = response.receipt {
        switch receipt.outcome {
        case .submitted, .queued:
            print(receipt.explanation)
            return 0
        case .unknown:
            writeAgentError(receipt.explanation)
            return 1
        case .refused:
            writeAgentError(receipt.explanation)
            for candidate in receipt.candidates {
                writeAgentError("  \(candidate.name) (\(candidate.shortID))")
            }
            return 1
        }
    }
    writeAgentError("The Host returned an incomplete agent messaging response.")
    return 1
}

private func boundedAgentAnswer(_ payload: String,
                                until deadline: ContinuousClock.Instant) -> AgentMessagingQuestionAnswers? {
    let data: Data
    if payload == "-" {
        guard let input = boundedStdin(until: deadline) else {
            writeAgentError("The stdin answer was not valid UTF-8, timed out, or exceeded the bound.")
            return nil
        }
        data = input
    } else {
        data = Data(payload.utf8)
    }
    guard data.count <= AgentMessagingProtocol.maximumAnswerJSONBytes else {
        writeAgentError("The answer exceeds the \(AgentMessagingProtocol.maximumAnswerJSONBytes)-byte JSON limit.")
        return nil
    }
    guard let answers = try? JSONDecoder().decode(AgentMessagingQuestionAnswers.self, from: data) else {
        writeAgentError("The answer must be a bounded JSON object mapping zero-based question indexes to a string or an array of strings.")
        return nil
    }
    return answers
}

/// `agents list [--json]` / `agents send <short ID or name> <message|->` /
/// `agents answer <short ID or name> <request ID> <json|->|--allow-once|--deny`.
/// One request per invocation; transport failures after the request are never
/// retried because the Host may already have delivered it.
private func agents(_ arguments: [String]) -> Int32 {
    let usage = """
    usage: muxhaven-hook agents list [--json] | \
    muxhaven-hook agents send <short ID or name> <message|-> | \
    muxhaven-hook agents answer <short ID or name> <request ID> <json object|-> | \
    muxhaven-hook agents answer <short ID or name> <request ID> --allow-once|--deny
    """
    let environment = ProcessInfo.processInfo.environment
    guard let socketPath = environment[MuxHavenEnvironment.agentMessagingSocket],
          socketPath.hasPrefix("/"), !socketPath.utf8.contains(0),
          let credential = environment[MuxHavenEnvironment.agentMessagingToken],
          !credential.isEmpty, credential.utf8.count <= 512,
          credential.rangeOfCharacter(from: .controlCharacters) == nil else {
        writeAgentError("Agent messaging is unavailable in this terminal. It was launched by an older Host or without the agent messaging capability. Update the Host and relaunch the terminal.")
        return 1
    }
    guard let identity = agentMessagingIdentity(environment: environment, credential: credential) else {
        writeAgentError("This terminal has no valid agent messaging identity. Relaunch it from the current Host.")
        return 1
    }
    let deadline = ContinuousClock.now + AgentMessagingProtocol.requestTimeout
    let operation: AgentMessagingOperation
    let json: Bool
    switch arguments.first {
    case "list":
        guard arguments.count == 1 || (arguments.count == 2 && arguments[1] == "--json") else {
            writeAgentError(usage)
            return 1
        }
        json = arguments.count == 2
        operation = .list
    case "send":
        guard arguments.count == 3 else {
            writeAgentError(usage)
            return 1
        }
        let message: String
        if arguments[2] == "-" {
            guard let input = boundedStdin(until: deadline),
                  let text = String(data: input, encoding: .utf8) else {
                writeAgentError("The stdin message was not valid UTF-8, timed out, or exceeded the bound.")
                return 1
            }
            message = text
        } else {
            message = arguments[2]
        }
        operation = .send(target: arguments[1], message: message)
        json = false
    case "answer":
        guard arguments.count == 4 else {
            writeAgentError(usage)
            return 1
        }
        let answer: AgentMessagingAnswer
        switch arguments[3] {
        case "--allow-once":
            answer = .allowOnce
        case "--deny":
            answer = .deny
        default:
            // No other flag exists. In particular, a saved-policy or
            // allow-always spelling is rejected before a request exists.
            guard !arguments[3].hasPrefix("--") else {
                writeAgentError(usage)
                return 1
            }
            guard let answers = boundedAgentAnswer(arguments[3], until: deadline) else {
                return 1
            }
            answer = .question(answers)
        }
        operation = .answer(target: arguments[1], requestID: arguments[2], answer: answer)
        json = false
    default:
        writeAgentError(usage)
        return 1
    }
    let request = AgentMessagingRequest(identity: identity, operation: operation)
    guard request.isWellFormed else {
        writeAgentError("The agent messaging request is invalid or exceeds the bound.")
        return 1
    }
    let remaining = ContinuousClock.now.duration(to: deadline)
    guard remaining > .zero else {
        writeAgentError("The agent messaging request timed out before it was sent.")
        return 1
    }
    do {
        let response = try AgentMessagingClient.send(
            request, to: URL(fileURLWithPath: socketPath), timeout: remaining)
        return renderAgentResponse(response, json: json)
    } catch {
        return renderAgentClientError(error)
    }
}

/// The Stop hook may ask for one continuation only when Claude explicitly
/// reports that its own stop hook is not already active.
private func canAskForClaudeStopContinuation(_ payload: Data) -> Bool {
    guard payload.count <= StatusIngressMessage.maximumEncodedBytes,
          let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
          object["hook_event_name"] as? String == "Stop",
          let active = object["stop_hook_active"] as? NSNumber,
          CFGetTypeID(active) == CFBooleanGetTypeID(), !active.boolValue,
          let session = object["session_id"] as? String, !session.isEmpty,
          session.utf8.count <= 256,
          session.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
    return true
}

/// Claude `Stop`: forward the status envelope exactly as the existing hook does,
/// then reuse the validated permission transport for one bounded continuation.
/// Every failure stays silent so Claude's normal stop is unchanged.
private func claudeStop(_ arguments: [String], until admissionDeadline: ContinuousClock.Instant) {
    guard arguments.count == 2 else { return }
    let environment = ProcessInfo.processInfo.environment
    guard let rawID = environment[MuxHavenEnvironment.terminalID], let id = UUID(uuidString: rawID),
          let statusPath = environment[MuxHavenEnvironment.statusSocket], statusPath.hasPrefix("/"),
          !statusPath.utf8.contains(0) else { return }
    guard let input = boundedStdin(until: admissionDeadline), ContinuousClock.now < admissionDeadline else { return }
    let envelope = StatusIngressMessage(terminalID: TerminalSessionID(id), source: .claudeCode, payload: input)
    let statusSocket = URL(fileURLWithPath: statusPath)
    try? StatusIngressClient.send(envelope, to: statusSocket, until: admissionDeadline)
    guard canAskForClaudeStopContinuation(input), ContinuousClock.now < admissionDeadline else { return }
    // Only the managed Host launch may pin this identity. A missing or malformed
    // value leaves the ordinary Stop status forwarded and emits nothing.
    guard let expectedHostIdentity = environment[ClaudePermissionIngress.hostIdentityEnvironmentKey],
          !expectedHostIdentity.isEmpty else { return }
    // The Stop continuation can inject a queued peer message into this exact
    // Claude launch, so it must present the launch-scoped messaging credential
    // that only this terminal's environment received. A missing or malformed
    // value is silent, exactly like the rest of the Stop path.
    guard let launchCredential = environment[MuxHavenEnvironment.agentMessagingToken],
          !launchCredential.isEmpty, launchCredential.utf8.count <= 512,
          launchCredential.rangeOfCharacter(from: .controlCharacters) == nil else { return }
    let watchdog = Task.detached(priority: .high) {
        do { try await Task.sleep(until: admissionDeadline, tolerance: .zero, clock: .continuous) }
        catch { return }
        if !Task.isCancelled { _exit(0) }
    }
    defer { watchdog.cancel() }
    let request = ClaudePermissionIngress.Request(requestID: UUID(), envelope: envelope,
                                                  launchCredential: launchCredential)
    guard let continuation = ClaudePermissionIngressClient.stopContinuation(
        request, to: ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket),
        expectedHostIdentity: expectedHostIdentity, until: admissionDeadline,
        onAccepted: { watchdog.cancel() }),
          let output = continuation.hookOutput else { return }
    try? FileHandle.standardOutput.write(contentsOf: output)
}

private func startUserNotify(_ arguments: [String]) {
    guard let command = arguments.first, !command.isEmpty else { return }
    var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else { return }
    defer { posix_spawn_file_actions_destroy(&actions) }
    guard posix_spawnattr_init(&attributes) == 0 else { return }
    defer { posix_spawnattr_destroy(&attributes) }
    // No inherited terminal, pipe or other descriptor may keep the notifying harness alive.
    guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else { return }
    for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
        guard posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0) == 0 else { return }
    }
    let strings = arguments.map { strdup($0) }
    let environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
    defer { for string in strings + environment { free(string) } }
    guard (strings + environment).allSatisfy({ $0 != nil }) else { return }
    var argv = strings + [nil]
    var envp = environment + [nil]
    var pid: pid_t = 0
    _ = posix_spawnp(&pid, command, &actions, &attributes, &argv, &envp)
}

private func runHook() -> Int32 {
    // Launch overhead precedes this clock, so reserve it from Claude's 250 ms.
    let permissionDeadline = ContinuousClock.now + ClaudePermissionIngress.admissionWorkTimeout
    let arguments = CommandLine.arguments
    switch arguments.dropFirst().first {
    case "opencode-exec-v3":
        do {
            let environment = ProcessInfo.processInfo.environment
            guard arguments.count >= 5, let bridge = UUID(uuidString: arguments[2]), arguments[3] == "--" else { throw QueryError.invalid }
            let directory = try IngressDirectory(absolutePath(environment[MuxHavenEnvironment.terminalRuntime]), create: false)
            try OpenCodeSharedExecution.execute(bridge: bridge, executable: absolutePath(arguments[4]), arguments: Array(arguments.dropFirst(5)),
                environment: environment, directory: directory, serviceSocket: absolutePath(environment[MuxHavenEnvironment.openCodeServiceSocket]), until: .now + .seconds(30))
        } catch {
            let issue: OpenCodeLaunchIssue = (error as? OpenCodeServiceError) == .startupTimedOut ? .serviceStartupTimedOut : .sharedServiceUnavailable
            FileHandle.standardError.write(Data(("MuxHaven: " + issue.rawValue + "\n").utf8))
            return 3
        }
    case "opencode-exec-v2":
        do { try executeOpenCode(arguments, environment: ProcessInfo.processInfo.environment) }
        catch {
            FileHandle.standardError.write(Data(("MuxHaven: " + OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue + "\n").utf8)); return 3
        }
    case "opencode-launch-v2", "opencode-launch-v3":
        let deadline = ContinuousClock.now + .seconds(3)
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(3)) { exit(1) }
        do {
            let output = try openCodeLaunch(arguments, environment: ProcessInfo.processInfo.environment, until: deadline, shared: arguments[1] == "opencode-launch-v3")
            try FileHandle.standardOutput.write(contentsOf: output)
            return 0
        } catch QueryError.unmanaged { return 2 }
        catch let issue as OpenCodeLaunchIssue {
            try? FileHandle.standardError.write(contentsOf: Data(("MuxHaven: " + issue.rawValue + "\n").utf8))
            return 3
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data(("MuxHaven: " + OpenCodeLaunchIssue.preparationFailed.rawValue + "\n").utf8))
            return 3
        }
    case "launch-args", "startup-argv":
        let deadline = ContinuousClock.now + .milliseconds(250)
        // A filesystem call or an unread stdout pipe must not defeat the query budget.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) { exit(1) }
        do {
            let environment = ProcessInfo.processInfo.environment
            let output = try arguments[1] == "launch-args" ? launchArguments(arguments, environment: environment, until: deadline)
                : startupArguments(arguments, environment: environment)
            try checkDeadline(deadline)
            try FileHandle.standardOutput.write(contentsOf: output)
            return 0
        } catch { return 1 }
    case "claude-permission": permission(arguments, until: permissionDeadline); return 0
    case "claude-stop": claudeStop(arguments, until: permissionDeadline); return 0
    case "agents": return agents(Array(arguments.dropFirst(2)))
    case "announce": announce(arguments); return 0
    case "codex-notify": break
    default: forward(arguments); return 0
    }
    guard arguments.count >= 3 else { return 0 }
    // Strip the opaque final payload BEFORE interpreting the optional separator.
    let prefix = arguments.dropFirst(2).dropLast()
    guard prefix.isEmpty || prefix.first == "--" else { return 0 }
    let payload = arguments.last!
    forward([arguments[0], "--source", "codex", "--payload-arg", payload])
    let command = Array(prefix.dropFirst())
    if !command.isEmpty { startUserNotify(command + [payload]) }
    return 0
}

exit(runHook())
#else
// Query failure requests the shell's plain-command fallback; status hooks still never fail their caller.
exit(["launch-args", "startup-argv", "opencode-launch-v2", "opencode-launch-v3"].contains(CommandLine.arguments.dropFirst().first ?? "") ? 1 : 0)
#endif
