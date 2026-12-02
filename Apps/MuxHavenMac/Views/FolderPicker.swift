#if os(macOS)
import AppKit

@MainActor
enum FolderPicker {
    /// Asks for one directory, starting at `directory`; nil when cancelled.
    static func chooseDirectory(
        startingAt directory: URL, prompt: String = Strings.newShell, message: String = Strings.chooseFolderMessage,
        canCreateDirectories: Bool = true
    ) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = canCreateDirectories
        panel.directoryURL = directory
        panel.prompt = prompt
        panel.message = message
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            response = await panel.beginSheetModal(for: window)
            // AppKit can call completion while the panel is still on screen.
            panel.orderOut(nil)
        } else {
            response = panel.runModal()
        }
        return response == .OK ? panel.url : nil
    }
}
#endif
