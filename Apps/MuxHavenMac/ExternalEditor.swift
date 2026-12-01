#if os(macOS)
import AppKit
import Foundation

/// NSWorkspace is the only launch boundary. The saved bundle ID is resolved on every use.
@MainActor struct ExternalEditor {
    enum Problem: Error, Equatable {
        case missingApplication, invalidLocation, openFailed
        var message: String {
            switch self {
            case .missingApplication: Strings.editorMissing
            case .invalidLocation: Strings.editorInvalidLocation
            case .openFailed: Strings.editorOpenFailed
            }
        }
    }
    var resolveApplication: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    var openItem: (URL, URL) async throws -> Void = { item, application in
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            NSWorkspace.shared.open([item], withApplicationAt: application, configuration: configuration) { _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
    func open(directory: URL, bundleIdentifier: String) async throws {
        guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.path.utf8.contains(0) else { throw Problem.invalidLocation }
        guard !bundleIdentifier.isEmpty, let application = resolveApplication(bundleIdentifier) else { throw Problem.missingApplication }
        do { try Task.checkCancellation(); try await openItem(directory, application) }
        catch is CancellationError { throw CancellationError() }
        catch { throw Problem.openFailed }
    }
}
#endif
