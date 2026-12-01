#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost

/// Bridges the presentation window to the owning Host. The Host owns service discovery,
/// version checks, exact-generation routing and every mutation.
@MainActor
final class HostAutomationsProvider: AutomationsProviding {
    private let appModel: AppModel

    init(appModel: AppModel) {
        self.appModel = appModel
    }

    func perform(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        // The facade or exact selected peer applies capability and routing. An
        // unavailable active runtime must not hide a healthy draining owner, and
        // only a positively unsupported Host may report `unsupportedHost`.
        await appModel.host.openCodeAutomation(request)
    }
}
#endif
