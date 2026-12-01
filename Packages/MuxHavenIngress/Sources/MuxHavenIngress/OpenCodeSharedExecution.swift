#if canImport(Darwin)
import Foundation
import Darwin
import MuxHavenCore

package enum OpenCodeSharedExecution {
    package static func file(runtime: OpenCodeRuntime, bridge: UUID, directory: URL) throws -> GeneratedFile {
        try OpenCodeExecution.file(runtime: runtime, bridge: bridge, directory: directory)
    }
    package static func read(bridge: UUID, directory: IngressDirectory, until deadline: ContinuousClock.Instant) throws -> OpenCodeRuntime {
        try OpenCodeExecution.read(bridge: bridge, directory: directory, until: deadline)
    }
    package static func execute(bridge: UUID, executable: URL, arguments: [String], environment original: [String: String],
                                directory: IngressDirectory, serviceSocket: URL, until deadline: ContinuousClock.Instant) throws -> Never {
        let runtime = try read(bridge: bridge, directory: directory, until: min(deadline, .now + .milliseconds(250)))
        guard runtime.executable == executable, runtime.profile?.isV2 == true, let version = runtime.version,
              original["MUXHAVEN_OPENCODE_BRIDGE_ID"].flatMap(UUID.init(uuidString:)) == bridge,
              Int32(original["MUXHAVEN_OPENCODE_TUI_PID"] ?? "") == getpid(), OpenCodeInvocation.isManagedTUI(arguments),
              let terminal = original[MuxHavenEnvironment.terminalID].flatMap(UUID.init(uuidString:)) else { throw OpenCodeServiceError.invalidRequest }
        let auth = try OpenCodeServiceClient.authorization(in: directory, until: min(deadline, .now + .milliseconds(250)))
        let request = OpenCodeServiceRequest(operation: .acquire(.init(hostGeneration: auth.hostGeneration,
            launch: .init(terminalID: TerminalSessionID(terminal), bridgeID: bridge), authorization: auth.token,
            executablePath: executable.path, reportedVersion: version, workingDirectory: FileManager.default.currentDirectoryPath, environment: original)))
        var ticket: OpenCodeServiceTicket?
        do {
            let reservation = try OpenCodeServiceClient.request(request, to: serviceSocket, until: min(deadline, .now + .seconds(3)))
            guard case .reserved(let value) = reservation.body else { throw failure(reservation) }
            guard value.hostGeneration == auth.hostGeneration, value.launch == OpenCodeServiceLaunch(terminalID: TerminalSessionID(terminal), bridgeID: bridge) else { throw OpenCodeServiceError.wrongGeneration }
            ticket = value
            FileHandle.standardError.write(Data("MuxHaven: starting OpenCode…\n".utf8))
            let ready = try OpenCodeServiceClient.request(.init(operation: .awaitReady(value)), to: serviceSocket, until: deadline)
            guard case .ready(let readyTicket, let url) = ready.body, readyTicket == value else { throw failure(ready) }
            let bound = try OpenCodeServiceClient.request(.init(operation: .bind(value)), to: serviceSocket, until: min(deadline, .now + .seconds(2)))
            guard case .bound(let boundTicket, let endpoint) = bound.body, boundTicket == value, endpoint.url == url else { throw failure(bound) }
            var environment = original
            environment["OPENCODE_PASSWORD"] = endpoint.password
            environment["OPENCODE_SERVER_PASSWORD"] = endpoint.password
            // Consume the identity-pinned receipt before exec: a second process cannot replay it.
            let consumed = try directory.readPrivateFile("opencode-exec-" + bridge.uuidString + ".json", maximumBytes: 16_384,
                until: min(deadline, .now + .milliseconds(250)), consuming: true)
            guard try JSONDecoder().decode(OpenCodeRuntime.self, from: consumed) == runtime else { throw OpenCodeServiceError.invalidRequest }
            try runtime.validateExecutable()
            let context = OpenCodeLaunchContext.capture(directory: FileManager.default.currentDirectoryPath, environment: environment)
            guard context.isValid, context.profile?.isV2 == true, context.reportedVersion == version,
                  let status = environment[MuxHavenEnvironment.statusSocket], status.hasPrefix("/") else { throw OpenCodeServiceError.invalidRequest }
            let payload = try JSONEncoder().encode(ShellIntegrationEvent.openCodeStartV2(context: context))
            try StatusIngressClient.send(.init(terminalID: TerminalSessionID(terminal), source: .shellIntegration, payload: payload),
                                         to: URL(fileURLWithPath: status), timeout: .milliseconds(250))
            let argv = ([executable.path, "--server", endpoint.url.absoluteString] + arguments).map { strdup($0) }
            let env = environment.map { strdup($0.key + "=" + $0.value) }
            defer { for pointer in argv + env { free(pointer) } }
            guard (argv + env).allSatisfy({ $0 != nil }) else { throw OpenCodeServiceError.unavailable }
            var args = argv + [nil], envp = env + [nil]
            try runtime.validateExecutable()
            execve(executable.path, &args, &envp)
            throw OpenCodeServiceError.unavailable
        } catch {
            // Best-effort bounded rollback; the broker's PID watcher/expiry remains the final owner.
            let operation: OpenCodeServiceRequest.Operation = ticket.map { .release($0) } ?? .cancel(request.id)
            do {
                _ = try OpenCodeServiceClient.request(.init(operation: operation), to: serviceSocket, until: .now + .milliseconds(250))
            } catch { FileHandle.standardError.write(Data("MuxHaven: OpenCode launch cleanup will finish in the background\n".utf8)) }
            if ContinuousClock.now >= deadline { throw OpenCodeServiceError.startupTimedOut }
            throw error
        }
    }
    private static func failure(_ response: OpenCodeServiceResponse) -> OpenCodeServiceError {
        if case .failure(let error) = response.body { return error }; return .invalidRequest
    }
}
#endif
