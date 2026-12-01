#if os(macOS)
import Foundation
import MuxHavenCore

extension AppModel {
    /// Records whether this window controls a session's input. Read-only shows only after it has
    /// persisted for 300 ms, because every attach briefly reports read-only while connecting;
    /// regaining control clears it at once (UI icon spec §6.3).
    func reportControl(_ id: TerminalSessionID, controlling: Bool, attachmentID: UUID? = nil) async {
        if let attachmentID {
            guard openCodeTabsAttachments[id] == attachmentID else { return }
            setOpenCodeTabsControl(id, attachmentID: attachmentID, controlling: controlling)
        }
        let generation = (controlGenerations[id] ?? 0) + 1
        controlGenerations[id] = generation
        guard !controlling else {
            readOnlySessions.remove(id)
            return
        }
        guard (try? await Task.sleep(for: .milliseconds(300))) != nil,
              controlGenerations[id] == generation else { return }
        readOnlySessions.insert(id)
    }

    func takeControl(_ id: TerminalSessionID) async {
        let intent = openCodeTabIntent?.id, attachment = openCodeTabsAttachments[id]
        if let conversation = conversationModels[id], session(id)?.surface == .conversation {
            let previousError = conversation.actionError
            let granted = await conversation.takeControl()
            if granted {
                if takeControlTarget == id { takeControlTarget = nil }
            } else if conversation.actionError != previousError,
                      route == .session(id), openCodeTabsAttachments[id] == attachment {
                launchError = conversation.actionError ?? Strings.operationFailed
            }
            return
        }
        do { try await host.takeControl(id) }
        catch {
            if openCodeTabIntent?.id == intent { cancelOpenCodeTabIntent() }
            if route == .session(id), openCodeTabsAttachments[id] == attachment { launchError = Strings.operationFailed }
        }
    }
}
#endif
