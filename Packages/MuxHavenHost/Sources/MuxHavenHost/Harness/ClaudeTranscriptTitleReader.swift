import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Bounded, off-queue transcript fallback for `/resume` inside Claude's TUI.
///
/// It runs only after a verified SessionStart with `source == "resume"` and no
/// saved same-session title. The caller validates the configured projects root;
/// this reader additionally refuses symlinks, traversal, non-regular files and
/// oversized or slow reads. It never logs path or content.
enum ClaudeTranscriptTitleReader {
    static let maximumBytes = 1_048_576
    static let maximumLines = 4_096
    static let maximumChunkBytes = 65_536

    static func read(transcriptPath: String, session: HarnessSessionID,
                     projectsRoot: URL, deadline: ContinuousClock.Instant = .now + .seconds(2)) -> String? {
        guard projectsRoot.isFileURL, projectsRoot.path.hasPrefix("/"),
              !projectsRoot.path.utf8.contains(0),
              let rawFile = ClaudeManagedEventParser.canonicalTranscriptPath(transcriptPath, session: session)
        else { return nil }
        let rawRoot = URL(fileURLWithPath: projectsRoot.path).standardizedFileURL
        // Pin the configured root as one directory descriptor. The root itself
        // may be a symlink (documented dotfile layouts); every component below
        // it is opened relative to that descriptor with O_NOFOLLOW.
        let rootFD = open(rawRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { return nil }
        var directoryFD = rootFD
        defer {
            if directoryFD != rootFD { close(directoryFD) }
            close(rootFD)
        }
        var roots = [rawRoot.path]
        #if canImport(Darwin)
        // The resolved spelling must name the directory that was actually
        // opened, not a symlink target looked up separately before open().
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let resolved = path.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let base = buffer.baseAddress, fcntl(rootFD, F_GETPATH, base) == 0 else { return nil }
            return String(validatingCString: base)
        }
        if let resolved { roots.append(resolved) }
        #endif
        guard let matchedRoot = roots.first(where: { rawFile.hasPrefix($0 + "/") }) else { return nil }
        let components = rawFile.dropFirst(matchedRoot.count + 1).split(separator: "/")
        guard let last = components.last else { return nil }
        for component in components.dropLast() {
            let next = openat(directoryFD, String(component),
                              O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return nil }
            var info = stat()
            guard fstat(next, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                close(next)
                return nil
            }
            if directoryFD != rootFD { close(directoryFD) }
            directoryFD = next
        }
        let fileFD = openat(directoryFD, String(last),
                            O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fileFD >= 0 else { return nil }
        var fileInfo = stat()
        guard fstat(fileFD, &fileInfo) == 0, fileInfo.st_mode & S_IFMT == S_IFREG,
              fileInfo.st_uid == geteuid(), fileInfo.st_size >= 0,
              fileInfo.st_size <= Int64(maximumBytes) else {
            close(fileFD)
            return nil
        }
        defer { close(fileFD) }

        var remaining = maximumBytes
        var lineCount = 0
        var buffer = [UInt8](repeating: 0, count: maximumChunkBytes)
        var line = Data()
        while remaining > 0 {
            if ContinuousClock.now >= deadline { return nil }
            let count = readChunk(fileFD, &buffer, min(buffer.count, remaining))
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                return nil
            }
            if count == 0 { break }
            remaining -= count
            for byte in buffer.prefix(count) {
                if byte == 0x0A {
                    lineCount += 1
                    if let title = title(from: line, session: session) { return title }
                    if lineCount >= maximumLines { return nil }
                    line.removeAll(keepingCapacity: true)
                } else {
                    line.append(byte)
                }
            }
        }
        if let title = title(from: line, session: session) { return title }
        return nil
    }

    private static func readChunk(_ fd: Int32, _ buffer: inout [UInt8], _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.read(fd, &buffer, count)
        #else
        Glibc.read(fd, &buffer, count)
        #endif
    }

    private static func title(from line: Data, session: HarnessSessionID) -> String? {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let lineSession = object["sessionId"] as? String,
              lineSession == session.rawValue,
              object["type"] as? String == "user",
              object["isMeta"] as? Bool != true,
              let message = object["message"] as? [String: Any],
              message["role"] as? String == "user" else { return nil }
        let text: String?
        if let content = message["content"] as? String {
            text = content
        } else if let blocks = message["content"] as? [[String: Any]] {
            guard !blocks.isEmpty, blocks.allSatisfy({ $0["type"] as? String == "text" }) else { return nil }
            text = blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        } else {
            text = nil
        }
        guard let text else { return nil }
        let title = ClaudeManagedEventParser.normalizedTitle(text)
        return title.isEmpty ? nil : title
    }
}
