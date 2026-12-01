import Foundation

/// Wire values shared by the desktop deployment layer and the support executable.
/// ServiceManagement and process ownership stay outside Core.
public enum HostServiceAction: String, Codable, Sendable {
    case register
    case status
    case unregister
}

/// The observed registration state of a support app's own bundled agent.
public enum HostServiceRegistration: String, Codable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case unavailable
}
