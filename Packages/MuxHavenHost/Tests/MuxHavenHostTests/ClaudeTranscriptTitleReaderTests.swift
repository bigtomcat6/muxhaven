#if canImport(Darwin)
import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

struct ClaudeTranscriptTitleReaderTests {
    private let session = HarnessSessionID("00000000-0000-4000-8000-000000000001")

    private func makeRoot() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("MH-transcript-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func transcript(_ root: URL, components: String = "projects/-tmp") throws -> URL {
        let directory = components.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(session.rawValue + ".jsonl")
        let line = #"""
        {"sessionId":"\#(session.rawValue)","type":"user","message":{"role":"user","content":"Saved title"}}

        """#
        try Data(line.utf8).write(to: url)
        return url
    }

    @Test func readsARegularTranscriptUnderThePinnedRoot() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try transcript(root)
        #expect(ClaudeTranscriptTitleReader.read(transcriptPath: file.path, session: session,
                                                  projectsRoot: root) == "Saved title")
    }

    @Test func allowsASymlinkedProjectsRootButNoSymlinkBelowIt() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let pinned = root.appendingPathComponent("real-root")
        let alias = root.appendingPathComponent("alias-root")
        try FileManager.default.createDirectory(at: pinned, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: pinned)
        let file = try transcript(pinned)
        #expect(ClaudeTranscriptTitleReader.read(transcriptPath: file.path, session: session,
                                                  projectsRoot: alias) == "Saved title")

        let escapes = root.appendingPathComponent("escaped")
        try FileManager.default.createDirectory(at: escapes, withIntermediateDirectories: false)
        let outside = try transcript(escapes)
        let linkedDirectory = pinned.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: escapes)
        let throughLink = linkedDirectory.appendingPathComponent(outside.lastPathComponent)
        #expect(ClaudeTranscriptTitleReader.read(transcriptPath: throughLink.path, session: session,
                                                  projectsRoot: pinned) == nil)
        let bypass = pinned.path + "/linked/../projects/-tmp/" + file.lastPathComponent
        #expect(ClaudeTranscriptTitleReader.read(transcriptPath: bypass, session: session,
                                                  projectsRoot: pinned) == nil)

        let linkedFile = pinned.appendingPathComponent(session.rawValue + ".jsonl")
        try FileManager.default.createSymbolicLink(at: linkedFile, withDestinationURL: file)
        #expect(ClaudeTranscriptTitleReader.read(transcriptPath: linkedFile.path, session: session,
                                                  projectsRoot: pinned) == nil)
    }
}
#endif
