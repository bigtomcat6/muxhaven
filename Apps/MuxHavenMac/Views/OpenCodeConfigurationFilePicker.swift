#if os(macOS)
import AppKit
import UniformTypeIdentifiers

@MainActor
enum OpenCodeConfigurationFilePicker {
    static func chooseFile(startingAt: URL? = nil) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, UTType(filenameExtension: "jsonc") ?? .plainText]
        panel.directoryURL = startingAt?.deletingLastPathComponent()
        panel.prompt = Strings.choose
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        return response == .OK ? panel.url : nil
    }
}
#endif
