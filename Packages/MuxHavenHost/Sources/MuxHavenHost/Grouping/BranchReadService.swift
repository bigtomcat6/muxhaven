import Dispatch
import Foundation
import MuxHavenCore

/// Periodic HEAD reads never occupy the MainActor or Swift's cooperative executor.
public actor BranchReadService {
    private let ioQueue = DispatchQueue(label: "org.muxhaven.branch-read", qos: .utility)
    private let readHead: @Sendable (URL) -> HeadState?

    public init() {
        readHead = { RepositoryResolver.readHead(gitDirectory: $0) }
    }

    init(readHead: @escaping @Sendable (URL) -> HeadState?) {
        self.readHead = readHead
    }

    public func read(gitDirectories: [URL]) async -> [URL: HeadState] {
        guard !Task.isCancelled else { return [:] }
        // Cancellation cannot interrupt filesystem I/O. Resume only after this batch has
        // actually finished, so the caller can retain ownership until the queue drains.
        return await withCheckedContinuation { continuation in
            ioQueue.async { [readHead] in
                var seen: Set<URL> = []
                var heads: [URL: HeadState] = [:]
                for directory in gitDirectories {
                    let key = directory.resolvingSymlinksInPath().standardizedFileURL
                    guard seen.insert(key).inserted else { continue }
                    if let head = readHead(key) { heads[key] = head }
                }
                continuation.resume(returning: heads)
            }
        }
    }
}
