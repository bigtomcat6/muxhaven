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
    /// A window can appear before its async factory finishes. Each in-flight
    /// factory call owns a token so a second open cannot create a second client
    /// for the same device, while `close`/`closeAll` can invalidate exactly the
    /// generation they superseded.
    @ObservationIgnored private var opening: [DeviceID: UUID] = [:]
    /// Set by `closeAll`, which is the quit path. A presentation request that
    /// arrives while AppKit is terminating must not open a fresh client or window.
    @ObservationIgnored private var retired = false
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
    ///
    /// Returns the current model this call observed or published. A coalesced
    /// open, a failed composition and an open invalidated by `close`/`closeAll`
    /// return nil; a caller must compare the returned instance with `models` at
    /// use time so a stale request never presents a newer generation.
    @discardableResult
    func open(_ device: SavedDevice) async -> RemoteWorkspaceModel? {
        guard !retired else { return nil }
        let deviceID = device.deviceID
        if let model = models[deviceID] { return model }
        guard opening[deviceID] == nil else { return nil }
        let token = UUID()
        opening[deviceID] = token
        defer { if opening[deviceID] == token { opening[deviceID] = nil } }
        do {
            let model = try await factory.makeModel(for: device)
            // The window can close (or every remote can retire on quit) while
            // the factory is suspended. A stale result must release its exact
            // model and never publish into the closed window.
            guard opening[deviceID] == token else {
                await model.close()
                return nil
            }
            // The factory must bind the exact saved identity. A model for another
            // device is closed and refused rather than stored under this window.
            guard model.deviceID == deviceID else {
                await model.close()
                // Closing the refused model can suspend, so revalidate before
                // publishing a failure that a close may have already cleared.
                guard opening[deviceID] == token else { return nil }
                failures[deviceID] = Strings.remoteIdentityChanged
                return nil
            }
            model.label = device.label
            models[deviceID] = model
            failures[deviceID] = nil
            return model
        } catch {
            // A composition that is intentionally unavailable must explain why;
            // an available factory's typed connection failure is shown instead.
            guard opening[deviceID] == token else { return nil }
            failures[deviceID] = factory.unavailableReason
                ?? Strings.remoteFailure(error as? RemoteConnectionFailure ?? .localUnavailable)
            return nil
        }
    }

    /// Opens the exact saved device's window after the factory produced a model.
    /// A failed/unavailable composition requests no window, so the app never
    /// presents an empty remote window as if a device had been connected. Only
    /// the exact model this call observed or published may be presented: a late
    /// old request must not surface a newer generation's window.
    func present(_ device: SavedDevice) async {
        guard let model = await open(device) else { return }
        guard models[device.deviceID] === model else { return }
        showWindow?(device.deviceID)
    }

    /// Tears down one remote workspace and releases its client. Other devices
    /// remain connected; local Host state is untouched. Invalidating the pending
    /// token first keeps a factory result that returns later from reopening the
    /// closed window, while a newer explicit open can still use its own token.
    func close(_ deviceID: DeviceID) async {
        opening[deviceID] = nil
        failures[deviceID] = nil
        guard let model = models.removeValue(forKey: deviceID) else { return }
        await model.close()
    }

    /// Disconnects every active remote workspace. Used on quit so remote clients
    /// release their attachments and grants before the process exits. Local
    /// terminals keep running under their own Host lifecycle. In-flight factory
    /// opens are invalidated before their windows can publish or present.
    func closeAll() async {
        retired = true
        opening.removeAll()
        let active = models
        models.removeAll()
        failures.removeAll()
        for (_, model) in active { await model.close() }
    }
}
#endif