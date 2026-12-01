#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost

/// Stand-in for the real Host while it is being built. It runs no processes: it replays
/// scripted output, echoes typed input and reports nothing it did not invent. The UI labels
/// it as a demo so its sessions are never mistaken for real ones.
actor DemoTerminalHost: TerminalHost {
    private struct Entry {
        var session: TerminalSession
        var transcript: [UInt8] = []
        var mirror = PlainTextMirror()
        var pendingInput: [UInt8] = []
        var escapeState = EscapeState.none
        var ticker: [String] = []
        var tickIndex = 0
        var columns = 80
        var rows = 24
    }

    private enum EscapeState { case none, escape, csi }

    private static let transcriptLimit = 64 * 1024
    private var entries: [TerminalSessionID: Entry] = [:]
    private var attachments: [UUID: (terminal: TerminalSessionID, continuation: AsyncStream<PresentationUpdate>.Continuation)] = [:]
    private var catalogueWatchers: [UUID: AsyncStream<[TerminalSession]>.Continuation] = [:]
    private var ticking: Task<Void, Never>?

    init(seedDirectory: URL) {
        entries = Self.seed(around: seedDirectory)
    }

    // MARK: TerminalHost

    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        guard (2...512).contains(spec.columns), (2...256).contains(spec.rows) else { throw TerminalHostError.invalidSize }
        guard entries.values.filter({ $0.session.process.isLive }).count < 32 else { throw TerminalHostError.tooManyTerminals }
        guard FileManager.default.isExecutableFile(atPath: spec.executable) else {
            throw TerminalHostError.launchFailed(spec.executable)
        }
        // A harness from the launch panel is named but never started.
        let session = TerminalSession(
            title: spec.startup?.harness.displayName ?? spec.title, workingDirectory: spec.workingDirectory,
            harness: spec.startup?.harness ?? spec.harness, process: .running, openCodeConfiguration: spec.openCodeConfiguration
        )
        var entry = Entry(session: session, columns: spec.columns, rows: spec.rows)
        Self.write(&entry, Self.style("MuxHaven demo host — this shell does not run commands.", sgr: "2") + "\r\n")
        Self.write(&entry, Self.prompt(for: spec.workingDirectory))
        entries[session.id] = entry
        publishCatalogue()
        return session
    }

    func sessions() async -> [TerminalSession] {
        entries.values.map(\.session).sorted { $0.createdAt < $1.createdAt }
    }

    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        guard let entry = entries[id] else { throw TerminalHostError.unknownTerminal }
        startTicking()
        let (stream, continuation) = AsyncStream.makeStream(of: PresentationUpdate.self, bufferingPolicy: .bufferingNewest(64))
        let attachmentID = UUID()
        attachments[attachmentID] = (id, continuation)
        continuation.yield(.bytes(Array("\u{1B}[0m\u{1B}[H\u{1B}[2J\u{1B}[3J".utf8) + entry.transcript))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.dropAttachment(attachmentID) }
        }
        return TerminalAttachment(id: attachmentID, terminalID: id, updates: stream)
    }

    func detach(_ attachmentID: UUID) async {
        attachments.removeValue(forKey: attachmentID)?.continuation.finish()
    }

    /// Demo programs never enable focus reporting, so there is nothing to report.
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}

    /// The demo replays styled text only; the client's own default colors apply.
    func setAppearance(_ appearance: TerminalAppearance) async {}

    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        guard var entry = entries[id] else { throw TerminalHostError.unknownTerminal }
        guard entry.session.process == .running else { throw TerminalHostError.notRunning }
        var output: [UInt8] = []
        var submitted: String?
        for byte in bytes {
            switch (entry.escapeState, byte) {
            case (.none, 0x1B): entry.escapeState = .escape
            case (.escape, UInt8(ascii: "[")): entry.escapeState = .csi
            case (.escape, _): entry.escapeState = .none
            case (.csi, 0x40...0x7E): entry.escapeState = .none
            case (.csi, _): break
            case (.none, 0x0D):
                submitted = String(decoding: entry.pendingInput, as: UTF8.self)
                entry.pendingInput.removeAll()
            case (.none, 0x7F):
                if !entry.pendingInput.isEmpty {
                    while let last = entry.pendingInput.popLast(), last & 0xC0 == 0x80 {}
                    output += [0x08, 0x20, 0x08]
                }
            case (.none, 0x20...):
                entry.pendingInput.append(byte)
                output.append(byte)
            default: break
            }
            if let line = submitted {
                submitted = nil
                output += Array("\r\n".utf8)
                if line.trimmingCharacters(in: .whitespaces) == "exit" {
                    Self.write(&entry, output)
                    entries[id] = entry
                    deliver(output, to: id)
                    finish(id, code: 0)
                    return
                }
                if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    output += Array(Self.style("demo: “\(line)” was not run", sgr: "33").utf8) + Array("\r\n".utf8)
                }
                output += Array(Self.prompt(for: entry.session.workingDirectory).utf8)
            }
        }
        Self.write(&entry, output)
        entry.session.lastActivityAt = Date()
        entries[id] = entry
        deliver(output, to: id)
        publishCatalogue()
    }

    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        guard entries[id] != nil else { throw TerminalHostError.unknownTerminal }
        guard (2...512).contains(columns), (2...256).contains(rows) else { throw TerminalHostError.invalidSize }
        entries[id]?.columns = columns
        entries[id]?.rows = rows
    }

    func terminate(_ id: TerminalSessionID) async throws {
        guard let entry = entries[id] else { throw TerminalHostError.unknownTerminal }
        guard entry.session.process.isLive else { return }
        entries[id]?.session.process = .terminating
        publish(.process(.terminating), to: id)
        publishCatalogue()
        try? await Task.sleep(for: .milliseconds(300))
        finish(id, code: nil)
    }

    func forget(_ id: TerminalSessionID) async throws {
        guard let entry = entries[id] else { throw TerminalHostError.unknownTerminal }
        guard !entry.session.process.isLive else { throw TerminalHostError.stillRunning }
        entries.removeValue(forKey: id)
        for (attachmentID, attachment) in attachments where attachment.terminal == id {
            attachments.removeValue(forKey: attachmentID)?.continuation.finish()
        }
        publishCatalogue()
    }

    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        guard let entry = entries[id] else { throw TerminalHostError.unknownTerminal }
        let count = min(max(lines, 1), 10)
        return Array(entry.mirror.nonEmptyLines.suffix(count))
    }

    func sessionUpdates() async -> AsyncStream<[TerminalSession]> {
        startTicking()
        let (stream, continuation) = AsyncStream.makeStream(of: [TerminalSession].self, bufferingPolicy: .bufferingNewest(1))
        let watcherID = UUID()
        catalogueWatchers[watcherID] = continuation
        continuation.yield(await sessions())
        continuation.onTermination = { [weak self] _ in
            Task { await self?.dropWatcher(watcherID) }
        }
        return stream
    }

    // MARK: Internals

    private func dropAttachment(_ id: UUID) { attachments.removeValue(forKey: id) }
    private func dropWatcher(_ id: UUID) { catalogueWatchers.removeValue(forKey: id) }

    private func finish(_ id: TerminalSessionID, code: Int32?) {
        guard entries[id] != nil else { return }
        entries[id]?.session.process = .exited(code: code)
        publish(.process(.exited(code: code)), to: id)
        publishCatalogue()
    }

    private func deliver(_ bytes: [UInt8], to id: TerminalSessionID) {
        guard !bytes.isEmpty else { return }
        publish(.bytes(bytes), to: id)
    }

    private func publish(_ update: PresentationUpdate, to id: TerminalSessionID) {
        for attachment in attachments.values where attachment.terminal == id {
            attachment.continuation.yield(update)
        }
    }

    private func publishCatalogue() {
        let snapshot = entries.values.map(\.session).sorted { $0.createdAt < $1.createdAt }
        for watcher in catalogueWatchers.values { watcher.yield(snapshot) }
    }

    private func startTicking() {
        guard ticking == nil else { return }
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await self?.tick()
            }
        }
    }

    private func tick() {
        var changed = false
        for (id, var entry) in entries where entry.session.process == .running && !entry.ticker.isEmpty {
            let line = entry.ticker[entry.tickIndex % entry.ticker.count] + "\r\n"
            entry.tickIndex += 1
            Self.write(&entry, line)
            entry.session.lastActivityAt = Date()
            entries[id] = entry
            deliver(Array(line.utf8), to: id)
            changed = true
        }
        if changed { publishCatalogue() }
    }

    private static func write(_ entry: inout Entry, _ text: String) {
        write(&entry, Array(text.utf8))
    }

    private static func write(_ entry: inout Entry, _ bytes: [UInt8]) {
        entry.transcript += bytes
        if entry.transcript.count > transcriptLimit {
            entry.transcript.removeFirst(entry.transcript.count - transcriptLimit)
        }
        entry.mirror.consume(bytes)
    }

    private static func style(_ text: String, sgr: String) -> String {
        "\u{1B}[\(sgr)m\(text)\u{1B}[0m"
    }

    private static func prompt(for directory: String) -> String {
        let name = URL(fileURLWithPath: directory).lastPathComponent
        return style("➜", sgr: "32") + " " + style(name.isEmpty ? "/" : name, sgr: "36") + " $ "
    }

    private static func seed(around directory: URL) -> [TerminalSessionID: Entry] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let scratch = FileManager.default.temporaryDirectory
        let start = Date().addingTimeInterval(-900)
        func make(_ title: String, _ harness: HarnessKind, _ dir: URL, minutesAgo: Double,
                  process: TerminalProcessState, activity: HarnessActivity? = nil,
                  script: [String], ticker: [String] = []) -> Entry {
            let created = start.addingTimeInterval(900 - minutesAgo * 60)
            var entry = Entry(session: TerminalSession(
                title: title, workingDirectory: dir.path, harness: harness,
                activity: activity, process: process, createdAt: created, lastActivityAt: created
            ))
            for line in script { write(&entry, line + "\r\n") }
            if harness == .shell, process == .running { write(&entry, prompt(for: dir.path)) }
            entry.ticker = ticker
            return entry
        }
        // Invented demo status, shaped like what each harness can actually report.
        func activity(_ harness: HarnessKind, _ capabilities: AdapterCapabilities, _ agent: AgentStatus,
                      minutesAgo: Double, attention: String? = nil, ended: Bool = false) -> HarnessActivity {
            HarnessActivity(harness: harness, capabilities: capabilities, status: TerminalStatus(
                agent: agent, monitoring: .pushOnly, attention: attention,
                since: start.addingTimeInterval(900 - minutesAgo * 60)
            ), ended: ended)
        }
        let entries = [
            make("Claude Code", .claudeCode, directory, minutesAgo: 14, process: .running,
                 activity: activity(.claudeCode, [.started, .inputRequested, .succeeded, .sessionBinding],
                                    .waitingForInput, minutesAgo: 2, attention: "Wants to run: swift test"), script: [
                style("● ", sgr: "35") + "I'll add the grouping tests first.",
                "  ⎿ Updated Tests/SessionGroupingTests.swift",
                style("● ", sgr: "35") + "Running swift test…",
            ], ticker: [
                style("● ", sgr: "35") + "Checking assignment precedence…",
                "  ⎿ 28 tests passed",
                style("● ", sgr: "35") + "Reviewing the ordering rules…",
            ]),
            make("zsh", .shell, directory, minutesAgo: 12, process: .running, script: [
                prompt(for: directory.path) + "git status --short",
                style(" M", sgr: "31") + " Package.swift",
                style("??", sgr: "31") + " Apps/MuxHavenMac/Views/",
            ]),
            make("OpenCode", .opencode, home, minutesAgo: 30, process: .exited(code: 0),
                 activity: activity(.opencode, [.started, .inputRequested, .inputProvided, .succeeded, .failed,
                                                .cancelled, .liveMonitoring], .completed, minutesAgo: 25, ended: true), script: [
                "opencode: session finished",
            ]),
            make("Codex", .codexCLI, home, minutesAgo: 6, process: .running,
                 activity: activity(.codexCLI, [.succeeded, .sessionBinding], .idle, minutesAgo: 6), script: [
                "› rewrite the README introduction",
                "  thinking…",
            ], ticker: ["  editing README.md…", "  thinking…"]),
            make("zsh", .shell, scratch, minutesAgo: 3, process: .running, script: []),
        ]
        return Dictionary(uniqueKeysWithValues: entries.map { ($0.session.id, $0) })
    }
}

/// Plain-text copy of what was written, for previews: escape sequences dropped, lines bounded.
struct PlainTextMirror {
    private(set) var lines: [String] = []
    private var current: [UInt8] = []
    private var inEscape = false
    private var inCSI = false

    var nonEmptyLines: [String] {
        let tail = String(decoding: current, as: UTF8.self)
        return (lines + [tail]).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    mutating func consume(_ bytes: [UInt8]) {
        for byte in bytes {
            if inCSI { if (0x40...0x7E).contains(byte) { inCSI = false }; continue }
            if inEscape { inEscape = false; if byte == UInt8(ascii: "[") { inCSI = true }; continue }
            switch byte {
            case 0x1B: inEscape = true
            case 0x0A:
                lines.append(String(decoding: current, as: UTF8.self))
                current.removeAll()
                if lines.count > 200 { lines.removeFirst(lines.count - 200) }
            case 0x08:
                while let last = current.popLast(), last & 0xC0 == 0x80 {}
            case 0x0D: break
            case 0x20...: current.append(byte)
            default: break
            }
        }
    }
}
#endif
