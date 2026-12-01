import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#endif

public struct OpenCodeRuntime: Equatable, Sendable, Codable {
    public let executable: URL
    public let version: String?
    public let profile: OpenCodeLaunchProfile?
    package var identity: OpenCodeExecutableIdentity? = nil

    public func validateExecutable() throws {
        guard let identity, try OpenCodeExecutableIdentity.capture(executable) == identity else { throw OpenCodeVersionProbe.Failure.invalidExecutable }
    }

    public static func classify(executable: URL, versionOutput: String) -> Self {
        let answer = versionOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard versionOutput.utf8.count <= 16_384,
              let match = answer.wholeMatch(of: /(?:opencode v?)?([0-9]+\.[0-9]+\.[0-9]+)/) else {
            return Self(executable: executable, version: nil, profile: nil)
        }
        let version = String(match.1)
        let profile: OpenCodeLaunchProfile?
        if OpenCodeLaunchProfile.v2_1_4.accepts(version) {
            profile = .v2_1_4
        } else {
            profile = version.hasPrefix("1.") ? .v1 : nil
        }
        return Self(executable: executable, version: version, profile: profile)
    }
}

/// Retained from the successful version probe through the final exec boundary.
package struct OpenCodeExecutableIdentity: Equatable, Sendable, Codable {
    let device: Int32
    let inode: UInt64
    let owner: UInt32
    let mode: UInt16
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    static func capture(_ executable: URL) throws -> Self {
        #if canImport(Darwin)
        var value = stat()
        guard executable.isFileURL, executable.path.hasPrefix("/"), !executable.path.utf8.contains(0),
              stat(executable.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG, access(executable.path, X_OK) == 0 else {
            throw OpenCodeVersionProbe.Failure.invalidExecutable
        }
        return Self(device: value.st_dev, inode: value.st_ino, owner: value.st_uid, mode: value.st_mode,
            size: value.st_size, modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanoseconds: value.st_mtimespec.tv_nsec,
            changedSeconds: value.st_ctimespec.tv_sec, changedNanoseconds: value.st_ctimespec.tv_nsec)
        #else
        throw OpenCodeVersionProbe.Failure.unsupportedPlatform
        #endif
    }
}
