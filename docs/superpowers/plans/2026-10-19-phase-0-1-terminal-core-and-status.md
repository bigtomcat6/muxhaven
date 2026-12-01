# Phase 0–1: Terminal Core and Harness Status Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Reconcile the operational documents, then deliver two independent, tested tracks: harness status adapters (Track A) and an in-process Host terminal core with a Mac client that passes G1-R (Track B).

**Architecture:** `MuxHavenHost` owns each PTY through SwiftTerm's `LocalProcess` and a headless SwiftTerm `Terminal` as the only parser. A per-attachment `PresentationEncoder` turns canonical state into a generated VT stream that a display-only SwiftTerm `TerminalView` in the app renders. Harness signals arrive through per-launch hooks (via a private Unix socket) or OpenCode's SSE stream and are reduced by a pure Core tracker.

**Tech Stack:** Swift 6 language mode, SwiftPM tools 6.2, swift-testing, Foundation/Darwin, SwiftTerm `37cc25eeb8f3a06a86b2f13179d3c570d61cf478` (MIT), SwiftUI/AppKit in the app only.

**Spec:** [Phased delivery and G1 revision](../specs/2026-10-19-phased-delivery-design.md) and, for Tasks 3, 10, 12a and 12, the [UI information architecture](../specs/2026-10-20-ui-information-architecture-design.md). Read with [AGENTS.md](../../../AGENTS.md) and the [lifecycle design](../specs/2026-10-16-local-host-lifecycle-design.md).

**Status:** Approved 2026-10-20; revised the same day for the UI design and again after the first executor run (Task 10b). Work is split between the design agent (UI) and an executor agent (everything else); the [executor handoff](../handoffs/2026-10-20-executor-handoff.md) records what is done and what differs from this text.

## Global Constraints

- Swift 6 language mode; root manifest `// swift-tools-version: 6.2`; macOS 14+; Linux CI image `swift:6.2`.
- Single new dependency: `https://github.com/migueldeicaza/SwiftTerm.git` at revision `37cc25eeb8f3a06a86b2f13179d3c570d61cf478`.
- `MuxHavenCore` imports Foundation only. `MuxHavenHost` never imports SwiftUI and never uses SwiftTerm view types (`TerminalView`, `LocalProcessTerminalView`). UI code lives in `Apps/MuxHavenMac`.
- Limits: 2–512 columns, 2–256 rows, default 80 × 24, 2,000 scrollback lines, 4 MiB (4,194,304 bytes) OSC payload, 32 live terminals, 100 retained ended records, 64 MiB (67,108,864 bytes) per-terminal budget, 65,536-byte ingress messages, 250 ms hook timeout, 200-character attention text.
- Clients never receive raw PTY bytes. The presentation encoder never emits queries (DSR, DA, DECRQM, OSC with `?`).
- Status changes only through harness signals; attention hints never set a status; silence, exit codes and disconnection never mean success.
- Never write to `~/.claude`, `~/.codex`, `~/.config/opencode` or shell startup files. Generated files live only in the private runtime directory (0700); files 0600; socket 0600.
- Environment variable names: `MUXHAVEN_TERMINAL_ID`, `MUXHAVEN_STATUS_SOCKET`.
- No terminal content, prompts, tokens or user paths in logs, fixtures or reports. Code, comments and documents in English.
- Run `swift build` and `swift test` after every Swift change; `swift build --product MuxHavenMac` after UI changes. Darwin-only tests are wrapped in `#if canImport(Darwin)`.
- Commit only on a feature branch and only once the user authorizes execution; never push without being asked.

## Review Focus

1. A harness payload with an unknown event or newer schema must yield no signal, never a wrong one → `unknownPayloadYieldsNoSignal` in Tasks 5, 6 and 7.
2. Attention text and titles containing escape, bidi or zero-width characters, or very long text, must be sanitized and capped → `attentionTextIsSanitized` in Task 1a, applied by Task 3 (`attentionIsStoredSanitized`) and Task 12 (titles).
3. A hidden or minimized session view reporting a zero or tiny size must not resize the PTY → `resizeRejectsZero` in Task 10 and the size guard in Task 12.
4. A hook invoked while MuxHaven is not running, or with a stale socket path, must return quickly and leave the harness unaffected → `clientFailsFastWhenSocketMissing` in Task 4.
5. An output flood (`yes`, a large `cat`) must keep the Host draining and the stream bounded → `floodIsCoalesced` in Task 9 and `oversizedOscIsDroppedAndParserRecovers` in Task 8.

## Order

Task 1, then Task 1a (a small Core helper both tracks use). Track A (Tasks 2–7) and Track B (Tasks 8–13) are independent and can run in separate sessions or worktrees. Within Track A: 2 → 3 → 4 → 5, 6, 7. Within Track B: 8 → 9 → 10 → 11 → 12 → 13; Task 12a depends only on Core and may run any time before Task 12. Track A integration into the UI is Phase 2 and has its own plan.

## File map

| Path | Responsibility | Task |
| --- | --- | --- |
| `README.md`, `AGENTS.md`, October 16 spec/plan headers | Reconciled roadmap, prerequisites, amendment notes | 1 |
| `docs/superpowers/reports/<date>-harness-surfaces.md` | Verified harness launch mechanisms and scenario tables | 2 |
| `Packages/MuxHavenHost/Tests/MuxHavenHostTests/Fixtures/HarnessFixtures.swift` | Hand-authored synthetic harness payloads | 2 |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/HarnessSignal.swift` | Signal, source and monitoring types | 3 |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalStatusTracker.swift` | Per-terminal status reducer | 3 |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/AttentionText.swift` | Untrusted text sanitizer | 1a |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/StatusIngressMessage.swift` | Ingress message and environment names | 4 |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/StatusIngress/*.swift` | Runtime directory, socket server, client | 4 |
| `Apps/MuxHavenHook/main.swift` | `muxhaven-hook` executable | 4 |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/*.swift` | Adapter protocol, three adapters, SSE decoder, OpenCode monitor | 5–7 |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalLimits.swift` | Limits and size validation | 8 |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/Terminal/CanonicalScreen.swift` | SwiftTerm `Terminal` wrapper, replies and events | 8 |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/Presentation/*.swift` | Presentation encoder and VT writer | 9 |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalProcessState.swift` | Process lifecycle value | 10 |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/Terminal/HostedTerminal.swift`, `TerminalLaunchSpec.swift` | PTY + canonical screen per terminal | 10 |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/TerminalHost.swift`, `LocalTerminalHost.swift` | Host API and in-process implementation | 10 |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/SessionRegistry.swift` and its tests | Deleted; assertions ported to Task 10 | 10 |
| `Packages/MuxHavenHost/Tests/MuxHavenHostTests/Support/ReplicaTerminal.swift` | Test-only convergence oracle | 9 |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/Grouping/RepositoryResolver.swift` | Git repository and branch resolution by file reads | 12a |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/Grouping/SessionGrouping.swift` | Group keys, creation-time assignment, ordering | 12a |
| `Apps/MuxHavenMac/*.swift`, `Apps/MuxHavenMac/Views/*.swift` | App model, presentation store, Home, session page, attachment view, quit handling | 12 |
| `docs/superpowers/reports/<date>-g1r-acceptance.md` | G1-R evidence and outcome | 13 |

`<date>` is the execution date in `YYYY-MM-DD` form.

---

### Task 1: Reconcile operational documents (Phase 0)

**Prerequisite:** the user has approved the spec's decisions 1–5.

**Files:**
- Modify: `docs/superpowers/specs/2026-10-19-phased-delivery-design.md` (Status line)
- Modify: `docs/superpowers/specs/2026-10-16-local-host-lifecycle-design.md`, `docs/superpowers/plans/2026-10-16-host-compatibility-validation.md`, `docs/superpowers/specs/2026-10-16-g1-recovery-proposal.md` (header lines only)
- Modify: `README.md`, `AGENTS.md`

- [ ] **Step 1:** Set the new spec's Status to `Approved <date> by the user`, listing any decision the user changed.
- [ ] **Step 2:** Add one header line to each October 16 document. Lifecycle design: `**Amended by:** [Phased delivery and G1 revision](2026-10-19-phased-delivery-design.md) — §8 presentation contract and budget, §12 G1 criteria and gate order.` Validation plan: `**Superseded in part:** Task 1 by G1-R (Phase 1B); Tasks 2–4 deferred to Phase 3 and re-planned against the product Host.` Recovery proposal: `**Closed <date>:** superseded by the phased delivery revision; libvterm track archived.` Change no other text.
- [ ] **Step 3:** README: replace the Status paragraph with the Phase 1 state; replace "Product scope" with V0.x (in-process previews), V1.0 (background Host, project-grouped sessions, shell/TUI, verified OpenCode, Claude Code and Codex status), V1.x (dual-Mac SSH), V2 (iPhone/iPad/browser); prerequisites `Swift 6.2+ (Xcode 26+)`; replace the "Do not ship speculative dependencies" rule with `SwiftTerm (pinned revision) is the canonical emulator; add other dependencies only through a design decision.`; add the rule `Clients never consume raw PTY output; they render Host-generated presentation data.`
- [ ] **Step 4:** AGENTS.md: replace the first product invariant with the same roadmap; add the raw-PTY-output invariant; change "Swift 6 language mode" to "Swift 6 language mode, SwiftPM tools 6.2".
- [ ] **Step 5:** Verify: `grep -n "2\.x\|6\.0+" README.md AGENTS.md` prints no roadmap or prerequisite line that contradicts the spec.
- [ ] **Step 6:** Commit on branch `docs/phased-delivery`: `git add docs README.md AGENTS.md && git commit -m "docs: adopt phased delivery and G1 revision"`.

### Task 1a: Shared text sanitizer (Core) — done 2026-10-20

Used by both tracks (Task 3 for attention text, Task 12 for titles), so it lands before either starts.

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/AttentionText.swift`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/AttentionTextTests.swift`

**Interfaces:**
- Produces: `public enum AttentionText { public static let maximumLength = 200; public static func sanitize(_ raw: String) -> String }`

- [ ] **Step 1: Write the failing test**

```swift
@Test func attentionTextIsSanitized() {
    let raw = "a\u{1B}[31mb\u{202E}c\u{200B}" + String(repeating: "z", count: 500)
    let clean = AttentionText.sanitize(raw)
    #expect(clean.unicodeScalars.allSatisfy { ![.control, .format].contains($0.properties.generalCategory) })
    #expect(clean.count <= AttentionText.maximumLength)
    #expect(clean.hasPrefix("a[31mbc"))
}
```

- [ ] **Step 2:** Run `swift test --filter AttentionTextTests`. Expected: FAIL — `AttentionText` not defined.
- [ ] **Step 3:** Implement: remove scalars in general categories Cc and Cf, then truncate to 200 `Character`s.
- [ ] **Step 4:** Run `swift test`. Expected: pass.
- [ ] **Step 5:** Commit: `git commit -m "feat(core): sanitizer for program-supplied text"`.

---

## Track A — Harness status

### Task 2: Verify harness integration surfaces (time-boxed spike, one day)

**Prerequisite:** the user consents to running short sessions of each harness with their own accounts in a scratch directory containing only throwaway files. Consent given 2026-10-20 for all three harnesses; scope in handoff §12. Record the installed versions; the versions below are those seen when the plan was written.

**Files:**
- Create: `docs/superpowers/reports/<date>-harness-surfaces.md`
- Create: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/Fixtures/HarnessFixtures.swift`

**Interfaces:**
- Produces: `enum ClaudeCodeFixtures`, `enum CodexFixtures`, `enum OpenCodeFixtures`, each with `static let` constants of type `Data` (OpenCode: the `data` field of one SSE event) named after the spec §9 scenarios — `userSubmittedWork`, `inputRequested`, `inputProvided`, `turnSucceeded`, `turnFailed`, `turnCancelled`, `retryScheduled`, `sessionBound`, `attentionOnly` — plus `unknownEvent` (well-formed, unrecognized type) and `malformed` (invalid JSON) for every harness, and `ClaudeCodeFixtures.sessionEnded`. A scenario recorded as unobservable has no constant.
- Produces: per harness, the exact launch mechanism (flag names and syntax) used by Tasks 5–7.

- [ ] **Step 1: Claude Code 2.1.299.** From `claude --help`, identify the per-launch settings option. Write a scratch settings file whose hooks for every event listed in the hooks documentation that plausibly maps to a §9 scenario run `/bin/sh -c 'cat > "$SCRATCH/<event>-$$.json"'`. Run one session: a trivial prompt, a request that needs permission (create a file), approve it, interrupt one turn with Esc, end the session. Record the option, which events fired for which scenario, the field holding the session ID and the notification type, and whether a hook in the user's own `~/.claude/settings.json` (read-only check, no edits) still fires — merge or replace.
- [ ] **Step 2: Codex 0.144.5.** Verify `-c 'notify=[...]'` with a capturing script; record whether the payload arrives as the last argument or on stdin, the event types and fields, and whether a user-configured `notify` is replaced.
- [ ] **Step 3: OpenCode 1.18.35.** Start the TUI with `--port <p> --hostname 127.0.0.1`; read `http://127.0.0.1:<p>/doc` to find the event-stream path and any session-status endpoint; subscribe with `curl -N`; perform: start a turn, a permission request and answer, completion, an error (an invalid model), an interrupt, and a session switch in the TUI. Record event types, the session ID field, and whether the session shown in the TUI is identifiable.
- [ ] **Step 4:** Write the report: for each harness the launch mechanism, merge/replace behavior, a table of the §9 scenarios marked `observed` (with event name) or `unobservable`, and limitations. No transcripts, prompts, paths or tokens.
- [ ] **Step 5:** Hand-author the fixtures with the captured structure and synthetic values only (`"ses-fixture-1"`, text `"synthetic"`).
- [ ] **Step 6:** Run `swift build --build-tests`. Expected: success.
- [ ] **Step 7:** Commit: `git add docs/superpowers/reports Packages/MuxHavenHost/Tests && git commit -m "test: capture harness integration surfaces"`.

**Stop rule:** if a harness has no per-launch mechanism that leaves the user's configuration intact, record it and reduce that adapter to attention hints; do not edit global configuration.

### Task 3: Core status model

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/HarnessSignal.swift`, `TerminalStatusTracker.swift`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/TerminalStatusTrackerTests.swift`

**Interfaces:**
- Consumes: `AgentEvent`, `AgentStatus`, `AgentStatusTracker`, `HarnessSessionID` (existing); `AttentionText` (Task 1a).
- Produces:
  - `public enum MonitoringState: String, Codable, Sendable { case unavailable, pushOnly, live, lost }`
  - `public enum StatusSource: String, Codable, Sendable { case openCode, claudeCode, codex, terminal }`
  - `public enum HarnessSignal: Equatable, Sendable { case status(AgentEvent), bindSession(HarnessSessionID), attention(String), monitoring(MonitoringState) }`
  - `public struct ParsedSignal: Equatable, Sendable { public let signal: HarnessSignal; public let session: HarnessSessionID?; public init(_ signal: HarnessSignal, session: HarnessSessionID? = nil) }`
  - `public struct TerminalStatus: Equatable, Sendable { public var agent: AgentStatus; public var monitoring: MonitoringState; public var boundSession: HarnessSessionID?; public var isStale: Bool; public var attention: String?; public var since: Date?; public var lastTurnDuration: Duration? }` — `since` is when `agent` last changed; `lastTurnDuration` feeds the UI's "turn took 6m 12s" (UI design §6).
  - `public struct TerminalStatusTracker: Sendable { public private(set) var current: TerminalStatus; public init(monitoring: MonitoringState = .unavailable); public mutating func apply(_ parsed: ParsedSignal, at time: Date = Date()); public mutating func noteUserInput() }`

- [ ] **Step 1: Write the failing tests**

```swift
@Test func firstSessionedEventBindsSession() {
    var t = TerminalStatusTracker()
    t.apply(ParsedSignal(.status(.executionStarted), session: HarnessSessionID("a")))
    #expect(t.current.boundSession == HarnessSessionID("a"))
    #expect(t.current.agent == .working)
}
@Test func otherSessionEventsAreIgnored() {
    var t = TerminalStatusTracker()
    t.apply(ParsedSignal(.status(.executionStarted), session: HarnessSessionID("a")))
    t.apply(ParsedSignal(.status(.executionSucceeded), session: HarnessSessionID("b")))
    #expect(t.current.agent == .working)
}
@Test func rebindingResetsToIdle() {
    var t = TerminalStatusTracker()
    t.apply(ParsedSignal(.status(.executionStarted), session: HarnessSessionID("a")))
    t.apply(ParsedSignal(.bindSession(HarnessSessionID("b"))))
    #expect(t.current.boundSession == HarnessSessionID("b"))
    #expect(t.current.agent == .idle)
    #expect(t.current.isStale == false)
}
@Test func userInputMarksStatusStaleWithoutChangingIt() {
    var t = TerminalStatusTracker()
    t.apply(ParsedSignal(.status(.executionStarted)))
    t.noteUserInput()
    #expect(t.current.isStale == false)          // working is never stale
    t.apply(ParsedSignal(.status(.inputRequested)))
    t.noteUserInput()
    #expect(t.current.agent == .waitingForInput)
    #expect(t.current.isStale == true)
    t.apply(ParsedSignal(.status(.executionSucceeded)))
    #expect(t.current.isStale == false)
    t.noteUserInput()
    #expect(t.current.agent == .completed && t.current.isStale)
}
@Test func monitoringLossDisconnectsUntilAuthoritativeSignal() {
    var t = TerminalStatusTracker(monitoring: .live)
    t.apply(ParsedSignal(.status(.executionStarted)))
    t.apply(ParsedSignal(.monitoring(.lost)))
    #expect(t.current.agent == .disconnected && t.current.monitoring == .lost)
    t.apply(ParsedSignal(.monitoring(.live)))
    #expect(t.current.agent == .disconnected && t.current.monitoring == .live)
    t.apply(ParsedSignal(.status(.resynchronized(.working))))
    #expect(t.current.agent == .working)
}
@Test func attentionNeverChangesStatus() {
    var t = TerminalStatusTracker()
    t.apply(ParsedSignal(.attention("Needs you")))
    #expect(t.current.agent == .idle)
    #expect(t.current.attention == "Needs you")
}
@Test func timestampsTrackStatusChanges() {
    var t = TerminalStatusTracker()
    let t0 = Date(timeIntervalSince1970: 1_000)
    t.apply(ParsedSignal(.status(.executionStarted)), at: t0)
    #expect(t.current.since == t0)
    t.apply(ParsedSignal(.attention("x")), at: t0.addingTimeInterval(5))
    #expect(t.current.since == t0)                // attention does not restart the timer
    t.apply(ParsedSignal(.status(.inputRequested)), at: t0.addingTimeInterval(60))
    t.apply(ParsedSignal(.status(.inputProvided)), at: t0.addingTimeInterval(90))
    t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(372))
    #expect(t.current.since == t0.addingTimeInterval(372))
    #expect(t.current.lastTurnDuration == .seconds(372))   // measured from executionStarted
}
@Test func attentionIsStoredSanitized() {
    var t = TerminalStatusTracker()
    t.apply(ParsedSignal(.attention("ok\u{1B}\u{202E}")))
    #expect(t.current.attention == AttentionText.sanitize("ok\u{1B}\u{202E}"))
}
```

- [ ] **Step 2:** Run `swift test --filter TerminalStatusTrackerTests`. Expected: FAIL — types not defined.
- [ ] **Step 3:** Implement the two files. `apply` binds the first non-nil `session` when unbound; ignores `.status` whose `session` differs from a bound session; `.bindSession` with a different ID rebinds, resets `agent` to `.idle` and clears `isStale`; `.status` clears `isStale`; `.monitoring(.lost)` also applies `AgentEvent.connectionLost`; `.attention` stores `AttentionText.sanitize`. `noteUserInput` sets `isStale` only for `waitingForInput`, `completed`, `failed`, `cancelled`. `since` is set to `time` whenever `agent` changes value. The tracker remembers the `time` of the latest `.executionStarted`; on `executionSucceeded`, `executionFailed` or `executionCancelled` it sets `lastTurnDuration` to the difference (nil when no start was observed).
- [ ] **Step 4:** Run `swift test`. Expected: all suites pass.
- [ ] **Step 5:** Commit: `git commit -am "feat(core): per-terminal status tracker with session binding and staleness"` (add new files first).

### Task 4: Status ingress — socket server, client and `muxhaven-hook`

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/StatusIngressMessage.swift`
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/StatusIngress/PrivateRuntimeDirectory.swift`, `StatusIngressServer.swift`, `StatusIngressClient.swift`
- Create: `Apps/MuxHavenHook/main.swift`
- Modify: `Package.swift` — executable target `MuxHavenHook` (path `Apps/MuxHavenHook`, dependency `MuxHavenHost`), product `.executable(name: "muxhaven-hook", targets: ["MuxHavenHook"])`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/StatusIngressTests.swift`

**Interfaces:**
- Consumes: `StatusSource`, `TerminalSessionID`.
- Produces:
  - `public struct StatusIngressMessage: Codable, Equatable, Sendable { public static let maximumEncodedBytes = 65_536; public let terminalID: TerminalSessionID; public let source: StatusSource; public let payload: Data }`
  - `public enum MuxHavenEnvironment { public static let terminalID = "MUXHAVEN_TERMINAL_ID"; public static let statusSocket = "MUXHAVEN_STATUS_SOCKET" }`
  - `public enum PrivateRuntimeDirectory { public static func prepare(at url: URL) throws(StatusIngressError) -> URL }`
  - `public enum StatusIngressError: Error, Equatable { case unsupportedPlatform, unsafeDirectory, socketPathTooLong, socketExists, socketFailure(Int32), messageTooLarge, timedOut }`
  - `public final class StatusIngressServer: @unchecked Sendable { public init(socketURL: URL, onMessage: @escaping @Sendable (StatusIngressMessage) -> Void); public func start() throws(StatusIngressError); public func stop() }`
  - `public enum StatusIngressClient { public static func send(_ message: StatusIngressMessage, to socketURL: URL, timeout: Duration) throws(StatusIngressError) }`

- [ ] **Step 1: Write the failing tests** (inside `#if canImport(Darwin)`; each uses a fresh directory under `FileManager.default.temporaryDirectory` prepared by the test):
  - `roundTripDeliversMessage`: start a server; send a message with payload `Data("{}".utf8)`; `#expect` the handler receives an equal message within 1 second.
  - `rejectsOversizedMessage`: a 70,000-byte payload makes `send` throw `.messageTooLarge`; the handler is never called.
  - `refusesUnsafeDirectory`: `prepare` throws `.unsafeDirectory` for a directory with mode 0755 and for a symbolic link to a 0700 directory.
  - `refusesExistingSocketPath`: a second server on the same path throws `.socketExists` from `start()`; the first keeps working.
  - `clientFailsFastWhenSocketMissing`: `send` to a path that does not exist throws within 300 ms (`ContinuousClock` measurement).
- [ ] **Step 2:** Run `swift test --filter StatusIngressTests`. Expected: FAIL — types not defined.
- [ ] **Step 3:** Implement. `prepare` creates the directory with 0700 or validates an existing one: `lstat` shows a directory (not a link), owner `geteuid()`, mode exactly 0700. Server: `AF_UNIX`/`SOCK_STREAM`; reject paths longer than `sockaddr_un.sun_path` (`.socketPathTooLong`); fail with `.socketExists` if the path exists (never unlink); `chmod` the socket to 0600 before `listen`; accept on a background thread; drop connections whose `getpeereid` UID differs from `geteuid()`; read until EOF up to 65,536 bytes, otherwise drop; decode JSON and call `onMessage`. Client: checks encoded size first, uses non-blocking connect and write bounded by `timeout`. Non-Darwin builds throw `.unsupportedPlatform`.
- [ ] **Step 4:** Implement `muxhaven-hook`: arguments `--source claude-code|codex` and optional `--payload-arg` (payload is the last argument; otherwise read all of stdin); read both environment variables; build the message; `StatusIngressClient.send(timeout: .milliseconds(250))`; ignore every error; always `exit(0)`.
- [ ] **Step 5:** Run `swift test` and `swift build --product muxhaven-hook`. Expected: pass and build.
- [ ] **Step 6:** Commit: `git commit -m "feat(host): private status ingress socket and muxhaven-hook"`.

### Task 5: Adapter protocol and Claude Code adapter

**Files:**
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/HarnessAdapter.swift`, `ClaudeCodeAdapter.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/ClaudeCodeAdapterTests.swift`

**Interfaces:**
- Consumes: `ParsedSignal`, `HarnessSignal` (Task 3); `MuxHavenEnvironment` (Task 4); `ClaudeCodeFixtures` and the launch option from Task 2.
- Produces:
  - `public struct AdapterCapabilities: OptionSet, Sendable` with `rawValue: UInt16` and members `started`, `inputRequested`, `inputProvided`, `succeeded`, `failed`, `cancelled`, `retry`, `sessionBinding`, `liveMonitoring` (bits 0–8 in that order).
  - `public struct HarnessLaunchContext: Sendable { public var runtimeDirectory: URL; public var statusSocket: URL; public var hookExecutable: URL; public var harnessExecutable: String; public var loopbackPort: Int? }`
  - `public struct GeneratedFile: Equatable, Sendable { public let url: URL; public let contents: Data }` — written 0600 by the Host before spawn and removed when the terminal ends.
  - `public struct HarnessLaunch: Equatable, Sendable { public var executable: String; public var arguments: [String]; public var environment: [String: String]; public var generatedFiles: [GeneratedFile] }`
  - `public protocol HarnessAdapter { static var kind: HarnessKind { get }; static var capabilities: AdapterCapabilities { get }; static func launch(terminalID: TerminalSessionID, context: HarnessLaunchContext) throws -> HarnessLaunch; static func parse(_ payload: Data) -> [ParsedSignal] }`
  - `public enum ClaudeCodeAdapter: HarnessAdapter`

- [ ] **Step 1: Write the failing tests**
  - `launchWritesOnlyInsideRuntimeDirectory`: every `generatedFiles[i].url.path` has the runtime-directory prefix; `environment[MuxHavenEnvironment.terminalID] == terminalID.rawValue.uuidString`; `environment[MuxHavenEnvironment.statusSocket] == context.statusSocket.path`; no argument contains `.claude`.
  - `generatedSettingsRunHookForEachObservedEvent`: decode the generated settings JSON; every hook command equals the hook path in single quotes followed by ` --source claude-code`, using a context whose hook path contains a space (`/tmp/My Apps/muxhaven-hook`).
  - One mapping test per fixture constant present after Task 2, each `#expect(ClaudeCodeAdapter.parse(fixture) == [expected])` with `session: HarnessSessionID("ses-fixture-1")`: `userSubmittedWork` → `.status(.executionStarted)`; `inputRequested` → `.status(.inputRequested)`; `inputProvided` → `.status(.inputProvided)`; `turnSucceeded` → `.status(.executionSucceeded)`; `turnFailed` → `.status(.executionFailed)`; `turnCancelled` → `.status(.executionCancelled)`; `sessionBound` → `.bindSession(...)`; `attentionOnly` → `.attention(...)` only; `sessionEnded` → `.monitoring(.unavailable)`.
  - `unknownPayloadYieldsNoSignal`: `parse(unknownEvent) == []` and `parse(malformed) == []`.
  - `capabilitiesMatchObservedScenarios`: equals the set implied by the fixtures present, always including `sessionBinding` and never `liveMonitoring`; for each absent scenario `#expect(!ClaudeCodeAdapter.capabilities.contains(...))`.
- [ ] **Step 2:** Run `swift test --filter ClaudeCodeAdapterTests`. Expected: FAIL.
- [ ] **Step 3:** Implement `ClaudeCodeAdapter`: `launch` returns the harness executable, the Task 2 settings option pointing at `<runtimeDirectory>/claude-<terminalID>.json`, both environment variables, and the generated settings file; `parse` decodes with `JSONSerialization` and switches on the event field recorded in Task 2.
- [ ] **Step 4:** Run `swift test`. Expected: pass.
- [ ] **Step 5:** Commit: `git commit -m "feat(host): Claude Code status adapter"`.

### Task 6: Codex adapter

**Files:**
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/CodexAdapter.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/CodexAdapterTests.swift`

**Interfaces:**
- Consumes: Task 5 protocol and types; `CodexFixtures` and the `notify` syntax from Task 2.
- Produces: `public enum CodexAdapter: HarnessAdapter`.

- [ ] **Step 1: Write the failing tests:** `launchUsesPerLaunchNotify` (arguments contain `-c` followed by the Task 2 `notify` value naming the hook path, `--source`, `codex` and, if the payload arrives as an argument, `--payload-arg`; `generatedFiles` is empty; both environment variables set); one mapping test per fixture present (`turnSucceeded` → `.status(.executionSucceeded)`, others per spec §9); `unknownPayloadYieldsNoSignal`; `capabilitiesMatchObservedScenarios` (must not contain `started` unless Task 2 observed a start event).
- [ ] **Step 2:** Run `swift test --filter CodexAdapterTests`. Expected: FAIL.
- [ ] **Step 3:** Implement `CodexAdapter`.
- [ ] **Step 4:** Run `swift test`. Expected: pass.
- [ ] **Step 5:** Commit: `git commit -m "feat(host): Codex status adapter"`.

### Task 7: OpenCode adapter, SSE decoder and monitor

**Files:**
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/SSEDecoder.swift`, `OpenCodeAdapter.swift`, `OpenCodeMonitor.swift`, `LoopbackPort.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/SSEDecoderTests.swift`, `OpenCodeAdapterTests.swift`

**Interfaces:**
- Consumes: Task 5 protocol and types; `OpenCodeFixtures`, the event-stream path and status endpoint from Task 2.
- Produces:
  - `public struct SSEEvent: Equatable, Sendable { public var event: String?; public var data: String; public var id: String? }`
  - `public struct SSEDecoder: Sendable { public init(maximumEventBytes: Int = 1_048_576); public mutating func feed(_ bytes: Data) -> [SSEEvent] }`
  - `public enum OpenCodeAdapter: HarnessAdapter` with `public static let eventPath: String` (from Task 2)
  - `public enum LoopbackPort { public static func reserve() throws -> Int }`
  - `public actor OpenCodeMonitor { public init(port: Int, session: URLSession); public func signals() -> AsyncStream<ParsedSignal>; public func stop() }`

- [ ] **Step 1: Write the failing SSE tests:** `decodesEventSplitAcrossChunks` (feed `"event: a\nda"` then `"ta: x\n\n"` → `[SSEEvent(event: "a", data: "x", id: nil)]`); `joinsMultilineData` (`"data: a\ndata: b\n\n"` → data `"a\nb"`); `ignoresComments` (`": ping\n\n"` → `[]`); `acceptsCRLF` (`"data: x\r\n\r\n"` → data `"x"`); `dropsOversizedEventAndRecovers` (one event with 2 MiB of data, then `"data: ok\n\n"` → only the `ok` event).
- [ ] **Step 2: Write the failing adapter tests:** `launchBindsLoopbackOnly` (arguments contain `--hostname`, `127.0.0.1`, `--port`, `String(context.loopbackPort!)`; no argument equals `0.0.0.0`; `launch` throws when `loopbackPort` is nil); one mapping test per fixture present, per spec §9; `unknownPayloadYieldsNoSignal`; `capabilitiesMatchObservedScenarios` (includes `liveMonitoring`); `monitorReportsLiveThenLostWhenStreamEnds` using a `URLProtocol` subclass registered on an ephemeral `URLSessionConfiguration` that serves two fixture events and closes — the first three signals are `.monitoring(.live)`, the two mapped signals, then `.monitoring(.lost)`.
- [ ] **Step 3:** Run `swift test --filter "SSEDecoderTests|OpenCodeAdapterTests"`. Expected: FAIL.
- [ ] **Step 4:** Implement. `LoopbackPort.reserve` binds `127.0.0.1:0`, reads the port and closes (the race is a recorded limitation). The monitor streams `URLSession.bytes(for:)` from `http://127.0.0.1:<port><eventPath>`, emits `.monitoring(.live)` on connect, decodes and parses events, emits `.monitoring(.lost)` on end or error, and reconnects with backoff 0.5 s doubling to 8 s until `stop()`. On reconnect, if Task 2 recorded a status endpoint, fetch it and emit `.status(.resynchronized(_))` for the bound session.
- [ ] **Step 5:** Run `swift test`. Expected: pass.
- [ ] **Step 6:** Commit: `git commit -m "feat(host): OpenCode SSE status adapter"`.

---

## Track B — Terminal core

### Task 8: SwiftTerm dependency, limits and canonical screen (G1-R #1)

> Partly done 2026-10-20: manifest tools version, pinned dependency for the app and CI images. See handoff §4.

**Files:**
- Modify: `Package.swift` — tools version 6.2; dependency `.package(url: "https://github.com/migueldeicaza/SwiftTerm.git", revision: "37cc25eeb8f3a06a86b2f13179d3c570d61cf478")`; `MuxHavenHost` and `MuxHavenMac` depend on `.product(name: "SwiftTerm", package: "SwiftTerm")`
- Modify: `.github/workflows/swift-checks.yml` — Linux `container: swift:6.2`; macOS job `runs-on: macos-26`
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/SessionIdentifiers.swift` — `TerminalSessionID` doc comment: "Identity of one Host-created terminal lifetime; never reused and never a UI view."
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalLimits.swift`
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/Terminal/CanonicalScreen.swift`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/TerminalLimitsTests.swift`, `Packages/MuxHavenHost/Tests/MuxHavenHostTests/CanonicalScreenTests.swift`

**Interfaces:**
- Produces:
  - `public enum TerminalLimits` with `maxColumns = 512`, `maxRows = 256`, `defaultColumns = 80`, `defaultRows = 24`, `scrollbackLines = 2_000`, `maximumOscBytes = 4_194_304`, `maxLiveTerminals = 32`, `retainedEndedRecords = 100`, `budgetBytesPerTerminal = 67_108_864`, and `public static func validate(columns: Int, rows: Int) throws(TerminalLimitError)`.
  - `public enum TerminalLimitError: Error, Equatable { case invalidSize(columns: Int, rows: Int) }`
  - `final class CanonicalScreen` (internal; confined to one serial executor): `init(columns: Int, rows: Int) throws(TerminalLimitError)`, `func feed(_ bytes: [UInt8])`, `func resize(columns: Int, rows: Int) throws(TerminalLimitError)`, `func drainReplies() -> [[UInt8]]`, `func drainEvents() -> [ScreenEvent]`, `let terminal: Terminal`.
  - `enum ScreenEvent: Equatable { case title(String), bell, attention(String) }`

- [ ] **Step 1: Write the failing tests**
  - `limitsRejectOutOfRange`: `validate` throws for (0, 24), (1, 24), (80, 1), (513, 24), (80, 257), (-1, 2); succeeds for (512, 256) and (2, 2).
  - `minimumGridIsPreserved`: a `CanonicalScreen` created at 2 × 2, and one resized from 80 × 24 to 2 × 2, reports exactly 2 columns and 2 rows (guards the dependency against the contract's minimum).
  - `splitUTF8ChunksProduceExpectedCells`: feed `[0x41, 0xE7]`, `[0x95, 0x8C, 0x65]`, `[0xCC]`, `[0x81]` → row 0 cells: `"A"` width 1, `"界"` width 2, a continuation cell, `"é"` (NFC-equivalent) width 1; cursor x == 4.
  - `alternateScreenRoundTrip`: feed `"\u{1B}[2J\u{1B}[HMAIN"`, then `"\u{1B}[?1049hALT"` → `terminal.isCurrentBufferAlternate` and row 0 starts with `ALT`; feed `"\u{1B}[?1049l"` → not alternate, row 0 starts with `MAIN`.
  - `modesAndSingleReply`: feed `"\u{1B}[?1h\u{1B}[?2004h\u{1B}[?1000h\u{1B}[?1006h\u{1B}[H\u{1B}[6n"` → input state has application cursor and bracketed paste, mouse mode is not off, `hostPointerModes` reports SGR encoding; `drainReplies() == [Array("\u{1B}[1;1R".utf8)]`; a second `drainReplies()` is empty.
  - `resizeStyleAndScrollback`: resize to 100 × 30 then 40 × 12; feed `"\u{1B}[31mX\u{1B}[0m"` → that cell's foreground is ANSI color 1; feed `L0001` … `L2050`, each followed by `"\r\n"` → exactly 2,000 rows lie above `liveTopRow` in `contentSnapshot(region: .history(maximumScrollbackRows: 5_000))` and the screen contains `L2050`.
  - `titleAndBellAreEvents`: feed `"\u{1B}]2;Build\u{07}\u{07}"` → `drainEvents() == [.title("Build"), .bell]`.
  - `oversizedOscIsDroppedAndParserRecovers`: feed `"\u{1B}]2;"` + 5 MiB of `"a"` + `"\u{07}OK"` → `drainEvents()` contains no title longer than 4 MiB, and row 0 contains `OK`.
- [ ] **Step 2:** Run `swift package resolve`, then `swift test --filter "TerminalLimitsTests|CanonicalScreenTests"`. Expected: FAIL — types not defined.
- [ ] **Step 3:** Implement `TerminalLimits` and `CanonicalScreen`. Options: `TerminalOptions(cols:rows:scrollback: 2_000)` with `maximumOscBytes = TerminalLimits.maximumOscBytes`, Kitty graphics disabled and `enableSixelReported = false`. The delegate collects `send` bytes as replies, `setTerminalTitle` as `.title`, `bell` as `.bell`, and `notify(source:title:body:)` as `.attention("\(title): \(body)")`.
- [ ] **Step 4:** Run `swift build` and `swift test`. Expected: pass. If Docker is running, also check Linux without touching the macOS build directory: `docker run --rm -v "$PWD":/src:ro swift:6.2 sh -c 'mkdir /work && tar -C /src --exclude=./.build --exclude=./.swiftpm -cf - . | tar -C /work -xf - && cd /work && swift build --build-tests -j 2'`. The CI Linux job checks it again on pull requests. If SwiftTerm does not build on Linux, report it rather than gating code by platform.
- [ ] **Step 5:** Commit: `git commit -m "feat(host): SwiftTerm canonical screen with limits"`.

### Task 9: Presentation encoder (G1-R #2–#4)

> Amended 2026-10-20 after the first run: focus reporting is no longer mirrored (the encoder always resets `?1004`) and XTSHIFTESCAPE joins the closed set. See Task 10b R1–R2; `modesMirrored` below changes accordingly.

**Files:**
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/Presentation/PresentationEncoder.swift`, `VTWriter.swift`
- Create: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/Support/ReplicaTerminal.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/PresentationEncoderTests.swift`

**Interfaces:**
- Consumes: `CanonicalScreen`, `TerminalLimits` (Task 8).
- Produces:
  - `struct PresentationEncoder { init(); mutating func fullResync(from screen: CanonicalScreen) -> [UInt8]; mutating func update(from screen: CanonicalScreen) -> [UInt8]; mutating func invalidate() }` — `update` returns `[]` when nothing changed or while synchronized output is active; after `invalidate()` the next `update` is a full resync.
  - Test support: `final class ReplicaTerminal: TerminalDelegate { let terminal: Terminal; private(set) var emitted: [[UInt8]]; init(columns: Int, rows: Int); func feed(_ bytes: [UInt8]); func resize(columns: Int, rows: Int) }` and `func expectConverged(_ canonical: CanonicalScreen, _ replica: ReplicaTerminal, historyLines: Int, sourceLocation: SourceLocation = #_sourceLocation)`, which compares viewport rows (text, width, attribute), cursor position and visibility, alternate-screen state, input-state modes, `hostPointerModes`, and the last `historyLines` history rows (text, width, attribute; soft-wrap flags excluded).

**Encoder algorithm** (state: cached client screen rows, `deliveredLiveTop: Int?`, `clientInAlternate`, `clientHasPrimary`, last modes, colors, palette and cursor style):

1. `update`: if `synchronizedOutputActive`, return `[]`. If invalidated, or dimensions changed, or `liveTopRow < deliveredLiveTop`, or `liveTopRow − deliveredLiveTop > 2_000`, return `fullResync`.
2. Primary → alternate: emit `ESC[?1049h`, remember the primary cache, repaint every row. Alternate → primary: if `clientHasPrimary` is false, return `fullResync`; otherwise emit `ESC[?1049l`, restore the remembered cache, then continue with step 4.
3. Primary with `n = liveTopRow − deliveredLiveTop > 0`: take `T` = the `n` new history rows followed by the screen rows; draw `T[0..<rows]` onto rows 1…rows with CUP; for each later `T[j]`, emit `CUP(rows, 1)`, `"\n"`, `"\r"`, then draw `T[j]`. Set `deliveredLiveTop = liveTopRow`.
4. Otherwise repaint only rows that differ from the cache.
5. Drawing a row: `ESC[0m`; for each cell up to the last cell whose text is not a space or whose attribute is not default, emit the SGR difference from the current pen and the cell text (skip continuation cells); then `ESC[0m ESC[K`.
6. Finish with mode differences (DECCKM `?1`, DECKPAM/DECKPNM, `?2004`, mouse `?9/?1000/?1002/?1003`, encodings `?1005/?1006/?1015/?1016`, `?1004`, Kitty flags `CSI = flags ; 1 u`, DECSCNM `?5`), color differences (OSC 10/11/12 and OSC 4 for changed palette entries, `rgb:rrrr/gggg/bbbb`, ST-terminated), DECSCUSR, CUP to the cursor and DECTCEM `?25`.

`fullResync`: if the client is in the alternate screen emit `ESC[?1049l`; emit `ESC[0m ESC[H ESC[2J ESC[3J`. Primary: draw history then screen rows in order, joined by `"\r\n"`, set `clientHasPrimary = true` and `deliveredLiveTop = liveTopRow`. Alternate: emit `ESC[?1049h`, draw rows with CUP, set `clientHasPrimary = false`. Then all modes, colors, cursor style, cursor position and visibility.

- [ ] **Step 1: Write the failing tests** (each builds a `CanonicalScreen` and a `ReplicaTerminal` of the same size, feeds the canonical screen, and feeds the encoder output to the replica):
  - `fullResyncConvergesForShellOutput`: 40 colored lines; `fullResync`; `expectConverged(historyLines: 16)`.
  - `scrollingDeliversHistory`: after a full resync, 3,000 more lines in seven uneven batches with `update` after each; `expectConverged(historyLines: 2_000)`.
  - `largeBatchBeyondScrollbackResyncs`: one batch of 5,000 lines; the `update` output contains `ESC[3J`; `expectConverged(historyLines: 2_000)`.
  - `firstAttachDuringAlternateScreen`: canonical gets `"\u{1B}[31mMAIN界\u{1B}[0m"` then `"\u{1B}[?1049hALT"`; `fullResync` → replica row 0 starts with `ALT`; canonical gets `"\u{1B}[?1049l"`; `update` → replica row 0 is `MAIN界` with red foreground and `界` width 2; `expectConverged(historyLines: 0)`.
  - `alternateRoundTripAfterPrimaryAttach`: attach in primary, enter ALT, write, leave; the outputs after the first contain no `ESC[3J`; converged.
  - `wideAndCombiningAtRightMargin`: 10 columns; feed nine ASCII characters, `"界"`, then `"e\u{0301}"`; converged.
  - `resizeTriggersFullResync`: `canonical.resize(columns: 100, rows: 30)` and `replica.resize(columns: 100, rows: 30)`; the `update` output contains `ESC[2J`; converged.
  - `modesMirrored`: feed `"\u{1B}[?1h\u{1B}=\u{1B}[?2004h\u{1B}[?1000h\u{1B}[?1006h\u{1B}[?1004h\u{1B}[>1u"` → `update` → converged; feed the matching resets → `update` → converged.
  - `synchronizedOutputDefersUpdate`: feed `"\u{1B}[?2026hX"` → `update == []`; feed `"\u{1B}[?2026l"` → non-empty; converged.
  - `scrollbackClearResyncs`: after 100 lines and an `update`, feed `"\u{1B}[3J\u{1B}[2J\u{1B}[H"` → the `update` output contains `ESC[3J`; converged with the replica's history empty.
  - `noQueriesInStream`: after every test above, `replica.emitted.isEmpty`.
  - `floodIsCoalesced`: 80 × 24; feed 20 MB of `"y\n"` in 64 KiB chunks, calling `update` every 16 chunks; every output is at most 1 MiB; final state converged.
- [ ] **Step 2:** Run `swift test --filter PresentationEncoderTests`. Expected: FAIL.
- [ ] **Step 3:** Implement `VTWriter` (CUP, SGR from SwiftTerm `Attribute`, erase, mode and color sequences) and `PresentationEncoder` as specified above.
- [ ] **Step 4:** Run `swift test`. Expected: pass.
- [ ] **Step 5:** Commit: `git commit -m "feat(host): VT presentation encoder with convergence tests"`.

### Task 10: Hosted terminal and in-process Host

> Contract done 2026-10-20 (Core fields, `TerminalHost` protocol and value types, `TerminalLaunchSpec`). `LocalTerminalHost` remains; see handoff §4–§6.
>
> Amended 2026-10-20 after the first run: the protocol gains `setFocus(_:focused:)`; the launch guarantee is narrowed (spec §4 **Launch failures**); ended records are evicted by end time; the final drain is 2 s. See Task 10b.

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalProcessState.swift`
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalSession.swift` — add `public var process: TerminalProcessState` (initializer default `.starting`), `public let createdAt: Date` (default `Date()`) and `public var lastActivityAt: Date` (default `createdAt`)
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/Terminal/TerminalLaunchSpec.swift`, `HostedTerminal.swift`
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/TerminalHost.swift`, `LocalTerminalHost.swift`
- Delete: `Packages/MuxHavenHost/Sources/MuxHavenHost/SessionRegistry.swift`, `Packages/MuxHavenHost/Tests/MuxHavenHostTests/SessionRegistryTests.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/LocalTerminalHostTests.swift`; update `SessionIdentityTests.codableRoundTrip` to set `process: .exited(code: 3)`

**Interfaces:**
- Consumes: `CanonicalScreen`, `ScreenEvent` (Task 8); `PresentationEncoder` (Task 9); `TerminalLimits`; `TerminalSession`, `TerminalSessionID`, `HarnessKind`.
- Produces:
  - `public enum TerminalProcessState: Codable, Equatable, Sendable { case starting, running, terminating, exited(code: Int32?), failedToStart(reason: String) }`
  - `public struct TerminalLaunchSpec: Equatable, Sendable { public var executable: String; public var arguments: [String]; public var environment: [String: String]; public var workingDirectory: String; public var title: String; public var harness: HarnessKind; public var columns: Int; public var rows: Int; public static func loginShell(workingDirectory: String) -> TerminalLaunchSpec }`
  - `public enum PresentationUpdate: Equatable, Sendable { case bytes([UInt8]), title(String), bell, attention(String), process(TerminalProcessState) }`
  - `public struct TerminalAttachment: Sendable { public let id: UUID; public let terminalID: TerminalSessionID; public let updates: AsyncStream<PresentationUpdate> }`
  - `public enum TerminalHostError: Error, Equatable { case unknownTerminal, notRunning, stillRunning, tooManyTerminals, invalidSize, launchFailed(String) }`
  - `public protocol TerminalHost: Sendable` with `func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession`, `func sessions() async -> [TerminalSession]`, `func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment`, `func detach(_ attachmentID: UUID) async`, `func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws`, `func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws`, `func terminate(_ id: TerminalSessionID) async throws`, `func forget(_ id: TerminalSessionID) async throws`, `func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String]`, `func sessionUpdates() async -> AsyncStream<[TerminalSession]>`
  - `public actor LocalTerminalHost: TerminalHost { public init() }`

Behavior to pin:
- `create` validates the size, rejects a 33rd live terminal, adds `TERM=xterm-256color`, `COLORTERM=truecolor` and `MUXHAVEN_TERMINAL_ID` to the environment, and starts `LocalProcess` with the spec. Launch failure throws `.launchFailed` and leaves no record. `loginShell` uses the account's shell from `getpwuid(getuid())` with `execName` `"-" + basename` (login shell).
- Each `HostedTerminal` confines its `CanonicalScreen` and `LocalProcess` to one serial `DispatchQueue`: output is fed to the screen, `drainReplies()` is written back to the PTY, and an encode for each attachment is scheduled at most once per 16 ms.
- `attach` yields `.bytes(fullResync)` first, then incremental updates. Streams use `bufferingPolicy: .bufferingNewest(64)`. When a yield returns `.dropped` and the yielded update was not a full resync, call `invalidate()` on that attachment's encoder and schedule one more encode, so the newest buffered element is always a full resync; when the yielded update was a full resync, do nothing (this prevents a resync loop while the consumer is stalled).
- `detach` finishes that stream only. `resize` validates (otherwise `.invalidSize`, size unchanged), sets the PTY window size and the screen size, and invalidates every encoder. `sendInput` on a non-running terminal throws `.notRunning`. `terminate` calls `LocalProcess.terminate()` and sets `.terminating`. Exit sets `.exited(code:)`, publishes `.process(_)`, removes generated files and frees the live slot. Ended records are retained up to 100, evicting the oldest. `forget` throws `.stillRunning` for `starting`, `running` or `terminating`, and `.unknownTerminal` for unknown IDs.
- `lastActivityAt` advances on PTY output or input, at most once per second per terminal. `preview` clamps `lines` to 1...10 and returns the last that many non-empty rows of the active screen as plain text with trailing spaces trimmed; ended records keep their final screen until forgotten; unknown IDs throw `.unknownTerminal`. A preview never attaches and never takes the control grant (UI design §6).
- `sessionUpdates()` yields the current catalogue immediately, then after every change (create, process state, title, `lastActivityAt`, forget), coalesced to at most one snapshot per 250 ms, with `bufferingPolicy: .bufferingNewest(1)`.

- [ ] **Step 1: Write the failing tests** (wait for asynchronous state with a polling helper bounded at 5 s):
  - `createRunsCommandAndRecordsExit`: `/bin/sh -c 'printf hello; exit 3'` → state becomes `.exited(code: 3)`; a later `attach` fed into a `ReplicaTerminal` shows `hello` on row 0.
  - `launchFailureCreatesNoRecord`: executable `/nonexistent/muxhaven` → throws `.launchFailed`; `sessions()` is empty.
  - `inputReachesChild`: `/bin/cat`; `sendInput(Array("abc\r".utf8))` → the replica eventually shows `abc` on two rows.
  - `detachDoesNotStopProcess`: `/bin/sh -c 'sleep 30'`; attach; detach; after 200 ms the state is `.running`; `terminate` → state becomes `.exited`.
  - `terminalsWithSameHarnessSessionStayDistinct` (ported): two terminals with the same harness session ID are both listed with distinct IDs; forgetting one ended terminal leaves the other untouched.
  - `resizeRejectsZero`: `resize(columns: 0, rows: 0)` throws `.invalidSize`; the canonical size stays 80 × 24.
  - `inputAfterExitIsRejected`: after `/usr/bin/true` exits, `sendInput` throws `.notRunning`.
  - `forgetLiveTerminalIsRejected`: `sleep 30` → `forget` throws `.stillRunning`; clean up with `terminate`.
  - `endedRecordsAreBounded`: 101 sequential `/usr/bin/true` terminals, each awaited → 100 records remain and the first created is gone.
  - `liveTerminalLimit`: 32 `sleep 30` terminals → the 33rd `create` throws `.tooManyTerminals`; terminate all.
  - `slowConsumerConverges`: attach without reading; feed 20,000 lines through `/bin/sh -c 'seq 1 20000'`; then drain the stream into a replica → `expectConverged(historyLines: 2_000)`.
  - `previewReturnsLastNonEmptyLines`: `/bin/sh -c 'printf "a\nb\nc\n\n"; sleep 30'` → `preview(id, lines: 2) == ["b", "c"]`; `preview(id, lines: 50).count <= 10`; unknown ID throws `.unknownTerminal`.
  - `sessionUpdatesEmitSnapshotThenChanges`: subscribe first → the first snapshot is empty; `create` → a snapshot containing that session; its exit → a snapshot showing `.exited`.
  - `lastActivityAdvancesOnOutput`: `/bin/sh -c 'sleep 1.5; printf x; sleep 30'` → `lastActivityAt` later than `createdAt` once `x` appears.
- [ ] **Step 2:** Run `swift test --filter LocalTerminalHostTests`. Expected: FAIL.
- [ ] **Step 3:** Implement the types and behavior above; delete `SessionRegistry.swift` and its tests.
- [ ] **Step 4:** Run `swift build` and `swift test`. Expected: pass on macOS; Linux CI also runs these tests.
- [ ] **Step 5:** Commit: `git commit -m "feat(host): in-process terminal host with PTY ownership"`.

### Task 10b: Round 2 amendments (2026-10-20)

Decisions from the design review of the first run (spec §4, §5 and §9; handoff §11). The design agent already changed the contract (`TerminalHost.setFocus`, the `create` doc comment), the demo host, a no-op placeholder `LocalTerminalHost.setFocus`, and the UI (focus reporting, the grid clamp and ⇧⌘T). Do these in order, test-first, one local commit each.

- [ ] **R1 — Host-side focus.**
  - `CanonicalScreen.setFocus(_ focused: Bool)` calls `terminal.setTerminalFocus(_:)` under the terminal lock. A new screen starts unfocused (this emits nothing while `?1004` is off).
  - `HostedTerminal` keeps the set of focused attachments; the terminal is focused while the set is non-empty. `setFocus` ignores unknown attachments and ended terminals. Detach and stream termination remove the attachment and re-derive focus. When the derived state changes, update the screen and send its replies through the existing reply path (write queue, reply cap).
  - Replace the placeholder in `LocalTerminalHost` (forward to every terminal, as `detach` does).
  - Tests: a program that enables `?1004` while unfocused receives exactly `ESC [ O`; focusing then sends `ESC [ I`; repeating it, or focusing a second attachment, sends nothing; unfocusing one of two focused attachments sends nothing; unfocusing or detaching the last one sends `ESC [ O`; without `?1004` nothing is sent; unknown IDs and ended terminals are ignored; the generated stream still resets `?1004` and the replica emits no bytes.
  - Rewrite `modesMirrored` to the new contract (the canonical screen has focus reporting on, the replica stays off) and remove its known issue.
- [ ] **R2 — Shift capture.** Mirror `Terminal.mouseShiftCapture` with `CSI > 1 s` / `CSI > 0 s` on change and in every full resync; add only these two sequences to `VTWriter`. Replace `pointerShiftCaptureNeedsDecision` with a test that `hostPointerModes` (including bit 64) converges after set and reset with no replica output; remove its known issue.
- [ ] **R3 — Narrowed launch guarantee.** Replace `runtimeExecFailureNeedsDependencyDecision` with a test that a script whose interpreter is missing produces a record that ends `.exited(code:)` with the child's status; never reclassify exit codes. Keep every preflight test. After R1–R3 the suite has no known issues.
- [ ] **R4 — Final drain.** Add `TerminalLimits.finalDrainTimeout` (2 seconds) and set `LocalProcess.drainTimeout` from it before each start. Test the configured value through a seam; the existing exit-after-burst tests must still pass.
- [ ] **R5 — Eviction by end time.** On exit set `lastActivityAt` to the exit time (not throttled). Evict the ended record with the oldest `lastActivityAt` first, ties by `createdAt`. Test: a terminal created first but ended last survives when the 101st record ends.
- [ ] **R6 — Foundation-only hook.** Add target `MuxHavenIngress` (`Packages/MuxHavenIngress/Sources/MuxHavenIngress`, depends on `MuxHavenCore` only) holding the runtime directory, the ingress client and the shared framing and limits. `MuxHavenHost` uses it for the server; `MuxHavenHook` depends on `MuxHavenIngress` and `MuxHavenCore` only. Acceptance: for `swift build -c release --product muxhaven-hook`, `otool -L` lists no AppKit, Metal, CoreText or SwiftTerm; record the binary size and the median wall time of 20 runs with no server listening (each exits 0 within the 250 ms budget). Move or add tests so coverage does not drop; run the Linux check.
- [ ] **R7 — Encode cost (measure only).** In a release build, record median-of-5 times and byte counts for `fullResync` on (a) the Task 11 worst-case fixture, (b) 160 × 48 with 2,000 history rows of typical colored shell output, and (c) one `update` after 100 new lines at 160 × 48. Review targets: (b) ≤ 50 ms and (c) ≤ 5 ms. If one is missed, record it under **Needs a decision** with a proposal; do not restructure the terminal queue. Why it matters: encoding runs on the terminal's serial queue, so a slow resync delays input and output, every drag-resize step causes one, and it feeds accepted risk (d).
- [ ] **R8 — Acceptance report.** Update `docs/superpowers/reports/2026-10-20-g1r-acceptance.md`: the three known-issue candidates are resolved by these decisions; H11's over-limit variants now expect the display to stop at 512 × 256 with a margin, the Host to receive no invalid size, and `stty size` to equal the display grid; H16 expects focus events (for example `printf '\033[?1004h'; cat -v` shows `^[[O` and `^[[I` when the window loses and regains focus); N01–N03 use ⇧⌘T to start shells in repository A, a linked worktree of A, repository B and a non-repository folder; add accepted risk (d). Update README's implemented-features list.

### Task 10c: Round 3 (2026-10-20)

Decisions from the design review of round 2 (handoff §13). The design agent already moved the client's ordering into `TerminalConnection` (`Packages/MuxHavenHost/Sources/MuxHavenHost/Client/`, owned by the design agent, with `TerminalConnectionTests`) and fixed the terminal's initial focus. Do these in order, one local commit each.

- [ ] **S1 — Capture kit** (`scripts/harness-capture/`, committed, English README). One entry point per harness that creates a fresh capture directory outside the repository holding only throwaway files, prints the scenario checklist, and starts the harness interactively there for the user to drive. Nothing in the kit writes to `~/.claude`, `~/.codex`, OpenCode's configuration or shell files; each run prints whether `~/.claude/settings.json` and `~/.codex/config.toml` are unchanged (size and SHA-256 compared before and after; content never printed).
  - Claude Code: a per-launch `--settings` file whose hooks for every candidate event append stdin to one file per event, plus a project `.claude/settings.json` in the capture directory with one marker hook on `UserPromptSubmit` and `Stop`, to show whether per-launch hooks merge with other sources. Checklist: a trivial prompt; a request to create a file (approve it); a second request (deny it); Esc during a long answer; `/clear` or a new session; exit.
  - Codex: `-c 'projects."<capture dir>".trust_level="trusted"'` and `-c notify=[…]` pointing at a capture script that saves its arguments and stdin. Checklist: a trivial prompt; a command that needs approval (approve it, then deny another); Esc during a turn; exit.
  - OpenCode: a free loopback port, `--port <p> --hostname 127.0.0.1`; once the server answers, save `/doc` and record every event stream it lists with `curl -N` into the capture directory. Checklist: a trivial prompt; a permission request (approve, then deny); an invalid model to cause an error; Esc during a turn; switch to another session in the TUI; exit.
  - The README lists, per harness, the command, the checklist and what to send back (the capture directory path). Test the kit's non-interactive parts (directory creation, checksum report, settings-file generation, capture script) without starting a harness.
- [ ] **S2 — Codex notify chaining** (spec §9). `muxhaven-hook codex-notify [-- <user notify argv…>]` forwards the payload (the last argument) and then starts the user's command with the same arguments without waiting; a read-only parser returns the top-level `notify` array of a Codex configuration file or reports it unreadable. Synthetic payloads only; no Codex adapter mapping yet.
- [ ] **S3 — Incremental encode performance.** Profile workloads (c) and a new (d) — one character typed at a prompt on 160 × 48 with 2,000 history rows — in a release build, then optimize inside `PresentationEncoder` and `CanonicalScreen` only: no queue restructuring, no protocol or presentation-alphabet change, every convergence, no-reply, retention and lag test unchanged and passing. Targets (release, median of 5): (c) ≤ 5 ms, (d) ≤ 0.5 ms; (b) and (a) not slower than in round 2. If (c) still misses after profile-guided changes, record the profile breakdown and a proposal under **Needs a decision**.
- [ ] **S4 — Acceptance report.** Record that the UI ordering finding is resolved (design agent, `TerminalConnection`), that the third Claude Code process from Task 2 was checked by the design agent and is not running, and the S3 results.

After S1–S4: full verification and one independent review of everything after `302dc7c`. Fixtures and Tasks 5–7 wait for the user's captures (round 4).

### Task 10d: Round 4 (2026-10-20, after human acceptance run 1)

Decisions from acceptance run 1 (handoff §16). The design agent already fixed the initial grid size, the font and the client side of appearance, and added `TerminalHost.setAppearance` with a no-op placeholder in `LocalTerminalHost`. Do these in order, one local commit each.

- [ ] **U1 — Ending a terminal** (spec §4). `terminate` sends SIGHUP to the child's process group and to the PTY's foreground process group (`tcgetpgrp` on the master), then SIGKILL to both if the child has not exited 3 seconds later; the record always reaches `.exited`. Tests: an interactive shell that ignores SIGTERM, a foreground job under it, and a child that ignores SIGHUP and SIGTERM (ends by SIGKILL within about 3 seconds).
- [ ] **U2 — Appearance** (spec §4). Replace the placeholder: store the appearance, apply it to every live and later canonical terminal (default foreground, background, cursor, ANSI 0–15), and let the encoder mirror it as it does today. Programs' OSC 4/10/11/12 queries answer with it. Resets (OSC 104, 110, 111, 112) return to it; if pinned SwiftTerm resets to its own built-in defaults, reapply the appearance after a reset or record the limitation. Tests for each.
- [ ] **U3 — Fixtures from the user's captures.** Read the capture directories named in the round-4 prompt privately; commit structure and synthetic values only (Task 2 Steps 4–5 rules), updating `docs/superpowers/reports/<date>-harness-surfaces.md`. Then extend Task 5 (Claude Code) to the observed scenarios, and do Task 6 (Codex, using S2's notify chaining) and Task 7 (OpenCode adapter and monitor) as far as the evidence reaches; an unobserved scenario stays out of an adapter's declared capabilities.
- [ ] **U4 — Capture kit fixes.** README: accepting Claude Code's folder-trust prompt for the throwaway directory is allowed (handoff §15 F1). Report which top-level keys or tables of each global configuration file changed (names only, never values), instead of a bare "changed". Keep `__pycache__` out of the repository.
- [ ] **U5 — Flaky saturation test.** `StatusIngressTests.saturatedConnectionsRecoverAndStopIsBounded` failed once in two full-suite runs on 2026-10-20 (`peers.suffix(9).allSatisfy { recv(...) == 0 }`) and passed six of six times alone. Make it deterministic under full-suite load without weakening what it checks.
- [ ] **U6 — Acceptance report.** Add U1 and U2 automated evidence. Do not change the run-1 results; the user reruns H01, H02, H05, H06, H14, N08 and N09.

### Task 10e: Round 5 (2026-10-21)

Decisions on round 4's blockers (handoff §18). Do these in order, one local commit each.

- [ ] **V1 — Ending a terminal through the PTY** (spec §4, mechanism revised 2026-10-21). At launch keep a close-on-exec `dup` of the PTY master, used only on the terminal's queue and closed after the child is reaped. `terminate`: `LocalProcess.terminate()` plus `ioctl(dup, TIOCSIG, SIGHUP)` at once and every 250 ms; after 3 s, `TIOCSIG` with SIGKILL every 250 ms until the child exits. Never signal a PID or process group read from a snapshot. Use the platform's `TIOCSIG` (macOS `_IO('t', 95)`, Linux from Glibc) and record it if a platform lacks it. Tests with `/bin/zsh -f -i`: an idle shell ends on the first SIGHUP; a shell running `sleep 100` ends within about half a second; a shell that ran `trap '' HUP` and then `sleep 100` ends by SIGKILL after about 3 seconds; terminating an ended terminal changes nothing; no descriptor is leaked.
- [ ] **V2 — Appearance** (spec §4). Replace the placeholder. Apply properties under the terminal lock between feeds, never bytes: at creation, before the program runs, `installPalette` with the 16 ANSI colors and set `foregroundColor`, `backgroundColor` and `cursorColor`; keep the appearance for later terminals. On a live change, keep a default foreground, background or cursor the program set (it differs from the previous appearance), reinstall the palette, and schedule an encode. Register an OSC 112 override that restores the appearance's cursor. Tests: OSC 4, 10 and 11 queries answer the appearance; a full resync carries it; OSC 104 returns to it; a program-set OSC 11 survives a live change; OSC 112 restores the appearance cursor.
- [ ] **V3 — OpenCode session evidence.** From the captured `doc.json` only, list the documented GET endpoints for the TUI's current session and for session status, without calling them. Extend the kit's OpenCode capture to poll those endpoints on loopback once a second during the session (bounded, stored privately like the streams), and add "switch to another session twice" to its checklist. Change adapters only on observed evidence.
- [ ] **V4 — Acceptance report.** Add V1 and V2 automated evidence, and record that the design agent resolved the two UI findings of round 4.

After V1–V4: full verification and one independent review of everything after `5a5fe20`. Then stop for the user's rerun of H01, H02, H05, H06, H14, N08, N09 and C3.

### Task 10f: Round 6 (2026-10-21)

Decisions on round 5's blockers (handoff §20). One local commit each.

- [ ] **W1 — Final ending stage** (spec §4, decided 2026-10-21). Keep V1's TIOCSIG stages. If the child is still alive 3.5 s after `terminate`, set `killEscalationDelay` to 0.25 s, release the `LocalProcess` (its deinitializer signals and reaps the child through its own reaper), close the owned master, record `.exited(code: nil)`, and finish attachments as for any exit. Never signal a PID. Linux, which has no TIOCSIG here, reaches the same stage.
- [ ] **W2 — Tests.** Make `readEOFStillRequiresPTYKILLForTERMAndHUPIgnoringChild` expect the record to end between 3.5 and 4.1 s. Prove the child really ended through a channel the test owns, not a PID: for example the child holds an exclusive `flock` on a temporary file, and the test can take the lock within 1 s after the record ends. Keep the alarm only as failure cleanup. Keep every other termination test.
- [ ] **W3 — Acceptance report.** Record W1–W2 evidence, and that the design agent resolved P2 (the client uses the `.xterm` palette strategy; reproduced with a window screenshot: a program-set palette color stayed red after an opacity-only change, 3640 → 3646 red pixels, where it had been lost before, 3646 → 6; alpha 243 → 204 with RGB unchanged; sidebar and header opaque).

After W1–W3: full verification and one independent review of everything after `51d9cff`.

### Task 11: Worst-case budget measurement (G1-R #5)

**Files:**
- Create: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/BudgetTests.swift`, `Support/MemoryFootprint.swift`

**Interfaces:**
- Consumes: `CanonicalScreen`, `TerminalLimits`.
- Produces: `func currentPhysicalFootprint() -> UInt64` (test support; `task_info` with `TASK_VM_INFO`, field `phys_footprint`; Darwin only).

- [ ] **Step 1: Write the test** `worstCaseFootprintWithinBudget` (Darwin only): record the footprint; create a 512 × 256 `CanonicalScreen`; feed 2,256 lines of 512 columns cycling three patterns — truecolor SGR (`38;2` and `48;2`) with bold, italic and underline on ASCII; 256 CJK wide characters; 512 `"e\u{0301}"` sequences; then one OSC 52 with a payload of `TerminalLimits.maximumOscBytes − 64` bytes ending in BEL (no Sixel: its decoding cost is accepted risk (c) in spec §5, not part of the budget); record the footprint again; `#expect(after - before <= UInt64(TerminalLimits.budgetBytesPerTerminal))` and print `budget-measurement: <bytes>`.
- [ ] **Step 2:** Run `swift test --filter BudgetTests`. Expected: PASS, with the measurement printed.
- [ ] **Step 3: Stop rule:** if the measurement exceeds 67,108,864 bytes, stop and report it to the user with proposed caps; do not change limits without approval.
- [ ] **Step 4:** Commit: `git commit -m "test(host): worst-case canonical memory budget"`.

### Task 12a: Repository resolution and session grouping (Core) — done 2026-10-20

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/Grouping/RepositoryResolver.swift`, `Packages/MuxHavenCore/Sources/MuxHavenCore/Grouping/SessionGrouping.swift`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/RepositoryResolverTests.swift`, `SessionGroupingTests.swift`

**Interfaces:**
- Consumes: `TerminalSessionID`.
- Produces:
  - `public struct RepositoryInfo: Equatable, Sendable { public let gitDirectory: URL; public let commonDirectory: URL; public let worktreeRoot: URL; public let displayName: String }` — `displayName` is the main worktree's directory name: the parent of `commonDirectory` when that ends in `.git`, otherwise `commonDirectory`'s last component.
  - `public enum HeadState: Equatable, Sendable { case branch(String), detached(String) }`
  - `public enum RepositoryResolver { public static func resolve(launchDirectory: URL) -> RepositoryInfo?; public static func readHead(gitDirectory: URL) -> HeadState? }`
  - `public enum GroupKey: Hashable, Codable, Sendable { case repository(commonDirectory: String), directory(path: String), workspace(UUID) }`
  - `public struct Workspace: Identifiable, Codable, Equatable, Sendable { public let id: UUID; public var name: String; public var claimedRepositories: [String] }` — claimed entries are common-directory paths.
  - `public enum GroupAssigner { public static func assign(launchDirectory: URL, repository: RepositoryInfo?, chosenWorkspace: UUID?, workspaces: [Workspace]) -> GroupKey }`
  - `public struct SessionSummary: Equatable, Sendable { public let id: TerminalSessionID; public let group: GroupKey; public let createdAt: Date; public let lastActivityAt: Date; public let pinned: Bool; public let isRunning: Bool; public let isEnded: Bool; public let needsYouSince: Date? }` — `needsYouSince` is always nil in Phase 1; Phase 2 derives it from status and unread state.
  - `public struct GroupSection: Equatable, Sendable { public let key: GroupKey; public let sessions: [TerminalSessionID]; public let ended: [TerminalSessionID]; public let needsYouCount: Int; public let runningCount: Int }`
  - `public enum SessionGrouping { public static func sections(for sessions: [SessionSummary], workspaces: [Workspace]) -> [GroupSection] }`

Rules: UI design §4.2 (assignment precedence; an unknown `chosenWorkspace` is ignored), §4.4 (empty repository and directory groups produce no section; a group whose sessions are all ended still appears) and §4.5 (ordering). Resolution follows §4.6.

- [ ] **Step 1: Write the failing tests.** `RepositoryResolverTests` build fixtures under a fresh temporary directory and compare paths after `resolvingSymlinksInPath()`:
  - `resolvesPlainRepositoryFromSubdirectory`: `repo/.git/HEAD` = `"ref: refs/heads/main\n"`; launch `repo/src/app` → `commonDirectory` is `repo/.git`, `worktreeRoot` is `repo`, `displayName == "repo"`; `readHead(gitDirectory:) == .branch("main")`.
  - `resolvesLinkedWorktreeToCommonDirectory`: `repo/.git/worktrees/wt1/HEAD` = `"ref: refs/heads/feat/x\n"`, `repo/.git/worktrees/wt1/commondir` = `"../..\n"`, `wt1/.git` = `"gitdir: <absolute>/repo/.git/worktrees/wt1\n"`; launch `wt1` → `commonDirectory` is `repo/.git`, `worktreeRoot` is `wt1`, `displayName == "repo"`, head `.branch("feat/x")`.
  - `resolvesRelativeGitdir`: the same with `gitdir: ../repo/.git/worktrees/wt1`.
  - `nonRepositoryReturnsNil`: `plain/` → `nil`.
  - `detachedHeadShowsShortHash`: a 40-character hexadecimal `HEAD` → `.detached` with its first 7 characters.
  - `oversizedOrMalformedHeadYieldsNil`: a 10 KiB `HEAD` → `nil`; `HEAD` = `"garbage"` → `nil`.

  `SessionGroupingTests`:
  - `assignmentPrecedence`: chosen workspace W1 beats claiming workspace W2; with no choice the first claiming workspace wins; without a claim → `.repository(commonDirectory.path)`; without a repository → `.directory(<standardized launch path>)`; an unknown chosen ID falls through to the next rule.
  - `laterClaimDoesNotMoveExistingSession`: a summary with group `.repository(p)` stays in that section when a workspace claims `p`.
  - `groupsNeedingYouComeFirst`: order is the group with the most recent `needsYouSince`, then the older one, then a group with a running session, then idle groups by latest `lastActivityAt`.
  - `orderInsideGroupIsStable`: three sessions in one group with different `needsYouSince` and `lastActivityAt` come back in `createdAt` order.
  - `pinnedComeFirstInsideGroup`: pinned before unpinned, each in `createdAt` order.
  - `endedAreSeparated`: ended sessions appear only in `ended`, in `createdAt` order; a group with only ended sessions still has a section.
  - `emptyRepositoryGroupsDisappearAndEmptyWorkspacesComeLast`: no section for a repository without sessions; a workspace without sessions appears after all others, in workspace order.
- [ ] **Step 2:** Run `swift test --filter "RepositoryResolverTests|SessionGroupingTests"`. Expected: FAIL — types not defined.
- [ ] **Step 3:** Implement. The resolver walks up parent directories with `FileManager` and never runs `git`; it reads at most 4 KiB from `.git` files, `commondir` and `HEAD`. `sections` groups summaries by `group`, adds empty workspaces, and sorts by the rules above.
- [ ] **Step 4:** Run `swift test`. Expected: pass (these tests also run on Linux).
- [ ] **Step 5:** Commit: `git commit -m "feat(core): repository resolution and session grouping"`.

### Task 12: Mac client — Home, session page and display-only terminal — done against the demo host 2026-10-20

> Round 2, 2026-10-20 (design agent, done): the terminal view reports focus to the Host (first responder in the key window), keeps its grid within 512 × 256 (`TerminalContainerView`, extra space as margin), and ⇧⌘T "New shell in folder…" (File menu and the Home New button's menu) starts a login shell in a chosen folder — Step 9 uses it to create the four launch directories. Verified with the real Host: with a 2-point font the display stopped at 512 × 256 and no larger size reached the Host; with the normal font the child's `stty size` matched each sent size; focus changes were reported on responder and app activation changes.

**Files:**
- Create: `Apps/MuxHavenMac/AppModel.swift`, `Apps/MuxHavenMac/AppDelegate.swift`, `Apps/MuxHavenMac/SessionPresentationStore.swift`, `Apps/MuxHavenMac/Views/SidebarView.swift`, `Apps/MuxHavenMac/Views/HomeView.swift`, `Apps/MuxHavenMac/Views/SessionPageView.swift`, `Apps/MuxHavenMac/Terminal/TerminalAttachmentView.swift`, `Apps/MuxHavenMac/Resources/Localizable.xcstrings`
- Modify: `Apps/MuxHavenMac/ContentView.swift`, `Apps/MuxHavenMac/MuxHavenMacApp.swift`, `Package.swift` (`defaultLocalization: "en"`; `resources: [.process("Resources")]` on `MuxHavenMac`)

**Interfaces:**
- Consumes: `LocalTerminalHost`, `TerminalLaunchSpec.loginShell`, `PresentationUpdate`, `TerminalSession` (Task 10); `RepositoryResolver`, `GroupAssigner`, `SessionGrouping` and their types (Task 12a); `AttentionText` (Task 1a).
- Produces:
  - `struct SessionPresentation: Equatable { var group: GroupKey; var repository: RepositoryInfo?; var pinned: Bool; var customName: String? }`
  - `@MainActor @Observable final class SessionPresentationStore { private(set) var entries: [TerminalSessionID: SessionPresentation]; func register(_ session: TerminalSession); func setPinned(_ id: TerminalSessionID, _ pinned: Bool); func rename(_ id: TerminalSessionID, to name: String?); func remove(_ id: TerminalSessionID) }` — in memory. `register` resolves the repository from the launch directory and assigns the group once with `GroupAssigner.assign(launchDirectory:repository:chosenWorkspace: nil, workspaces: [])`; registering a known ID changes nothing.
  - `@MainActor @Observable final class AppModel { enum Route: Hashable { case home, session(TerminalSessionID) }; let host: LocalTerminalHost; let store: SessionPresentationStore; private(set) var sessions: [TerminalSession]; var route: Route; var sections: [GroupSection] { get }; func start() async; func newShell() async; func newShell(inGroup key: GroupKey) async; func open(_ id: TerminalSessionID); func goHome(); func endSession(_ id: TerminalSessionID) async; func forget(_ id: TerminalSessionID) async }`
  - `struct TerminalAttachmentView: NSViewRepresentable` taking `terminalID` and `AppModel`.

- [ ] **Step 1: Model.** `start()` consumes `host.sessionUpdates()`: replace `sessions`, `register` new IDs, `remove` forgotten ones. `sections` maps sessions to `SessionSummary` (`isRunning` for `starting`, `running`, `terminating`; `isEnded` for `exited`; `needsYouSince` nil) and calls `SessionGrouping.sections(for:workspaces: [])`. `newShell()` uses the launch directory of the session in `route`, else the last directory used, else the home directory; `newShell(inGroup:)` uses the launch directory of the group's most recently created session. Both set `route = .session(id)` after `create`. A session's display name is its custom name, else `AttentionText.sanitize(title)`, else the harness name.
- [ ] **Step 2: Terminal view.** `TerminalAttachmentView` creates a SwiftTerm `TerminalView(frame:font:options:)` with `scrollback: 2_000` (never `LocalProcessTerminalView`) and takes keyboard focus when the route opens it. On appearance it attaches and consumes updates on the main actor: `.bytes` → `feed(byteArray:)`. `TerminalViewDelegate.send(source:data:)` → `host.sendInput`. `sizeChanged(source:newCols:newRows:)` calls `host.resize` only when the view is in a window, not hidden (`isHiddenOrHasHiddenAncestor == false`), and `newCols >= 2 && newRows >= 2`. On disappearance it detaches.
- [ ] **Step 3: Home** (UI design §6, Phase 1 scope). Header with a New shell button. One card per section: folder icon, group name (`displayName` for repositories, last path component for directories), branch from `readHead` re-read every 5 s while visible, running and ended counts, "New session here" (`newShell(inGroup:)`), collapse (in memory). Rows: harness icon, display name, sanitized title as description, process label, and a "Not monitored" label. Pinned rows show `host.preview(id, lines: 3)` refreshed every second while visible. A collapsed "Ended (N)" part lists ended sessions. Context menu: Pin or Unpin, Rename…, End session… (confirmation "End “<name>”? Its processes will be stopped." with End session / Cancel), Forget (ended only). Empty state: "Start your first session", "Each session keeps running when you go back to Home.", button "New shell".
- [ ] **Step 4: Session page** (UI design §7). `SidebarView`: Home and New shell rows, then the same sections in compact rows (process dot; dashed dot for not monitored), collapsible groups. Header bar: display name, group name and branch, process label, More menu with the Home context-menu actions. Below it, `TerminalAttachmentView`.
- [ ] **Step 5: Commands.** ⌘T `newShell()`, ⌘0 `goHome()`, ⌘W on a session page `goHome()` (detaches only), ⌃⌘S toggles the sidebar (`NavigationSplitView` column visibility).
- [ ] **Step 6: Quit.** `AppDelegate.applicationShouldTerminate`: when live sessions exist, show "Quit MuxHaven? <N> running sessions will end." with Quit / Cancel; on Quit, end all and reply `.terminateNow` once they have exited or after 3 s. Wire it with `@NSApplicationDelegateAdaptor`.
- [ ] **Step 7: Strings.** Every user-facing string goes through `String(localized:)`; the String Catalog ships English (base) and Simplified Chinese (`zh-Hans`).
- [ ] **Step 8:** Run `swift build --product MuxHavenMac` and `swift test`. Expected: build succeeds; tests pass.
- [ ] **Step 9: Smoke test** with `swift run MuxHavenMac`: with ⇧⌘T, start shells in two different repositories, one in a linked worktree of the first and one outside any repository → three groups, with the worktree session in the first repository's group showing its own branch; `cd` elsewhere in a shell → it does not change group; pin one session and watch its preview update on Home; rename it; ⌘W returns Home while the process keeps running and reopening shows the earlier output; End session… asks first; Forget removes the ended record; ⌘0 and ⌃⌘S work; switching macOS to Simplified Chinese shows Chinese strings.
- [ ] **Step 10:** Commit: `git commit -m "feat(mac): home, session page and display-only terminal view"`.

### Task 13: G1-R acceptance and report (G1-R #6)

> Done 2026-10-21: **PASS WITH ACCEPTED RISK**, decided by the user (acceptance report § G1-R outcome).

**Files:**
- Create: `docs/superpowers/reports/<date>-g1r-acceptance.md`

- [ ] **Step 1:** Run `swift build` and `swift test` on macOS; record the commands, toolchain, test counts and the `budget-measurement` value.
- [ ] **Step 2:** The user performs the spec §7 #6 checklist plus the Task 12 Step 9 navigation and grouping checks in `swift run MuxHavenMac`; record macOS version, font, input source and pass/fail/notes per item.
- [ ] **Step 3:** Record the outcome using spec §6: PASS, or PASS WITH ACCEPTED RISK listing at least the APC limit, Sixel decoding (spec §5 risk (c)), the absence of per-allocation admission and lost soft-wrap markers in client scrollback, plus anything new from Step 2, each with mitigation and revisit trigger; add the user's acknowledgment line.
- [ ] **Step 4: Stop rule:** a FAIL caused by the display-only view (IME, divergence) stops Track B and returns a fallback-renderer plan proposal (spec §4) to the user.
- [ ] **Step 5:** Commit: `git commit -m "docs: G1-R acceptance report"`.

---

## Deliberately deferred

Joining Track A into the UI — status, unread and Needs you, ⌘J, the launch panel and ⌘N, workspaces with claiming, moves and drag and drop, preference persistence, notifications, the Dock badge, mute, pausing reordering under the pointer — and the `.app` bundle (Phase 2, UI design §11); the out-of-process Host, control grants, process-group termination and IPC validation (Phase 3); signing, notarization and fuzzing (Phase 4). Each gets its own plan after the preceding phase exits.
