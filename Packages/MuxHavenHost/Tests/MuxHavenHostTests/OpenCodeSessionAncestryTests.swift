import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct OpenCodeSessionAncestryTests {
    @Test func walksToTheUniqueRootAndRequiresOneDirectory() async throws {
        let records: [String: (parent: String?, directory: String)] = [
            "ses_child": ("ses_parent", "/work"),
            "ses_parent": ("ses_root", "/work"),
            "ses_root": (nil, "/work"),
        ]

        let result = try await OpenCodeSessionAncestryResolver.resolve(
            HarnessSessionID("ses_child"), expectedDirectory: "/work",
            until: .now + .seconds(1)
        ) { id in
            let record = try #require(records[id.rawValue])
            return OpenCodeSessionRecord(id: id.rawValue, parentID: record.parent, directory: record.directory)
        }

        #expect(result.root == HarnessSessionID("ses_root"))
        #expect(result.directory == "/work")
    }

    @Test func rejectsAChainThatChangesDirectory() async throws {
        let records: [String: (parent: String?, directory: String)] = [
            "ses_child": ("ses_parent", "/work"),
            "ses_parent": ("ses_root", "/other"),
            "ses_root": (nil, "/work"),
        ]

        await #expect(throws: OpenCodeServiceError.invalidRequest) {
            _ = try await OpenCodeSessionAncestryResolver.resolve(
                HarnessSessionID("ses_child"), expectedDirectory: "/work",
                until: .now + .seconds(1)
            ) { id in
                let record = try #require(records[id.rawValue])
                return OpenCodeSessionRecord(id: id.rawValue, parentID: record.parent, directory: record.directory)
            }
        }
    }

    @Test func rejectsCyclesInvalidParentsAndOverlongChains() async throws {
        let cycle = [
            "ses_child": "ses_parent",
            "ses_parent": "ses_child",
        ]
        await #expect(throws: OpenCodeServiceError.invalidRequest) {
            _ = try await OpenCodeSessionAncestryResolver.resolve(
                HarnessSessionID("ses_child"), expectedDirectory: nil,
                until: .now + .seconds(1)
            ) { id in
                OpenCodeSessionRecord(id: id.rawValue, parentID: cycle[id.rawValue], directory: "/work")
            }
        }

        await #expect(throws: OpenCodeServiceError.invalidRequest) {
            _ = try await OpenCodeSessionAncestryResolver.resolve(
                HarnessSessionID("ses_child"), expectedDirectory: nil,
                until: .now + .seconds(1)
            ) { id in
                OpenCodeSessionRecord(id: id.rawValue, parentID: "bad-id", directory: "/work")
            }
        }

        await #expect(throws: OpenCodeServiceError.invalidRequest) {
            _ = try await OpenCodeSessionAncestryResolver.resolve(
                HarnessSessionID("ses_0"), expectedDirectory: nil,
                until: .now + .seconds(1)
            ) { id in
                let index = Int(id.rawValue.dropFirst("ses_".count)) ?? 0
                return OpenCodeSessionRecord(
                    id: id.rawValue,
                    parentID: "ses_\(index + 1)",
                    directory: "/work"
                )
            }
        }
    }

    @Test func rejectsAnInvalidStartOrMissingRootAndEnforcesTheDeadline() async throws {
        await #expect(throws: OpenCodeServiceError.invalidRequest) {
            _ = try await OpenCodeSessionAncestryResolver.resolve(
                HarnessSessionID("not-a-session"), expectedDirectory: nil,
                until: .now + .seconds(1)
            ) { _ in
                Issue.record("an invalid session ID must not be loaded")
                throw OpenCodeServiceError.invalidRequest
            }
        }

        await #expect(throws: OpenCodeServiceError.startupTimedOut) {
            _ = try await OpenCodeSessionAncestryResolver.resolve(
                HarnessSessionID("ses_child"), expectedDirectory: nil,
                until: .now - .seconds(1)
            ) { _ in
                Issue.record("an expired deadline must not load session metadata")
                throw OpenCodeServiceError.startupTimedOut
            }
        }
    }
}
