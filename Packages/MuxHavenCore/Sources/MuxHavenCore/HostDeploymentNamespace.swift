import Foundation

/// The only deployment namespaces a MuxHaven Host support app may use.
///
/// Distribution builds stay on the existing production namespace. Local ad-hoc
/// development builds use a distinct namespace so their bundle, agent label and
/// service identity can never collide with an installed production Host.
public enum HostDeploymentNamespace {
    public static let production = "org.muxhaven.local.app"
    public static let development = "org.muxhaven.local.app.development"

    public static func isSupported(_ value: String) -> Bool {
        value == production || value == development
    }
}
