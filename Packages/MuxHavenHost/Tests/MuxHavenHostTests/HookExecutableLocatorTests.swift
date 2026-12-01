import Foundation
import Testing
@testable import MuxHavenHost
#if canImport(Darwin)
import Darwin

struct HookExecutableLocatorTests {
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("hook a'b 雪-" + UUID().uuidString)
        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        func file(_ path: String, mode: Int = 0o700) throws -> URL {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("synthetic executable; never run".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            return url
        }
    }

    @Test func bundledHookIsFoundWithoutPATHLookup() throws {
        let fixture = try Fixture()
        let executable = try fixture.file("MuxHaven.app/Contents/MacOS/MuxHavenMac")
        let hook = try fixture.file("MuxHaven.app/Contents/Helpers/muxhaven-hook")
        _ = try fixture.file("MuxHaven.app/Contents/MacOS/muxhaven-hook")
        #expect(HookExecutableLocator.locate(for: executable) == hook)
    }

    @Test func nestedSupportAppUsesItsOwnHookInsteadOfTheDesktopLegacyHook() throws {
        let fixture = try Fixture()
        let support = "MuxHaven.app/Contents/Helpers/MuxHavenHostRuntime.app"
        let executable = try fixture.file(support + "/Contents/MacOS/muxhaven-host")
        let hook = try fixture.file(support + "/Contents/Helpers/muxhaven-hook")
        _ = try fixture.file("MuxHaven.app/Contents/Helpers/muxhaven-hook")
        #expect(HookExecutableLocator.locate(for: executable) == hook)
    }

    @Test func developmentHookIsNextToExecutable() throws {
        let fixture = try Fixture()
        let executable = try fixture.file("release/MuxHavenMac")
        let hook = try fixture.file("release/muxhaven-hook")
        #expect(HookExecutableLocator.locate(for: executable) == hook)
    }

    @Test func missingHookDisablesDiscoveryWithoutSearchingPATH() throws {
        let fixture = try Fixture()
        let executable = try fixture.file("MuxHaven.app/Contents/MacOS/MuxHavenMac")
        _ = try fixture.file("MuxHaven.app/Contents/MacOS/muxhaven-hook")
        #expect(HookExecutableLocator.locate(for: executable) == nil)
        #expect(HookExecutableLocator.locate(for: nil) == nil)
        #expect(HookExecutableLocator.locate(for: URL(string: "https://example.invalid/app")) == nil)
    }

    @Test(arguments: [0o600, 0o777]) func unusableHookIsRejected(mode: Int) throws {
        let fixture = try Fixture()
        let executable = try fixture.file("release/MuxHavenMac")
        _ = try fixture.file("release/muxhaven-hook", mode: mode)
        #expect(HookExecutableLocator.locate(for: executable) == nil)
    }

    @Test func linkedHookOrHelpersDirectoryIsRejected() throws {
        let fixture = try Fixture()
        let executable = try fixture.file("MuxHaven.app/Contents/MacOS/MuxHavenMac")
        let actual = try fixture.file("elsewhere/muxhaven-hook")
        let helpers = executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Helpers")
        try FileManager.default.createSymbolicLink(at: helpers, withDestinationURL: actual.deletingLastPathComponent())
        #expect(HookExecutableLocator.locate(for: executable) == nil)
        try FileManager.default.removeItem(at: helpers)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: helpers.appendingPathComponent("muxhaven-hook"), withDestinationURL: actual)
        #expect(HookExecutableLocator.locate(for: executable) == nil)
    }
}
#endif
