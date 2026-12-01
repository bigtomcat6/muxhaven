import Foundation

public enum RepositoryProblem: Error, Codable, Equatable, Sendable {
    case unsupported, notRepository, unsupportedPath, changed, cancelled, busy, timedOut, tooLarge, invalidRequest
    case gitFailed(exitCode: Int32)
    /// `reason` is a Host-owned code, never stderr or provider text.
    case partialCreation(destination: String, reason: String)
}
