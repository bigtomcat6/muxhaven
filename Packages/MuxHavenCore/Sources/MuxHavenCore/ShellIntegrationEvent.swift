import Foundation

/// Shell process lifetime only; an exit status is not an agent turn result.
public enum ShellIntegrationEvent: Codable, Equatable, Sendable {
    case start(HarnessKind, port: Int?)
    case openCodeStart(port: Int, context: OpenCodeLaunchContext)
    case openCodeStartV2(context: OpenCodeLaunchContext)
    case end(HarnessKind, exitStatus: Int32)
}
