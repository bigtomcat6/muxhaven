import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#endif

/// Read-only repository work is independent of the terminal actors/PTY queues.
/// No cache/watcher runs while clients are not requesting a visible review.
public actor RepositoryService {
    private struct Stamp: Equatable { let device: UInt64; let inode: UInt64 }
    private struct Identity: Equatable {
        let root: String
        let git: String
        let common: String
        let stamps: [Stamp]
    }
    private struct Observation { let snapshot: RepositorySnapshot; let identity: Identity }
    private let worktreeCreations = WorktreeCreationService()
    private var mutationDestinations: Set<String> = []
    private var stopped = false
    private let runner: GitCommandRunner
    private let maximumBodyBytes = 393_216
    public init() { runner = GitCommandRunner() }
    init(runner: GitCommandRunner) { self.runner = runner }

    func prepareForIdleStop() async throws {
        try await worktreeCreations.prepareForIdleStop()
        stopped = true
    }

    public func shutdown() async { stopped = true; await runner.shutdown(); await worktreeCreations.shutdown() }

    public func snapshot(at directory: String) async throws -> RepositorySnapshot {
        try await observe(at: directory, until: .now + .seconds(5)).snapshot
    }

    public func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree {
        guard !stopped, !Task.isCancelled else { throw RepositoryProblem.cancelled }
        return try await worktreeCreations.create(request, operationID: operationID, performControlled: { [weak self] control in
            guard let self else { throw RepositoryProblem.cancelled }
            return try await self.performCreation(request, control: control)
        })
    }

    func cancelWorktreeCreation(_ id: UUID) async { await worktreeCreations.cancelBeforeMutation(id) }

    private func performCreation(_ request: WorktreeCreation, control: WorktreeMutationControl) async throws -> GitWorktree {
        let deadline = ContinuousClock.now + .seconds(60)
        let identity = try await resolve(at: request.sourceDirectory, until: deadline)
        let destination = URL(fileURLWithPath: request.destination).standardizedFileURL
        let requestedParent = destination.deletingLastPathComponent()
        let parent = try physicalDirectory(requestedParent)
        let parentStamp = try directoryStamp(parent.path)
        guard FileManager.default.isWritableFile(atPath: parent.path), !itemExists(destination.path) else { throw RepositoryProblem.invalidRequest }
        let branch = try await command(["check-ref-format", "--branch", request.newBranch], at: identity.root, until: deadline)
        guard branch.exitCode == 0, (try line(branch.stdout)) == request.newBranch else { throw RepositoryProblem.invalidRequest }
        let existing = try await command(["show-ref", "--verify", "--quiet", "refs/heads/" + request.newBranch], at: identity.root, until: deadline)
        guard existing.exitCode == 1 else { throw RepositoryProblem.invalidRequest }
        let base = try await command(["rev-parse", "--verify", "--end-of-options", request.baseCommit + "^{commit}"], at: identity.root, until: deadline)
        // Re-resolve even after a failed verification: a replaced source is a changed identity,
        // not evidence that the requested base was invalid in the original repository.
        guard identity == (try await resolve(at: request.sourceDirectory, until: deadline)),
              try physicalDirectory(requestedParent) == parent,
              try directoryStamp(parent.path) == parentStamp else { throw RepositoryProblem.changed }
        guard base.exitCode == 0 else { throw RepositoryProblem.invalidRequest }
        let oid = try line(base.stdout)
        guard [40,64].contains(oid.utf8.count), oid.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw RepositoryProblem.invalidRequest }
        guard !itemExists(destination.path) else { throw RepositoryProblem.changed }
        try check(deadline)
        let target = parent.appendingPathComponent(destination.lastPathComponent).path
        guard mutationDestinations.insert(target).inserted else { throw RepositoryProblem.busy }
        defer { mutationDestinations.remove(target) }
        // From this point the bounded Host operation owns native checkout. Hooks and filters
        // retain Git's normal behavior. Never remove a branch/path when checkout is ambiguous.
        try control.beginMutation()
        do {
            let result = try await runner.run(directory: URL(fileURLWithPath: identity.root, isDirectory: true),
                arguments: ["--no-pager", "--no-optional-locks", "--literal-pathspecs", "-c", "core.fsmonitor=false", "-C", identity.root,
                    "worktree", "add", "-b", request.newBranch, "--", target, oid],
                timeout: ContinuousClock.now.duration(to: deadline), maximumOutputBytes: 2_097_152)
            guard result.exitCode == 0 else { throw RepositoryProblem.gitFailed(exitCode: result.exitCode) }
            let list = try await worktrees(at: identity.root)
            guard let value = list.first(where: { $0.path == target && $0.branch == request.newBranch && $0.commit == oid && !$0.isBare && !$0.isPrunable }),
                  identity == (try await resolve(at: request.sourceDirectory, until: .now + .seconds(5))) else { throw RepositoryProblem.changed }
            return value
        } catch {
            throw RepositoryProblem.partialCreation(destination: target,
                reason: "Creation did not finish with verified state. Re-list the repository and inspect the destination and branch before another attempt.")
        }
    }
    private func physicalDirectory(_ url: URL) throws -> URL {
        #if canImport(Darwin)
        guard let pointer = realpath(url.path, nil) else { throw RepositoryProblem.changed }
        defer { free(pointer) }
        return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
        #else
        return url.resolvingSymlinksInPath()
        #endif
    }
    private func directoryStamp(_ path: String) throws -> Stamp {
        do {
            let values = try FileManager.default.attributesOfItem(atPath: path)
            guard values[.type] as? FileAttributeType == .typeDirectory,
                  let device = values[.systemNumber] as? NSNumber, let inode = values[.systemFileNumber] as? NSNumber else { throw RepositoryProblem.changed }
            return Stamp(device: device.uint64Value, inode: inode.uint64Value)
        } catch let problem as RepositoryProblem { throw problem }
        catch { throw RepositoryProblem.changed }
    }
    private func itemExists(_ path: String) -> Bool {
        #if canImport(Darwin)
        var value = stat()
        return lstat(path, &value) == 0 || errno != ENOENT
        #else
        return FileManager.default.fileExists(atPath: path)
        #endif
    }

    public func worktrees(at directory: String) async throws -> [GitWorktree] {
        let deadline = ContinuousClock.now + .seconds(5)
        let identity = try await resolve(at: directory, until: deadline)
        let result = try await command(["worktree", "list", "--porcelain", "-z"], at: identity.root, until: deadline)
        guard result.exitCode == 0 else {
            if result.exitCode == 129 { throw RepositoryProblem.unsupported }
            throw RepositoryProblem.gitFailed(exitCode: result.exitCode)
        }
        let list = try GitWorktreeParser.parse(result.stdout)
        guard try JSONEncoder().encode(list).count <= maximumBodyBytes else { throw RepositoryProblem.tooLarge }
        guard identity == (try await resolve(at: directory, until: deadline)) else { throw RepositoryProblem.changed }
        try check(deadline)
        return list
    }

    public func diff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview {
        guard GitStatusParser.isRelativePath(path) else { throw RepositoryProblem.invalidRequest }
        let deadline = ContinuousClock.now + .seconds(5)
        let before = try await observe(at: directory, until: deadline)
        guard let change = before.snapshot.changes.first(where: { $0.path == path }) else { throw RepositoryProblem.changed }
        guard !change.untracked else { throw RepositoryProblem.invalidRequest }
        guard side == .staged ? change.staged : change.unstaged else { throw RepositoryProblem.changed }
        var arguments = ["diff", "--no-ext-diff", "--no-textconv", "--no-color", "--find-renames", "--ignore-submodules=none"]
        if side == .staged { arguments.append("--cached") }
        arguments += ["--", path]
        if let original = change.originalPath { arguments.append(original) }
        let data = try await successful(arguments, at: before.identity.root, until: deadline)
        let after = try await observe(at: directory, until: deadline)
        guard before.identity == after.identity,
              after.snapshot.changes.first(where: { $0.path == path }) == change else { throw RepositoryProblem.changed }
        try check(deadline)
        guard let text = String(data: data, encoding: .utf8) else {
            // A forced-text attribute can make Git print non-UTF-8 content. Do not invent text.
            return GitDiffPreview(text: "", isBinary: true, isTruncated: false)
        }
        let binary = text.split(separator: "\n").contains { $0.hasPrefix("Binary files ") && $0.hasSuffix(" differ") }
        if binary { return GitDiffPreview(text: "", isBinary: true, isTruncated: false) }
        var limited = prefix(text, bytes: 262_144)
        var preview = GitDiffPreview(text: limited, isBinary: false, isTruncated: limited != text)
        // JSON escaping can multiply a bounded UTF-8 preview. Bound the encoded body,
        // independently of the subprocess and the ordinary RPC envelope limits.
        while try JSONEncoder().encode(preview).count > maximumBodyBytes {
            limited = prefix(limited, bytes: limited.utf8.count * 3 / 4)
            preview = GitDiffPreview(text: limited, isBinary: false, isTruncated: true)
        }
        try check(deadline)
        return preview
    }

    private func observe(at directory: String, until deadline: ContinuousClock.Instant) async throws -> Observation {
        let identity = try await resolve(at: directory, until: deadline)
        let data = try await successful(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"],
                                        at: identity.root, until: deadline)
        let changes = try GitStatusParser.parse(data)
        let symbolic = try await command(["symbolic-ref", "--quiet", "--short", "HEAD"], at: identity.root, until: deadline)
        let head: HeadState?
        if symbolic.exitCode == 0 { head = .branch(try line(symbolic.stdout)) }
        else if symbolic.exitCode == 1 {
            let commit = try await command(["rev-parse", "--verify", "--short", "HEAD"], at: identity.root, until: deadline)
            if commit.exitCode == 0 {
                let hash = try line(commit.stdout)
                guard (7...64).contains(hash.count), hash.allSatisfy(\.isHexDigit) else { throw RepositoryProblem.invalidRequest }
                head = .detached(hash)
            } else { throw RepositoryProblem.gitFailed(exitCode: commit.exitCode) }
        } else { throw RepositoryProblem.gitFailed(exitCode: symbolic.exitCode) }
        guard identity == (try await resolve(at: directory, until: deadline)) else { throw RepositoryProblem.changed }
        let snapshot = RepositorySnapshot(worktreeRoot: identity.root, commonDirectory: identity.common,
            gitDirectory: identity.git, head: head, observedAt: Date(), changes: changes)
        guard try JSONEncoder().encode(snapshot).count <= maximumBodyBytes else { throw RepositoryProblem.tooLarge }
        try check(deadline)
        return Observation(snapshot: snapshot, identity: identity)
    }

    private func resolve(at directory: String, until deadline: ContinuousClock.Instant) async throws -> Identity {
        guard directory.hasPrefix("/"), !directory.utf8.contains(0) else { throw RepositoryProblem.invalidRequest }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw RepositoryProblem.notRepository
        }
        let result = try await command(["rev-parse", "--path-format=absolute", "--show-toplevel"], at: directory, until: deadline)
        guard result.exitCode == 0 else {
            let diagnostic = String(decoding: result.stderr, as: UTF8.self)
            if diagnostic.contains("not a git repository") || diagnostic.contains("must be run in a work tree") { throw RepositoryProblem.notRepository }
            throw RepositoryProblem.gitFailed(exitCode: result.exitCode)
        }
        let root = try pathLine(result.stdout)
        let git = try pathLine(await successful(["rev-parse", "--absolute-git-dir"], at: directory, until: deadline))
        let common = try pathLine(await successful(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: directory, until: deadline))
        let stamps = try [root, git, common].map { path -> Stamp in
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  let device = attributes[.systemNumber] as? NSNumber, let inode = attributes[.systemFileNumber] as? NSNumber else {
                throw RepositoryProblem.changed
            }
            return Stamp(device: device.uint64Value, inode: inode.uint64Value)
        }
        return Identity(root: root, git: git, common: common, stamps: stamps)
    }

    private func command(_ arguments: [String], at directory: String, until deadline: ContinuousClock.Instant) async throws -> GitCommandResult {
        try check(deadline)
        // fsmonitor can otherwise execute a configured hook during a supposedly read-only
        // status/diff. These flags are child-local; file-backed config is never rewritten.
        return try await runner.run(directory: URL(fileURLWithPath: directory, isDirectory: true),
            arguments: ["--no-pager", "--no-optional-locks", "--literal-pathspecs", "-c", "core.fsmonitor=false", "-C", directory] + arguments,
            timeout: min(ContinuousClock.now.duration(to: deadline), .seconds(5)), maximumOutputBytes: 2_097_152)
    }
    private func successful(_ arguments: [String], at directory: String, until deadline: ContinuousClock.Instant) async throws -> Data {
        let result = try await command(arguments, at: directory, until: deadline)
        guard result.exitCode == 0 else { throw RepositoryProblem.gitFailed(exitCode: result.exitCode) }
        return result.stdout
    }
    private func line(_ data: Data) throws -> String {
        guard data.last == 10, let text = String(data: data.dropLast(), encoding: .utf8), !text.isEmpty, !text.utf8.contains(0) else {
            throw RepositoryProblem.unsupportedPath
        }
        return text
    }
    private func pathLine(_ data: Data) throws -> String {
        let text = try line(data)
        guard text.hasPrefix("/") else { throw RepositoryProblem.unsupportedPath }
        return text
    }
    private func prefix(_ text: String, bytes: Int) -> String {
        var data = Data(text.utf8.prefix(bytes))
        while let last = data.last {
            if let result = String(data: data, encoding: .utf8) { return result }
            _ = last; data.removeLast()
        }
        return ""
    }
    private func check(_ deadline: ContinuousClock.Instant) throws {
        if stopped || Task.isCancelled { throw RepositoryProblem.cancelled }
        guard ContinuousClock.now < deadline else { throw RepositoryProblem.timedOut }
    }
}
