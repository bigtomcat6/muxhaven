import CSQLite
import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#endif

/// Reads identity columns only, in one snapshot of OpenCode's native database.
/// The connection is local to this synchronous call; it never creates or migrates storage.
enum OpenCodeRecoveryMetadata {
    /// The verified root and the directory stored on the first ancestry row, exactly as OpenCode recorded it.
    struct Root: Equatable, Sendable {
        let sessionID: HarnessSessionID
        let directory: String
    }

    static func root(for session: HarnessSessionID, databasePath: String, profile: OpenCodeLaunchProfile = .v1) throws -> Root {
        guard databasePath.hasPrefix("/"), !databasePath.utf8.contains(0), databasePath.utf8.count <= 8192 else {
            throw failure(.historyUnavailable)
        }
        let databasePath = try safeDatabasePath(databasePath)
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil)
        defer { if let database { sqlite3_close(database) } }
        guard opened == SQLITE_OK, let database else { throw failure(.historyUnavailable) }
        sqlite3_busy_timeout(database, 200)
        var deadline = ContinuousClock.now + .seconds(2)
        return try withUnsafeMutablePointer(to: &deadline) { deadlinePointer in
            sqlite3_progress_handler(database, 1000, { pointer in
                guard let pointer else { return 1 }
                let deadline = pointer.assumingMemoryBound(to: ContinuousClock.Instant.self).pointee
                return Task.isCancelled || ContinuousClock.now >= deadline ? 1 : 0
            }, deadlinePointer)
            defer { sqlite3_progress_handler(database, 0, nil, nil) }
            guard sqlite3_exec(database, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw failure(.historyUnavailable) }
            // Closing the read-only transaction is best-effort; close also releases its snapshot.
            defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }
            var statement: OpaquePointer?
            // Only these two fixed identity schemas are permitted; never inspect transcripts.
            let sql = profile == .v1 ? "SELECT id, parent_id, project_id, directory FROM session WHERE id = ? LIMIT 2"
                : "SELECT id, parent_id, project_id, directory FROM session_v2 WHERE id = ? LIMIT 2"
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw failure(.invalidMetadata)
            }
            defer { sqlite3_finalize(statement) }
            var current = session.rawValue, seen: Set<String> = [], project: String?, recordedDirectory: String?
            for _ in 0..<32 {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadlinePointer.pointee else { throw failure(.historyTimedOut) }
                guard validID(current) else { throw failure(.invalidMetadata) }
                guard seen.insert(current).inserted else { throw failure(.invalidAncestry) }
                sqlite3_reset(statement)
                let bound = current.withCString {
                    sqlite3_bind_text(statement, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                guard bound == SQLITE_OK else { throw failure(.historyUnavailable) }
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { throw failure(seen.count == 1 ? .conversationMissing : .parentMissing) }
                guard result == SQLITE_ROW else {
                    try Task.checkCancellation()
                    throw failure(ContinuousClock.now >= deadlinePointer.pointee ? .historyTimedOut : .historyUnavailable)
                }
                guard try text(statement, 0, limit: 256) == current else { throw failure(.invalidMetadata) }
                let rowProject = try text(statement, 2, limit: 256)
                let rowDirectory = try text(statement, 3, limit: 8192)
                guard rowDirectory.hasPrefix("/") else { throw failure(.invalidMetadata) }
                if let firstDirectory = recordedDirectory {
                    guard sameDirectory(rowDirectory, firstDirectory) else { throw failure(.directoryMismatch) }
                } else {
                    recordedDirectory = rowDirectory
                }
                guard project == nil || project == rowProject else { throw failure(.invalidAncestry) }
                project = rowProject
                let parent = sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : try text(statement, 1, limit: 256)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(.invalidMetadata) }
                guard let parent else {
                    guard let recordedDirectory else { throw failure(.invalidMetadata) }
                    return Root(sessionID: HarnessSessionID(current), directory: recordedDirectory)
                }
                current = parent
            }
            throw failure(.invalidAncestry)
        }
    }

    private static func safeDatabasePath(_ path: String) throws -> String {
        #if canImport(Darwin)
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var prefix = ""
        for component in url.pathComponents {
            prefix = (prefix as NSString).appendingPathComponent(component)
            var info = stat()
            guard lstat(prefix, &info) == 0 else { throw failure(.historyUnavailable) }
            if info.st_mode & S_IFMT == S_IFLNK {
                guard info.st_uid == 0, prefix == "/var" || prefix == "/tmp" else { throw failure(.historyUnavailable) }
            }
        }
        // Foundation may render /private/var back as /var. SQLite NOFOLLOW needs
        // the actual POSIX path, so use realpath after rejecting all user links.
        guard let canonicalPath = realpath(url.path, nil) else { throw failure(.historyUnavailable) }
        defer { free(canonicalPath) }
        let resolved = String(cString: canonicalPath)
        var info = stat()
        guard lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid() || info.st_uid == 0 else { throw failure(.historyUnavailable) }
        return resolved
        #else
        return path
        #endif
    }

    private static func text(_ statement: OpaquePointer, _ index: Int32, limit: Int) throws -> String {
        let count = Int(sqlite3_column_bytes(statement, index))
        guard sqlite3_column_type(statement, index) == SQLITE_TEXT, (1...limit).contains(count),
              let bytes = sqlite3_column_text(statement, index),
              let value = String(data: Data(bytes: bytes, count: count), encoding: .utf8),
              !value.utf8.contains(0) else { throw failure(.invalidMetadata) }
        return value
    }

    private static func validID(_ value: String) -> Bool {
        value.hasPrefix("ses") && value.utf8.count <= 256 && validHarnessID(value)
    }

    static func sameDirectory(_ lhs: String, _ rhs: String) -> Bool {
        canonical(lhs) == canonical(rhs)
    }

    private static func canonical(_ path: String) -> URL {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func failure(_ issue: OpenCodeRecoveryIssue) -> TerminalHostError { .launchFailed(issue.rawValue) }
}
