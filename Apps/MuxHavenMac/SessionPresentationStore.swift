#if os(macOS)
import Foundation
import MuxHavenCore
import Observation

/// App-side presentation of one session. The group is fixed when the session is first seen.
struct SessionPresentation: Equatable {
    var group: GroupKey
    var repository: RepositoryInfo?
    var head: HeadState?
    var pinned = false
    var customName: String?
    /// What the user has seen of this session's status (UI spec §5).
    var read = ReadState()
}

/// Repository display details stay in memory; committed organization is projected from the Host.
@MainActor @Observable
final class SessionPresentationStore {
    private(set) var entries: [TerminalSessionID: SessionPresentation] = [:]
    @ObservationIgnored private var incarnations: [TerminalSessionID: UUID] = [:]
    private struct HeadRefreshSnapshot {
        let generation: UInt64
        let requested: Set<URL>
        let entries: [TerminalSessionID: (incarnation: UUID, gitDirectory: URL)]
    }
    @ObservationIgnored private var headRefreshSnapshot: HeadRefreshSnapshot?
    var hasHeadRefreshSnapshot: Bool { headRefreshSnapshot != nil }

    /// Resolves the repository and assigns the group once; a known ID is left unchanged.
    func register(_ session: TerminalSession, workspaces: [Workspace] = []) {
        if entries[session.id] != nil {
            project(session)
            return
        }
        let directory = URL(fileURLWithPath: session.workingDirectory)
        let repository = RepositoryResolver.resolve(launchDirectory: directory)
        incarnations[session.id] = UUID()
        entries[session.id] = SessionPresentation(
            group: GroupAssigner.assign(
                launchDirectory: directory, repository: repository,
                chosenWorkspace: nil, workspaces: workspaces
            ),
            repository: repository,
            head: repository.flatMap { RepositoryResolver.readHead(gitDirectory: $0.gitDirectory) }
        )
        project(session)
    }

    private func project(_ session: TerminalSession) {
        guard let metadata = session.metadata else { return }
        if let group = metadata.group { entries[session.id]?.group = group }
        entries[session.id]?.customName = metadata.customName
        entries[session.id]?.pinned = metadata.pinned
        entries[session.id]?.read = metadata.read
    }

    /// A move the user made (UI spec §4.3); nothing moves a session on its own.
    func move(_ id: TerminalSessionID, to group: GroupKey) {
        entries[id]?.group = group
    }

    func setPinned(_ id: TerminalSessionID, _ pinned: Bool) {
        entries[id]?.pinned = pinned
    }

    func rename(_ id: TerminalSessionID, to name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        entries[id]?.customName = trimmed?.isEmpty == false ? trimmed : nil
    }

    /// Records a new catalogue observation; `previous` is the session as last observed.
    func observe(_ session: TerminalSession, previous: TerminalSession?, at now: Date) {
        guard session.metadata == nil else { return }
        entries[session.id]?.read.observe(session.activity, previous: previous?.activity, at: now)
    }

    func markRead(_ session: TerminalSession) {
        guard let entry = entries[session.id] else { return }
        var read = entry.read
        read.markRead(session.activity)
        if read != entry.read { entries[session.id]?.read = read }
    }

    func remove(_ id: TerminalSessionID) {
        entries.removeValue(forKey: id)
        incarnations.removeValue(forKey: id)
    }

    /// One durable record replaced its terminal lifetime during a surface switch. The
    /// group, name, pin and read baseline belong to the record, not the old lifetime.
    func migrate(from old: TerminalSessionID, to new: TerminalSessionID, session: TerminalSession) {
        guard old != new, let presentation = entries.removeValue(forKey: old) else { return }
        incarnations.removeValue(forKey: old)
        entries[new] = presentation
        incarnations[new] = UUID()
        project(session)
    }

    /// RepositoryResolver already canonicalizes these per-worktree keys at registration.
    /// Do not resolve filesystem identities again on the MainActor during periodic work.
    func beginHeadRefresh(generation: UInt64) -> [URL] {
        var snapshot: [TerminalSessionID: (incarnation: UUID, gitDirectory: URL)] = [:]
        for (id, entry) in entries {
            guard let repository = entry.repository, let incarnation = incarnations[id] else { continue }
            snapshot[id] = (incarnation, repository.gitDirectory)
        }
        let requested = Set(snapshot.values.map(\.gitDirectory))
        headRefreshSnapshot = HeadRefreshSnapshot(generation: generation, requested: requested, entries: snapshot)
        return Array(requested)
    }

    func applyHeads(_ heads: [URL: HeadState], generation: UInt64) {
        guard let snapshot = headRefreshSnapshot, snapshot.generation == generation else { return }
        headRefreshSnapshot = nil
        for (id, identity) in snapshot.entries {
            guard incarnations[id] == identity.incarnation,
                  entries[id]?.repository?.gitDirectory == identity.gitDirectory,
                  snapshot.requested.contains(identity.gitDirectory) else { continue }
            let head = heads[identity.gitDirectory]
            if entries[id]?.head != head { entries[id]?.head = head }
        }
    }

    func invalidateHeadRefresh() {
        headRefreshSnapshot = nil
    }
}
#endif
