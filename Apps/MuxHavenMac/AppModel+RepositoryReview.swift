#if os(macOS)
import AppKit
import Foundation
import UniformTypeIdentifiers
import MuxHavenCore

extension AppModel {
    var repositoryReviewOwnsFocus: Bool { repositoryReview != nil || repositoryReviewDismissing != nil }
    var repositoryReviewSelection: RepositoryReviewModel.Selection? {
        guard case .session(let id) = route, let session = session(id) else { return nil }
        return RepositoryReviewModel.Selection(session)
    }
    var canReviewRepository: Bool { repositoryReviewSelection != nil }

    @discardableResult func openRepositoryReview() -> Bool {
        guard !repositoryReviewOwnsFocus, !quickSwitchOwnsFocus, canReviewRepository,
              launchPanel == nil, recoveryTarget == nil, !restorePrompt,
              renameTarget == nil, endTarget == nil, takeControlTarget == nil,
              workspaceNamePrompt == nil, claimMovePrompt == nil, deleteWorkspaceTarget == nil,
              case .session(let id) = route, let session = session(id) else { return false }
        repositoryReviewRestoreFocus = QuickSwitchFocusRestoration.capture(model: self)
        repositoryReview = RepositoryReviewModel(host: host, session: session)
        return true
    }
    func reconcileRepositoryReviewSelection() {
        guard let review = repositoryReview else { return }
        guard case .session(let id) = route, let session = session(id) else { cancelRepositoryReview(); return }
        review.select(session)
    }
    func cancelRepositoryReview(generation: UUID? = nil) {
        guard let review = repositoryReview, generation == nil || review.id == generation else { return }
        review.close(); repositoryReviewDismissing = review.id; repositoryReview = nil
    }
    func finishRepositoryReviewDismissal() {
        guard repositoryReviewDismissing != nil else { return }
        repositoryReviewRestoreFocus?(); repositoryReviewRestoreFocus = nil
        repositoryReviewDismissing = nil
    }
    @discardableResult func setExternalEditor(_ identifier: String?) -> Bool {
        do {
            try commitExternalEditorPreference(identifier)
            externalEditorError = nil; return true
        } catch { externalEditorError = Strings.editorSaveFailed; return false }
    }
    func chooseExternalEditor() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]; panel.canChooseDirectories = false
        panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.title = Strings.chooseEditor
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let identifier = Bundle(url: url)?.bundleIdentifier,
              NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) != nil else {
            externalEditorError = ExternalEditor.Problem.missingApplication.message; return
        }
        setExternalEditor(identifier)
    }
}
#endif
