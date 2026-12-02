#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost

/// Injected seam that constructs one `RemoteWorkspaceModel` per saved device.
///
/// Production composition is not yet available on this branch: the authenticated
/// background Host, Keychain identity and LAN listener live in a separate slice.
/// This protocol keeps the window wiring testable without inventing a second mock
/// application or reaching into Host internals. When the owner integration lands,
/// the production implementation resolves the saved device's endpoint through
/// `RemoteAccessStore`, opens a `LANDeviceClient` against the authenticated
/// identity, and returns a model bound to that exact client.
protocol RemoteDeviceWindowFactory {
    /// Nil when this composition can construct remote workspaces; otherwise a
    /// truthful reason that the window can show without pretending access exists.
    var unavailableReason: String? { get }

    @MainActor
    func makeModel(for device: SavedDevice) async throws -> RemoteWorkspaceModel
}

/// Truthful placeholder used until the authenticated composition exists.
///
/// Every call fails with `.localUnavailable` so UI code never silently creates a
/// remote workspace against a missing transport. Tests inject their own factory
/// to exercise window routing without touching Keychain, Network or the Host.
struct UnavailableRemoteDeviceWindowFactory: RemoteDeviceWindowFactory {
    let unavailableReason: String?

    init(reason: String? = Strings.remoteWindowCompositionUnavailable) {
        self.unavailableReason = reason
    }

    @MainActor
    func makeModel(for device: SavedDevice) async throws -> RemoteWorkspaceModel {
        throw RemoteConnectionFailure.localUnavailable
    }
}
#endif