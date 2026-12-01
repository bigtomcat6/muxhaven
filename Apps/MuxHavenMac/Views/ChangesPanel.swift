#if os(macOS)
import AppKit
import SwiftUI
import MuxHavenCore

struct ChangesPanel: View {
    let model: AppModel
    @Bindable var review: RepositoryReviewModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(Strings.changes).font(.title2).accessibilityAddTraits(.isHeader)
                Spacer()
                if review.isRefreshing { ProgressView().controlSize(.small) }
                Button { review.refresh() } label: { Label(Strings.refreshChanges, systemImage: "arrow.clockwise") }
                    .accessibilityIdentifier("repository-refresh")
            }
            if let snapshot = review.snapshot {
                Text(snapshot.worktreeRoot).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(snapshot.worktreeRoot)
                Text(Strings.repositorySummary(snapshot)).font(.callout)
            }
            if let message = review.problemMessage {
                Text(message).textSelection(.enabled).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if review.snapshot?.changes.isEmpty == true {
                ContentUnavailableView(Strings.noLocalChanges, systemImage: "checkmark.circle")
            } else {
                HSplitView {
                    List(selection: Binding(get: { review.selectedPath }, set: { path in
                        if let path { review.selectFile(path, side: review.side) }
                    })) {
                        ForEach(review.snapshot?.changes ?? []) { change in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(change.path).lineLimit(1).help(change.path)
                                if let original = change.originalPath { Text("← " + original).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                                Text(states(change)).font(.caption).foregroundStyle(change.conflicted ? .orange : .secondary)
                            }
                            .tag(change.path)
                            .accessibilityLabel(change.path + ", " + states(change))
                        }
                    }
                    .disabled(review.isRefreshing)
                    .frame(minWidth: 200, idealWidth: 250, maxWidth: 320)
                    VStack(alignment: .leading, spacing: 10) {
                        if let change = review.selectedChange, !change.untracked {
                            Picker(Strings.diffPreview, selection: Binding(get: { review.side }, set: { review.selectFile(change.path, side: $0) })) {
                                Text(Strings.stagedChanges).tag(GitDiffSide.staged).disabled(!change.staged)
                                Text(Strings.unstagedChanges).tag(GitDiffSide.unstaged).disabled(!change.unstaged)
                            }.pickerStyle(.segmented).disabled(review.isRefreshing)
                        }
                        diffContent
                    }.frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let message = review.editorProblem { Text(message).font(.callout).foregroundStyle(.orange) }
            HStack {
                Button(review.editorActionTitle) { review.requestEditorOpen(bundleIdentifier: model.preferences.externalEditorBundleIdentifier) }
                    .disabled(review.editorDirectory == nil).accessibilityIdentifier("repository-open-editor")
                if review.selectedChange != nil {
                    Button(review.selectedChange?.path.hasSuffix("/") == true ? Strings.openChangedDirectory : Strings.openChangedFile) { review.requestEditorOpen(bundleIdentifier: model.preferences.externalEditorBundleIdentifier, selectedFile: true) }
                        .disabled(review.isRefreshing)
                    Button(Strings.revealConfiguration) { review.revealSelectedFile() }.disabled(review.isRefreshing)
                }
                Spacer()
                SheetCancelButton { model.cancelRepositoryReview(generation: review.id) }.fixedSize()
            }
        }
        .padding(20).frame(width: 920, height: 590)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in review.activated() }
        .onDisappear { review.close() }
    }

    @ViewBuilder private var diffContent: some View {
        if review.isLoadingDiff { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        else if let problem = review.diffProblem { note(Strings.repositoryProblem(problem)) }
        else if review.selectedChange?.untracked == true { note(review.selectedChange?.path.hasSuffix("/") == true ? Strings.untrackedDirectoryHelp : Strings.untrackedDiffHelp) }
        else if let preview = review.preview {
            if preview.isBinary { note(Strings.binaryDiffHelp) }
            else {
                if preview.isTruncated { Text(Strings.truncatedDiffHelp).font(.callout).foregroundStyle(.secondary) }
                ReadOnlyDiffView(text: preview.text).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else { note(Strings.selectChangeHelp) }
    }
    private func note(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func states(_ change: GitFileChange) -> String {
        [(change.staged, Strings.stagedChanges), (change.unstaged, Strings.unstagedChanges),
         (change.untracked, Strings.untrackedChanges), (change.conflicted, Strings.conflictedChanges)]
            .filter(\.0).map(\.1).joined(separator: " · ")
    }
}
#endif
