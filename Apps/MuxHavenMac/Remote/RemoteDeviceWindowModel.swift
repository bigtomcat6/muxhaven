#if os(macOS)
import Foundation
import Observation
import MuxHavenCore
import MuxHavenHost

/// Owns one `RemoteWorkspaceModel` per saved device so each remote window is
/// keyed by identity, not by address or window title. Closing a window closes
/// only its own client; quitting the app disconnects every active remote without
/// touching local terminals or Host state.
///
/// Production activation is deferred: until the authenticated composition and
/// LAN listener exist, this model keeps an explicit unavailable factory and
/// reports truthful state instead of inventing a transport. Tests inject their
/// own factory to exercise routing and lifecycle without Keychain or Network.
@MainActor @Observable
final class RemoteDeviceWindowModel {
    private(set) var models: [DeviceID: RemoteWorkspaceModel] = [:]
    /// Failure text stays keyed to the device it belongs to, so one window's
    /// error cannot masquerade as another device's state.
    private(set) var failures: [DeviceID: String] = [:]
    let factory: any RemoteDeviceWindowFactory
    /// A window can appear before its async factory finishes. Track that in-flight
    /// identity so a second open cannot create a second client for the same device.
    @ObservationIgnored private var opening: Set<DeviceID> = []
    /// Installed by the app scene to open/focus a value-identified window. Tests
    /// inject a recorder; production leave it nil until a saved-device entry exists.
    @ObservationIgnored var showWindow: (@MainActor (DeviceID) -> Void)?

    init(factory: any RemoteDeviceWindowFactory = UnavailableRemoteDeviceWindowFactory()) {
        self.factory = factory
    }

    /// Truthful explanation for a window without a device value. A specific
    /// factory failure wins; otherwise the composition's disabled reason is
    /// shown. Never falls back to a fabricated device or connection.
    var displayReason: String {
        factory.unavailableReason ?? Strings.remoteUnavailable
    }

    func failure(for deviceID: DeviceID) -> String? { failures[deviceID] }

    /// Truthful explanation for one device-keyed window that has no constructed
    /// workspace. The reason never comes from another device's failure.
    func displayReason(for deviceID: DeviceID) -> String {
        failures[deviceID] ?? factory.unavailableReason ?? Strings.remoteUnavailable
    }

    /// Opens (or reuses) a remote workspace for the exact saved device. A failed
    /// factory call surfaces as a visible error; no fallback identity or route is
    /// attempted. The returned model is owned here and released when its window
    /// closes through `close(_:)`.
    func open(_ device: SavedDevice) async {
        guard models[device.deviceID] == nil, !opening.contains(device.deviceID) else { return }
        opening.insert(device.deviceID)
        defer { opening.remove(device.deviceID) }
        do {
            let model = try await factory.makeModel(for: device)
            // The factory must bind the exact saved identity. A model for another
            // device is closed and refused rather than stored under this window.
            guard model.deviceID == device.deviceID else {
                await model.close()
                failures[device.deviceID] = Strings.remoteIdentityChanged
                return
            }
            model.label = device.label
            models[device.deviceID] = model
            failures[device.deviceID] = nil
        } catch {
            // A composition that is intentionally unavailable must explain why;
            // an available factory's typed connection failure is shown instead.
            failures[device.deviceID] = factory.unavailableReason
                ?? Strings.remoteFailure(error as? RemoteConnectionFailure ?? .localUnavailable)
        }
    }

    /// Opens the exact saved device's window after the factory produced a model.
    /// A failed/unavailable composition requests no window, so the app never
    /// presents an empty remote window as if a device had been connected.
    func present(_ device: SavedDevice) async {
        await open(device)
        guard models[device.deviceID] != nil else { return }
        showWindow?(device.deviceID)
    }

    /// Tears down one remote workspace and releases its client. Other devices
    /// remain connected; local Host state is untouched.
    func close(_ deviceID: DeviceID) async {
        failures[deviceID] = nil
        guard let model = models.removeValue(forKey: deviceID) else { return }
        await model.close()
    }

    /// Disconnects every active remote workspace. Used on quit so remote clients
    /// release their attachments and grants before the process exits. Local
    /// terminals keep running under their own Host lifecycle.
    func closeAll() async {
        let active = models
        models.removeAll()
        failures.removeAll()
        for (_, model) in active { await model.close() }
    }
}
#endif