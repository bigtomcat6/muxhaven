#if os(macOS)
import Foundation
import MuxHavenCore

enum OpenCodeConfigurationEditError: Error { case invalidReference, missingReference }

extension AppModel {
    /// Only the explicit default tag clears a selection; unavailable snapshots stay actionable.
    func resolveOpenCodeConfigurationSelection(id: UUID?, current: OpenCodeConfigurationReference?) -> OpenCodeConfigurationReference? {
        guard let id else { return nil }
        return preferences.openCodeConfigurations.first { $0.id == id } ?? current
    }

    func registerOpenCodeConfiguration(name: String, file: URL) throws -> OpenCodeConfigurationReference {
        let reference = try configurationReference(id: UUID(), name: name, file: file)
        var proposed = preferences
        proposed.openCodeConfigurations.append(reference)
        try commitOpenCodeConfigurationPreferences(proposed)
        return reference
    }

    func renameOpenCodeConfiguration(id: UUID, name: String) throws {
        guard let entry = preferences.openCodeConfigurations.first(where: { $0.id == id }) else {
            throw OpenCodeConfigurationEditError.missingReference
        }
        let replacement = try configurationReference(id: id, name: name, file: URL(fileURLWithPath: entry.path))
        try replaceOpenCodeConfiguration(replacement)
    }

    func reselectOpenCodeConfiguration(id: UUID, file: URL) throws {
        guard let entry = preferences.openCodeConfigurations.first(where: { $0.id == id }) else {
            throw OpenCodeConfigurationEditError.missingReference
        }
        try replaceOpenCodeConfiguration(configurationReference(id: id, name: entry.name, file: file))
    }

    func removeOpenCodeConfiguration(id: UUID) throws {
        var proposed = preferences
        proposed.openCodeConfigurations.removeAll { $0.id == id }
        if proposed.lastOpenCodeConfigurationID == id { proposed.lastOpenCodeConfigurationID = nil }
        try commitOpenCodeConfigurationPreferences(proposed)
    }

    func showOpenCodeLaunchPanel(from session: TerminalSession) {
        guard launchPanel == nil else { return }
        launchPanel = LaunchPanelContext(directory: session.workingDirectory, workspace: nil,
            harness: .opencode, openCodeConfiguration: session.openCodeConfiguration)
    }

    private func configurationReference(id: UUID, name: String, file: URL) throws -> OpenCodeConfigurationReference {
        let label = AttentionText.sanitize(name).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, file.isFileURL, file.path.hasPrefix("/"), !file.path.utf8.contains(0),
              !file.absoluteString.contains("%00") else { throw OpenCodeConfigurationEditError.invalidReference }
        return OpenCodeConfigurationReference(id: id, name: label, path: file.standardizedFileURL.path)
    }

    private func replaceOpenCodeConfiguration(_ entry: OpenCodeConfigurationReference) throws {
        var proposed = preferences
        guard let index = proposed.openCodeConfigurations.firstIndex(where: { $0.id == entry.id }) else {
            throw OpenCodeConfigurationEditError.missingReference
        }
        proposed.openCodeConfigurations[index] = entry
        try commitOpenCodeConfigurationPreferences(proposed)
    }
}
#endif
