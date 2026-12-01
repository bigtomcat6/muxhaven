#if os(macOS)
import Foundation

extension AppModel {
    func branchVisibilityChanged() {
        if windowIsVisible { startBranchRefreshIfNeeded() }
        else { cancelBranchRefresh() }
    }

    func cancelBranchRefresh() {
        store.invalidateHeadRefresh()
        // Keep the handle: a cancelled Task may still own a Dispatch filesystem read.
        branchRefreshTask?.cancel()
    }

    func startBranchRefreshIfNeeded() {
        guard started, windowIsVisible, branchRefreshTask == nil else { return }
        branchRefreshTask = Task { [weak self, branchReadService, branchSleep] in
            while !Task.isCancelled {
                guard let batch = self?.beginBranchRefresh() else { break }
                let heads = await branchReadService.read(gitDirectories: batch.keys)
                if !Task.isCancelled { self?.store.applyHeads(heads, generation: batch.generation) }
                guard !Task.isCancelled else { break }
                do { try await branchSleep() } catch { break }
            }
            // Only this task releases the owner, after its actual I/O has finished.
            self?.branchRefreshTask = nil
            self?.startBranchRefreshIfNeeded()
        }
    }

    private func beginBranchRefresh() -> (generation: UInt64, keys: [URL])? {
        guard started, windowIsVisible else { return nil }
        branchGeneration &+= 1
        return (branchGeneration, store.beginHeadRefresh(generation: branchGeneration))
    }
}
#endif
