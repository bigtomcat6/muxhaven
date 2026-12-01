#if os(macOS)
import Foundation
import MuxHavenCore

extension AppModel {
    var canLaunchWorktree: Bool { !updatingBackgroundHost && hostRuntimeInfo?.supportsWorktreeLaunch == true }

    func prepareLaunchLocation(_ launch: ValidatedLaunch, panelID: UUID) async throws -> String {
        if launch.location == .currentDirectory { return launch.directory }
        guard let form = worktreeLaunch, form.isValid else { throw RepositoryProblem.cancelled }
        let generation = form.generation
        func checkCurrent() throws {
            guard !Task.isCancelled, launchPanel?.id == panelID, worktreeLaunch === form,
                  form.isValid, form.generation == generation else { throw RepositoryProblem.cancelled }
        }
        try checkCurrent()
        let before = try await host.worktrees(at: launch.directory)
        guard await host.runtimeInfo()?.supportsWorktreeLaunch == true else { throw RepositoryProblem.unsupported }
        try checkCurrent()
        let candidate: GitWorktree
        switch launch.location {
        case .currentDirectory: return launch.directory
        case .existingWorktree(let path):
            guard let entry = before.first(where: { $0.path == path }), form.isUsable(entry) else { throw RepositoryProblem.changed }
            candidate = entry
        case .newWorktree(let request):
            guard request.sourceDirectory == launch.directory, !form.requiresReconciliation else { throw RepositoryProblem.invalidRequest }
            form.isCreating = true
            defer { form.isCreating = false }
            do {
                candidate = try await host.createWorktree(request, operationID: form.operationID(for: request))
                if form.isValid, form.generation == generation { form.retainedDirectory = candidate.path }
            } catch {
                if form.isValid, form.generation == generation {
                    switch error as? RepositoryProblem {
                    case .partialCreation(let path, _):
                        form.retainedDirectory = path; form.requiresReconciliation = true
                    case .timedOut, .changed, nil:
                        form.retainedDirectory = request.destination; form.requiresReconciliation = true
                    case .busy, .invalidRequest, .notRepository, .unsupported, .unsupportedPath, .tooLarge, .gitFailed, .cancelled:
                        // These domain refusals precede mutation; started failures are partialCreation.
                        // Only a later explicit attempt gets a new identity; uncertain results do not.
                        form.discardUnmutatedCreation()
                    }
                }
                throw error
            }
        }
        do {
            try checkCurrent()
            // Even a replayed successful mutation is an observation from the past. Re-list the
            // original repository before handing its directory to terminal creation.
            let current = try await host.worktrees(at: launch.directory)
            try checkCurrent()
            guard before.first?.path == current.first?.path,
                  let verified = current.first(where: { $0.path == candidate.path }), form.isUsable(verified) else { throw RepositoryProblem.changed }
            let target = try await host.worktrees(at: verified.path)
            try checkCurrent()
            guard target.first?.path == current.first?.path, target.contains(where: { $0.path == verified.path && !$0.isBare && !$0.isPrunable && !$0.isLocked }) else { throw RepositoryProblem.changed }
            form.retainedDirectory = verified.path
            return verified.path
        } catch {
            if case .newWorktree = launch.location, form.isValid, form.generation == generation {
                form.retainedDirectory = candidate.path
                form.requiresReconciliation = true
            }
            throw error
        }
    }

    func worktreeSessionCount(_ worktree: GitWorktree) -> Int {
        sessions.filter { session in
            guard session.process.isLive, let root = store.entries[session.id]?.repository?.worktreeRoot.path else { return false }
            return WorktreeLaunchModel.contains(root, root: worktree.path) && WorktreeLaunchModel.contains(worktree.path, root: root)
        }.count
    }
}
#endif
