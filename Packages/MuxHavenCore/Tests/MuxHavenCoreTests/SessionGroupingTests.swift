import Foundation
import Testing
@testable import MuxHavenCore

@Suite("Session grouping")
struct SessionGroupingTests {
    @Test func endedSessionsDoNotBreakPinnedFallbackOrdering() throws {
        let key = GroupKey.directory(path: "/synthetic")
        let live = summary(key, created: 0, running: true)
        let ended = summary(key, created: 5, ended: true)
        let pinned = summary(key, created: 10, pinned: true, running: true)
        let group = try #require(SessionGrouping.sections(for: [live, ended, pinned], workspaces: []).first)
        #expect(group.sessions == [pinned.id, live.id])
        #expect(group.ended == [ended.id])
    }
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func repository(_ name: String) -> RepositoryInfo {
        let common = URL(fileURLWithPath: "/code/\(name)/.git")
        return RepositoryInfo(
            gitDirectory: common, commonDirectory: common,
            worktreeRoot: URL(fileURLWithPath: "/code/\(name)"), displayName: name
        )
    }

    private func summary(
        _ group: GroupKey, created: TimeInterval, activity: TimeInterval? = nil,
        pinned: Bool = false, running: Bool = false, ended: Bool = false, needsYou: TimeInterval? = nil
    ) -> SessionSummary {
        SessionSummary(
            id: TerminalSessionID(), group: group,
            createdAt: t0.addingTimeInterval(created),
            lastActivityAt: t0.addingTimeInterval(activity ?? created),
            pinned: pinned, isRunning: running, isEnded: ended,
            needsYouSince: needsYou.map { t0.addingTimeInterval($0) }
        )
    }

    @Test("Assignment follows chosen workspace, claiming workspace, repository, then directory")
    func assignmentPrecedence() {
        let api = repository("api")
        let w1 = Workspace(id: UUID(), name: "W1", claimedRepositories: [])
        let w2 = Workspace(id: UUID(), name: "W2", claimedRepositories: [api.commonDirectory.path])
        let w3 = Workspace(id: UUID(), name: "W3", claimedRepositories: [api.commonDirectory.path])
        let launch = URL(fileURLWithPath: "/code/api/src")

        #expect(GroupAssigner.assign(launchDirectory: launch, repository: api, chosenWorkspace: w1.id, workspaces: [w1, w2]) == .workspace(w1.id))
        #expect(GroupAssigner.assign(launchDirectory: launch, repository: api, chosenWorkspace: nil, workspaces: [w2, w3]) == .workspace(w2.id))
        #expect(GroupAssigner.assign(launchDirectory: launch, repository: api, chosenWorkspace: nil, workspaces: [w1]) == .repository(commonDirectory: api.commonDirectory.path))
        #expect(GroupAssigner.assign(launchDirectory: URL(fileURLWithPath: "/tmp/notes/../notes"), repository: nil, chosenWorkspace: nil, workspaces: []) == .directory(path: "/tmp/notes"))
        #expect(GroupAssigner.assign(launchDirectory: launch, repository: api, chosenWorkspace: UUID(), workspaces: [w2]) == .workspace(w2.id))
    }

    @Test("A later claim does not move an existing session")
    func laterClaimDoesNotMoveExistingSession() {
        let path = "/code/api/.git"
        let session = summary(.repository(commonDirectory: path), created: 0)
        let claiming = Workspace(id: UUID(), name: "Product", claimedRepositories: [path])
        let sections = SessionGrouping.sections(for: [session], workspaces: [claiming])
        #expect(sections.first?.key == .repository(commonDirectory: path))
        #expect(sections.first?.sessions == [session.id])
        #expect(sections.last?.key == .workspace(claiming.id))
        #expect(sections.last?.sessions == [])
    }

    @Test("Groups needing you come first, then running groups, then idle groups by activity")
    func groupsNeedingYouComeFirst() {
        let older = summary(.directory(path: "/a"), created: 0, needsYou: 100)
        let newer = summary(.directory(path: "/b"), created: 0, needsYou: 200)
        let running = summary(.directory(path: "/c"), created: 0, activity: 50, running: true)
        let idleRecent = summary(.directory(path: "/d"), created: 0, activity: 400)
        let idleOld = summary(.directory(path: "/e"), created: 0, activity: 10)
        let keys = SessionGrouping.sections(for: [idleOld, running, older, idleRecent, newer], workspaces: []).map(\.key)
        #expect(keys == [.directory(path: "/b"), .directory(path: "/a"), .directory(path: "/c"), .directory(path: "/d"), .directory(path: "/e")])
    }

    @Test("Order inside a group follows creation time, whatever the status")
    func orderInsideGroupIsStable() {
        let group = GroupKey.directory(path: "/a")
        let first = summary(group, created: 1, activity: 900)
        let second = summary(group, created: 2, needsYou: 500)
        let third = summary(group, created: 3, activity: 3, running: true)
        let section = SessionGrouping.sections(for: [third, first, second], workspaces: []).first
        #expect(section?.sessions == [first.id, second.id, third.id])
        #expect(section?.needsYouCount == 1)
        #expect(section?.runningCount == 1)
    }

    @Test("Pinned sessions come first inside a group")
    func pinnedComeFirstInsideGroup() {
        let group = GroupKey.directory(path: "/a")
        let a = summary(group, created: 1)
        let b = summary(group, created: 2, pinned: true)
        let c = summary(group, created: 3)
        let d = summary(group, created: 4, pinned: true)
        #expect(SessionGrouping.sections(for: [a, b, c, d], workspaces: []).first?.sessions == [b.id, d.id, a.id, c.id])
    }

    @Test("Ended sessions are listed separately, and an all-ended group still appears")
    func endedAreSeparated() {
        let live = summary(.directory(path: "/a"), created: 1, running: true)
        let endedLate = summary(.directory(path: "/a"), created: 3, ended: true)
        let endedEarly = summary(.directory(path: "/a"), created: 2, ended: true)
        let onlyEnded = summary(.directory(path: "/b"), created: 1, ended: true)
        let sections = SessionGrouping.sections(for: [endedLate, live, onlyEnded, endedEarly], workspaces: [])
        let a = sections.first { $0.key == .directory(path: "/a") }
        #expect(a?.sessions == [live.id])
        #expect(a?.ended == [endedEarly.id, endedLate.id])
        #expect(sections.contains { $0.key == .directory(path: "/b") && $0.ended == [onlyEnded.id] })
    }

    @Test("Empty repository groups disappear; empty workspaces come last in workspace order")
    func emptyRepositoryGroupsDisappearAndEmptyWorkspacesComeLast() {
        let w1 = Workspace(id: UUID(), name: "W1", claimedRepositories: ["/code/x/.git"])
        let w2 = Workspace(id: UUID(), name: "W2", claimedRepositories: [])
        let session = summary(.directory(path: "/a"), created: 0)
        let keys = SessionGrouping.sections(for: [session], workspaces: [w1, w2]).map(\.key)
        #expect(keys == [.directory(path: "/a"), .workspace(w1.id), .workspace(w2.id)])
        #expect(!keys.contains(.repository(commonDirectory: "/code/x/.git")))
    }
}
