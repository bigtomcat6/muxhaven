# Phase 2: V0.1 Preview Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship V0.1: harness status from typed and panel-launched sessions reaches the sidebar, Home, Needs you, ⌘J, notifications and the Dock badge, with workspaces, persistence and an installable `.app`.

**Architecture:** The Host owns status: a per-app-instance runtime directory, the ingress server, one `TerminalStatusTracker` per terminal and OpenCode monitors; status is published as `TerminalSession.activity` in the existing catalogue. Typed harnesses are integrated by zsh startup files in the runtime directory that source the user's own files and define `claude`, `codex` and `opencode` functions calling `muxhaven-hook launch-args` / `announce`. Per-launch argument generation moves to the Foundation-only `MuxHavenIngress` so the hook and the Host share it. The UI reads `activity` and keeps read state, workspaces and preferences in the app.

**Tech Stack:** Swift 6 language mode, SwiftPM tools 6.2, swift-testing, Foundation/Darwin, SwiftTerm (pinned), SwiftUI/AppKit, `UserNotifications`, zsh.

**Spec:** [Phase 2: V0.1 Preview](../specs/2026-10-21-phase-2-v0-1-preview-design.md), with the [UI information architecture](../specs/2026-10-20-ui-information-architecture-design.md) and [phased delivery](../specs/2026-10-19-phased-delivery-design.md) §9.

**Owners:** tasks marked **[D]** belong to the design agent (contract, UI, acceptance page); **[E]** to the executor. The executor may edit `Apps/MuxHavenMac/AppDelegate.swift` for Host wiring (as before) and nothing else under `Apps/MuxHavenMac/`.

## Global Constraints

- macOS 14+; Swift 6 language mode; root manifest `// swift-tools-version: 6.2`; Linux stays a compile check.
- `MuxHavenCore`, `MuxHavenIngress` and `muxhaven-hook` are Foundation-only; the hook keeps its 250 ms budget, always exits 0, and messages stay ≤ 65,536 bytes.
- Runtime directory per app instance; directories 0700, files 0600; each terminal has its own subdirectory, removed when the terminal ends; the whole directory is removed when the app quits.
- Never write `~/.claude`, `~/.codex`, `~/.config/opencode`, shell startup files or any other user configuration; read the Codex configuration only for `notify` (phased delivery §9).
- Agents never run real Claude Code, Codex or OpenCode sessions; evidence comes from user-run captures, committed as structure with synthetic values.
- Catalogue snapshots are coalesced to at most one per 250 ms. Program text is sanitized: control and format characters removed, 200 characters at most.
- Preferences: JSON in Application Support, directory 0700, file 0600; recent directories at most 10; no terminal content, prompts or previews stored.
- Notifications combine within 3 seconds; harness lookup is cached for 60 seconds; OpenCode binds to `127.0.0.1` only.
- User-facing text is localized in English and Simplified Chinese; code, comments, docs and commits are English.

## Review Focus

1. **A user's own `claude`, `codex` or `opencode` function** defined in their `.zshrc`: their function must keep working (MuxHaven does not replace it; that harness is then not monitored when typed). Test in Task 5.
2. **Paths with spaces, quotes or non-ASCII** in the home directory, the user's `ZDOTDIR`, the runtime directory or the working directory: integration still sources the right files and arguments pass through unchanged. Test in Task 5.
3. **A harness job that is suspended (Ctrl-Z), killed, or still running when the shell exits:** the activity must not stay "running" forever — the next `start` resets it, and the terminal's end marks it ended. Tests in Tasks 5 and 6.
4. **A corrupted or unreadable preferences file:** the app starts with defaults, keeps the bad file aside as `preferences.json.corrupt`, and never overwrites it silently. Test in Task 9.
5. **The app started from the Dock with a short `PATH`, or a harness not installed:** the launch panel shows **Not found** with install hints, and the bundled hook is found inside the app. Tests in Tasks 8 and 15.

---

### Task 1 [D]: Contract — `HarnessActivity` in the session catalogue

> Done 2026-10-21 by the design agent; `swift test` 287 tests in 34 suites, no failures. See the [Phase 2 handoff](../handoffs/2026-10-21-phase-2-executor-handoff.md) §2.

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/HarnessActivity.swift`
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalSession.swift`, `TerminalStatusTracker.swift` (Codable), `HarnessSignal.swift` (`StatusSource.shellIntegration`), `StatusIngressMessage.swift` (environment names)
- Move: `AdapterCapabilities` from `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/HarnessAdapter.swift` to Core (same members, add `Codable`)
- Modify: `Packages/MuxHavenHost/Sources/MuxHavenHost/Terminal/TerminalLaunchSpec.swift`, `TerminalHost.swift` (doc only), `Apps/MuxHavenMac/Demo/DemoTerminalHost.swift`, UI call sites of `status`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/HarnessActivityTests.swift`

**Interfaces:**
- Produces:
  - `public struct HarnessActivity: Codable, Equatable, Sendable { public var harness: HarnessKind; public var capabilities: AdapterCapabilities; public var status: TerminalStatus; public var ended: Bool }`
  - `TerminalSession`: `status: AgentStatus` replaced by `public var activity: HarnessActivity?` (initializer parameter `activity: HarnessActivity? = nil`).
  - `TerminalStatus: Codable`.
  - `StatusSource.shellIntegration`; `MuxHavenEnvironment.hook = "MUXHAVEN_HOOK"`, `.userZDOTDIR = "MUXHAVEN_USER_ZDOTDIR"`, `.terminalRuntime = "MUXHAVEN_RUNTIME"`, `.startup = "MUXHAVEN_STARTUP"`.
  - `public struct HarnessStartup: Codable, Equatable, Sendable { public var harness: HarnessKind; public var firstPrompt: String? }`; `TerminalLaunchSpec.startup: HarnessStartup?` (default nil).
- [ ] **Step 1:** Write `activityRoundTrips` (encode/decode a session with `activity` holding a bound session, attention text and `lastTurnDuration` of 12 s — decoded value equals the original) and `sessionWithoutActivityDecodes` (`activity == nil`).
- [ ] **Step 2:** Run `swift test --filter HarnessActivityTests`; expect a build failure.
- [ ] **Step 3:** Add the types and fields above; the demo host sets `activity` only for its seeded agent sessions; UI compiles reading `activity?.status.agent`.
- [ ] **Step 4:** Run `swift build`, `swift test`; expect all pass.
- [ ] **Step 5:** Commit `feat(core): publish harness activity in the session catalogue`.

### Task 2 [E]: Runtime directory per app instance

**Files:**
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/HostRuntime.swift`
- Modify: `Packages/MuxHavenHost/Sources/MuxHavenHost/LocalTerminalHost.swift`, `Apps/MuxHavenMac/AppDelegate.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/HostRuntimeTests.swift`

**Interfaces:**
- Produces:
  - `public struct HostConfiguration: Sendable { public var hookExecutable: URL?; public var shellIntegration: Bool; public var runtimeBase: URL; public init(...) }`
  - `public actor LocalTerminalHost` gains `public init(configuration: HostConfiguration)`; `init()` keeps working with integration off and no hook.
  - `final class HostRuntime: Sendable { let root: URL; let socket: URL; let zshDirectory: URL; func terminalDirectory(_ id: TerminalSessionID) throws -> URL; func removeTerminal(_ id: TerminalSessionID); func removeAll() }` — `root` is `<runtimeBase>/MuxHaven-<instance UUID>`, created with `PrivateRuntimeDirectory.prepare(at:)`.
- [ ] **Step 1:** Tests: `twoInstancesUseDistinctRoots`; `terminalDirectoryIsPrivate` (mode 0700, owner is the current user); `removeTerminalDeletesOnlyThatDirectory`; `removeAllDeletesRoot`; `pathWithSpacesWorks` (runtime base `…/a b/ç`).
- [ ] **Step 2:** Run `swift test --filter HostRuntimeTests`; expect failure.
- [ ] **Step 3:** Implement; `LocalTerminalHost` creates it, removes a terminal's directory when the terminal is forgotten or evicted, and `removeAll()` on deinit; `AppDelegate` passes `FileManager.default.temporaryDirectory` as the base and calls the Host's shutdown before quitting.
- [ ] **Step 4:** Run `swift build`, `swift test`; expect pass.
- [ ] **Step 5:** Commit `feat(host): private runtime directory per app instance`.

### Task 3 [E]: Shared launch-argument generation in `MuxHavenIngress`

**Files:**
- Create: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/HarnessLaunchArguments.swift`; move `LoopbackPort` into `MuxHavenIngress`
- Modify: the three Host adapters to call it; their launch tests move to `Packages/MuxHavenIngress/Tests/MuxHavenIngressTests/HarnessLaunchArgumentsTests.swift`

**Interfaces:**
- Consumes: `HarnessKind`, `TerminalSessionID`, `CodexNotifyConfiguration`.
- Produces: `public enum HarnessLaunchArguments { public static func make(for kind: HarnessKind, terminalID: TerminalSessionID, terminalDirectory: URL, hookExecutable: URL, codexNotify: CodexNotifyConfiguration) throws -> HarnessLaunchArguments.Result }` with `Result { arguments: [String]; generatedFiles: [GeneratedFile]; port: Int? }` (`GeneratedFile` moves here too). `HarnessLaunch` stays in the Host and is built from `Result`.
- Values: Claude Code → `--settings <terminalDirectory>/claude-settings.json` with hooks for `SessionStart`, `UserPromptSubmit`, `PermissionRequest`, `Stop`, `SessionEnd`; Codex → `-c notify=[<hook>, "codex-notify", "--", <user notify…>]` and `-c tui.notifications=true`; OpenCode → `--port <free loopback port> --hostname 127.0.0.1`, `port` set.
- [ ] **Step 1:** Move the existing adapter launch tests unchanged, and add `codexAddsTerminalNotifications` (arguments contain `-c` followed by `tui.notifications=true`) and `unreadableCodexNotifyIsRefused` (throws; no notify argument emitted).
- [ ] **Step 2:** Run `swift test --filter HarnessLaunchArgumentsTests`; expect failure for the new tests.
- [ ] **Step 3:** Implement; adapters delegate to it.
- [ ] **Step 4:** Run `swift build`, `swift test`, the release hook `otool -L` check (no AppKit, Metal, CoreText or SwiftTerm) and the Linux check; expect pass.
- [ ] **Step 5:** Commit `refactor(ingress): share per-launch harness arguments with the hook`.

### Task 4 [E]: Hook commands `launch-args`, `announce` and `startup-argv`

**Files:**
- Modify: `Apps/MuxHavenHook/main.swift`
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/ShellIntegrationEvent.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/HookExecutableTests.swift` (extend)

**Interfaces:**
- Produces:
  - `public enum ShellIntegrationEvent: Codable, Equatable, Sendable { case start(HarnessKind, port: Int?); case end(HarnessKind, exitStatus: Int32) }` — the payload of `StatusIngressMessage(source: .shellIntegration)`.
  - `muxhaven-hook launch-args <claude|codex|opencode>`: reads `MUXHAVEN_TERMINAL_ID`, `MUXHAVEN_RUNTIME`, `MUXHAVEN_HOOK`; writes generated files 0600 into `MUXHAVEN_RUNTIME`; prints NUL-separated fields: `port=<n>` or `port=`, then each argument. Exit status 0 on success, 1 when integration is impossible (prints nothing).
  - `muxhaven-hook announce start <name> [port]` / `announce end <name> <status>`: sends the event; always exits 0.
  - `muxhaven-hook startup-argv`: decodes `MUXHAVEN_STARTUP` (base64 of a JSON string array) and prints it NUL-separated; exit 1 when unset or invalid.
- [ ] **Step 1:** Tests against the built hook: `launchArgsPrintsPortThenArguments` (OpenCode: first field `port=` followed by digits, then `--port`, the same number, `--hostname`, `127.0.0.1`); `launchArgsWritesPrivateSettings` (Claude: the file exists with mode 0600 inside the runtime directory); `launchArgsFailsClosedWithoutTerminal` (no `MUXHAVEN_TERMINAL_ID` → exit 1, empty output); `announceDeliversStartAndEnd` (a test ingress server receives `.start(.opencode, port: 4123)` then `.end(.opencode, exitStatus: 130)`); `announceNeverFails` (no socket → exit 0 within 250 ms); `startupArgvRoundTrips` (`["claude", "fix the tests"]`).
- [ ] **Step 2:** Run `swift test --filter HookExecutableTests`; expect failure.
- [ ] **Step 3:** Implement with `HarnessLaunchArguments` (Task 3) and `StatusIngressClient`.
- [ ] **Step 4:** Run `swift build`, `swift test`, the `otool -L` check and the Linux check; expect pass.
- [ ] **Step 5:** Commit `feat(hook): launch arguments and shell-integration announcements`.

### Task 5 [E]: zsh integration files

**Files:**
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/ShellIntegration/ZshIntegration.swift`
- Modify: `Packages/MuxHavenHost/Sources/MuxHavenHost/Terminal/HostedTerminal.swift` (environment for zsh shells)
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/ZshIntegrationTests.swift`

**Interfaces:**
- Consumes: `HostRuntime.zshDirectory`, `HostConfiguration.hookExecutable`, hook commands (Task 4).
- Produces: `enum ZshIntegration { static func install(in directory: URL) throws }` writing `.zshenv`, `.zprofile`, `.zshrc`, `.zlogin` (0600). For a zsh account shell with integration on, terminals get `ZDOTDIR`, `MUXHAVEN_USER_ZDOTDIR` (the Host environment's `ZDOTDIR`, else the home directory), `MUXHAVEN_HOOK`, `MUXHAVEN_RUNTIME` (the terminal directory) and `MUXHAVEN_STATUS_SOCKET`.
- Behavior: each file sources the user's file of the same name from `MUXHAVEN_USER_ZDOTDIR` when it exists; `.zlogin` restores `ZDOTDIR` to the user's value at its end; `.zshrc` then, for each of `claude`, `codex`, `opencode` that is not already a function, defines a function that runs `launch-args`, falls back to `command <name> "$@"` on failure, sends `announce start`, and runs `command <name> <extra> "$@"` inside `{ … } always { announce end <name> $? }`, returning the program's status; finally, when `MUXHAVEN_STARTUP` is set, it unsets it and runs the decoded `startup-argv` once.
- [ ] **Step 1:** Tests run real `/bin/zsh -l -i` in a PTY with a temporary home and fake `claude`, `codex`, `opencode` executables on `PATH` that print their arguments and `ZDOTDIR`: `userStartupFilesAreSourced` (markers from all four user files appear); `functionsAddExtraArguments` (fake `opencode` sees `--port N --hostname 127.0.0.1` followed by the user's arguments); `zdotdirIsRestored` (`echo $ZDOTDIR` prints the user's value); `exitStatusPassesThrough` (fake exits 7 → `echo $?` prints 7, and the ingress test server got `.end(.opencode, exitStatus: 7)`); `interruptStillAnnouncesEnd` (Ctrl-C during the fake → `.end` received); `missingHookRunsPlainCommand`; `userFunctionIsNotReplaced` (a user `claude() { echo mine }` still prints `mine`) — Review Focus 1; `pathsWithSpacesAndQuotes` (home and `ZDOTDIR` containing `a b'c` and `é`) — Review Focus 2; `startupRunsOnce` (`MUXHAVEN_STARTUP` runs the fake with the prompt once; a nested `zsh -i` does not run it again); `integrationOffLeavesShellUntouched` (`shellIntegration = false` → no `ZDOTDIR` or hook variables, and the fake runs without extra arguments).
- [ ] **Step 2:** Run `swift test --filter ZshIntegrationTests`; expect failure.
- [ ] **Step 3:** Implement; quote every path with zsh `${(q)…}`.
- [ ] **Step 4:** Run `swift build`, `swift test`; expect pass.
- [ ] **Step 5:** Commit `feat(host): zsh shell integration for typed harnesses`.

### Task 6 [E]: Host status pipeline

**Files:**
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/Status/TerminalStatusRouter.swift`
- Modify: `LocalTerminalHost.swift`, `HostedTerminal.swift`, `CanonicalScreen.swift` (bell, OSC 9, OSC 777 as attention), `OpenCodeAdapter.swift` / `OpenCodeMonitor.swift` (binding rule)
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/TerminalStatusRouterTests.swift`, `LocalTerminalHostTests.swift` (extend)

**Interfaces:**
- Consumes: `StatusIngressServer`, adapters' `parse`, `OpenCodeMonitor`, `TerminalStatusTracker`, `ShellIntegrationEvent`.
- Produces: `final class TerminalStatusRouter` (one per terminal, confined to the terminal's queue): `func receive(_ event: ShellIntegrationEvent, at: Date)`, `func receive(_ payload: Data, from: StatusSource, at: Date)`, `func receive(_ signal: ParsedSignal, at: Date)`, `func noteUserInput()`, `func terminalEnded()`, `var activity: HarnessActivity? { get }`. `LocalTerminalHost` starts the ingress server on `HostRuntime.socket` and routes messages by terminal ID; changes publish through the existing catalogue.
- Rules (spec §3.4, §4.3): `start` resets tracker, binding and capabilities and starts an OpenCode monitor when a port is given; `end` for the active kind stops the monitor and sets `ended`; `end` for another kind or without `start` is ignored; terminal end sets `ended`; OpenCode binds to the session that receives a user prompt and rebinds when a prompt arrives for another session; attention never changes the agent status.
- [ ] **Step 1:** Router tests: `startSetsActivityWithCapabilities` (Claude → `[.started, .inputRequested, .succeeded, .sessionBinding]`, monitoring `pushOnly`); `endKeepsLastStatusAndMarksEnded`; `endForOtherKindIsIgnored`; `newStartResetsBindingAndStatus`; `terminalEndWhileRunningMarksEnded` — Review Focus 3; `attentionDoesNotChangeStatus`; `terminalNotificationBecomesAttention` (an OSC 9 sequence from the program sets `attention` and leaves the agent status unchanged); `userInputMarksWaitingStale`; `openCodeRebindsOnPromptToAnotherSession` (fixture events); `unknownTerminalIsDropped`. Host test: `typedHarnessStatusReachesCatalogue` (a fake `claude` that runs the hook with a captured-structure `UserPromptSubmit` payload → the catalogue shows `activity.status.agent == .working`).
- [ ] **Step 2:** Run the filters; expect failure.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift build`, `swift test`, the Linux check; expect pass.
- [ ] **Step 5:** Commit `feat(host): route harness status into the session catalogue`.

### Task 7 [E]: Evidence for first prompts, OpenCode permissions and Codex approvals

**Files:**
- Modify: `scripts/harness-capture/` (new capture modes and README), `docs/superpowers/reports/2026-10-20-harness-surfaces.md`

- [ ] **Step 1:** From each harness's `--help` (no session), record the first-prompt form for Claude Code, Codex and OpenCode in the report.
- [ ] **Step 2:** From OpenCode's documentation and captured `doc.json` only, record whether a documented per-launch override can set permissions to ask, and whether it merges with or replaces the user's configuration. If one exists, add an OpenCode capture mode that applies it for that launch only.
- [ ] **Step 3:** Add a Codex capture mode with `-c tui.notifications=true` that records OSC 9 sequences from the PTY privately.
- [ ] **Step 4:** Test the non-interactive parts of both modes with the kit's Python tests; run them.
- [ ] **Step 5:** Commit `feat(capture): evidence modes for permissions, approvals and first prompts`. The user then runs the two captures; adapters change only on that evidence.

### Task 8 [E]: Launch-panel support in the Host

**Files:**
- Create: `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/HarnessLocator.swift`
- Modify: `LocalTerminalHost.swift`, `HostedTerminal.swift`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/HarnessLocatorTests.swift`, `LocalTerminalHostTests.swift`

**Interfaces:**
- Consumes: `TerminalLaunchSpec.startup` (Task 1), the first-prompt forms (Task 7).
- Produces: `public actor HarnessLocator { public init(shell: String, cacheLifetime: Duration = .seconds(60)); public func locate(_ kind: HarnessKind) async -> URL? }` (runs `<shell> -l -i -c` and reads `command -v <name>` from a marker line, with a 5 s limit; amended 2026-10-22, RC1). `create` with `startup` on zsh with integration sets `MUXHAVEN_STARTUP` to the argv for that harness and first prompt; otherwise launches the harness directly through its adapter, announcing `start` itself and `end` on exit.
- [ ] **Step 1:** Tests: `locatorFindsExecutableThroughLoginShell` (fake shell script prints a path); `locatorReturnsNilWhenMissing` and `locatorCachesFor60Seconds` (second call within the lifetime does not run the shell) — Review Focus 5; `startupOnZshRunsThroughIntegration` (fake `claude` receives the prompt once); `startupWithoutZshLaunchesDirectly` (`/bin/sh` account shell → activity starts, ends with the process).
- [ ] **Step 2:** Run; expect failure.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `swift build`, `swift test`; expect pass.
- [ ] **Step 5:** Commit `feat(host): launch harnesses from the launch panel`.

### Task 9 [E]: Preferences store

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/Preferences.swift`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/PreferencesTests.swift`

**Interfaces:**
- Produces: `public struct Preferences: Codable, Equatable, Sendable { public var workspaces: [Workspace]; public var collapsedGroups: Set<GroupKey>; public var mutedGroups: Set<GroupKey>; public var recentDirectories: [String]; public var lastLaunch: HarnessStartup?; public var lastLaunchDirectory: String?; public var shellIntegration: Bool }` (defaults: empty, `shellIntegration = true`); `public struct PreferencesStore: Sendable { public init(directory: URL); public func load() -> Preferences; public func save(_ preferences: Preferences) throws }`. `GroupKey` and `Workspace` become `Codable`. `recentDirectories` keeps the 10 most recent, newest first, without duplicates.
- [ ] **Step 1:** Tests: `roundTrip`; `filesArePrivate` (directory 0700, file 0600); `recentDirectoriesCappedAtTen`; `missingFileGivesDefaults`; `corruptFileIsKeptAsideAndDefaultsLoad` (`preferences.json.corrupt` exists with the original bytes) — Review Focus 4; `saveIsAtomic` (write to a temporary file, then rename).
- [ ] **Step 2:** Run; expect failure. **Step 3:** Implement. **Step 4:** Run `swift test`; expect pass.
- [ ] **Step 5:** Commit `feat(core): preferences store`.

### Task 10 [D]: Status display

> Done 2026-10-22 by the design agent: `StatusLabel` in Core (`notMonitored` has no reason field: the catalogue carries none), `StatusBadge` and `StatusDot`, the row icon and description follow `activity`; verified on the demo host with window screenshots.

**Files:**
- Modify: `Apps/MuxHavenMac/Views/SessionVisuals.swift`, `HomeView.swift`, `SidebarView.swift`, `SessionPageView.swift`, `Strings.swift`, both `Localizable.strings`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/StatusPresentationTests.swift`

**Interfaces:**
- Produces: `public enum StatusLabel: Equatable, Sendable { case notMonitored(reason: String?), completionOnly, working(since: Date?), waiting(since: Date?, stale: Bool), completed(stale: Bool), failed(stale: Bool), cancelled, idle, monitoringLost }` and `public static func label(for activity: HarnessActivity?) -> StatusLabel` in Core; the row icon follows `activity?.harness` when `ended` is false.
- [ ] **Step 1:** Tests: `codexBeforeCompletionIsCompletionOnly`; `claudeWaitingStaysUntilTurnEnds`; `endedKeepsLastLabel`; `noActivityIsNotMonitored`.
- [ ] **Step 2–4:** Fail, implement, pass; verify Home and the sidebar with window-only screenshots on the demo host.
- [ ] **Step 5:** Commit `feat(mac): show harness status per capability`.

### Task 11 [D]: Needs you, unread and ⌘J

> Done 2026-10-22 by the design agent: `ReadState` also keeps `attentionNoticedAt` (when the client first saw an unread hint, for ordering); `NeedsYou.since`, `SessionGrouping.keepingOrder`, the Home button, ⌘J and read-on-display while the window is key; verified on the demo host. `swift test`: 430 tests in 45 suites.

**Files:**
- Modify: `Apps/MuxHavenMac/AppModel.swift`, `SessionPresentationStore.swift`, `HomeView.swift`, `SidebarView.swift`, `MuxHavenMacApp.swift`
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/NeedsYou.swift`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/NeedsYouTests.swift`

**Interfaces:**
- Produces: `public struct ReadState: Equatable, Sendable { public var unreadSince: Date?; public var readAttentionSequence: UInt64 }` and `public static func needsYouSince(activity: HarnessActivity?, read: ReadState) -> Date?` — waiting and not stale; failed or completed and unread; or unread attention (spec §5.2). `AppModel.openNextNeedingYou()` for ⌘J; read on display while the window is key; sidebar reordering paused while the pointer is over it.
- [ ] **Step 1:** Tests: `waitingNeedsYouUntilStale`; `completedNeedsYouUntilRead`; `attentionCountsUntilRead`; `oldestFirst`.
- [ ] **Step 2–4:** Fail, implement, pass; screenshots of the header button and ⌘J.
- [ ] **Step 5:** Commit `feat(mac): Needs you, unread and ⌘J`.

### Task 12 [D]: Launch panel (⌘N)

> Done 2026-10-22 by the design agent: `LaunchRequest` validation in Core; the sheet lists every harness with **Not found** and an install command, offers recent directories, workspaces with sessions and Browse…, and the workspace override; the first-prompt field stays hidden while `AppModel.firstPromptSupported` is false (the Host rejects prompts until the `--help` evidence is in). Only the harness and directory are remembered. ⌘T shells also update the recent directories. Verified on the demo host by rendering the app's own windows (system window capture was unavailable): inline error for a relative path, launch closes the panel and opens the session, and the panel remembers its choice after a restart.

**Files:**
- Create: `Apps/MuxHavenMac/Views/LaunchPanel.swift`
- Modify: `AppModel.swift`, `MuxHavenMacApp.swift`, `HomeView.swift`, `SidebarView.swift`, strings

**Interfaces:**
- Consumes: `HarnessLocator` (Task 8), `TerminalLaunchSpec.startup`, `PreferencesStore` (Task 9).
- [ ] **Step 1:** Model tests in Core for the panel's validation (`LaunchRequestTests`: empty directory rejected; first prompt dropped for the shell; a missing harness cannot be chosen).
- [ ] **Step 2–4:** Fail, implement (sheet with harness list and **Not found** hints, directory with recents, workspaces and Browse…, first prompt, workspace; remembers the last choice; inline launch errors), pass; screenshot check.
- [ ] **Step 5:** Commit `feat(mac): launch panel`.

### Task 13 [D]: Workspaces, moves, drag and drop, mute and persistence

> Done 2026-10-22 by the design agent: `WorkspaceOperations` in Core; group menus (Home card "…" and context menus, sidebar section headers) with New session here…, Mute, Add to workspace (one claiming workspace per repository, releasable) and, for workspaces, Rename and Delete; **Move to…** with New workspace…; rows drag onto Home cards and sidebar sections; the claim question defaults to no and deleting defaults to returning sessions to their own groups. Preferences save on every change; the demo keeps its own copy in the temporary directory. Verified on the demo host, including a restart; `swift test`: 451 tests in 48 suites. Not verified on screen: the sidebar (its list does not render off screen), menus, a real drag, and Escape in name prompts.

**Files:**
- Modify: `SessionPresentationStore.swift`, `AppModel.swift`, `HomeView.swift`, `SidebarView.swift`, strings; `Packages/MuxHavenCore/Sources/MuxHavenCore/Grouping/SessionGrouping.swift` if ordering needs it

- [ ] **Step 1:** Core tests for moves and deletion (`WorkspaceOperationsTests`: a claim does not move existing sessions; deleting a workspace returns sessions to their launch-directory group by default).
- [ ] **Step 2–4:** Fail, implement (create, rename, claim, delete with prompt, **Move to…**, drag rows onto groups, collapse and mute saved through `PreferencesStore`), pass; screenshot check including a restart.
- [ ] **Step 5:** Commit `feat(mac): workspaces and organization`.

### Task 14 [D]: Notifications, Dock badge and settings

> Done 2026-10-22 by the design agent: `AttentionTransition.between` (each new hint, then entering waiting, failed or completed; not when stale; no waiting after the harness ended) and `NotificationPolicy` in Core; `AttentionNotifier` posts with title "<group> · <harness>", the status as subtitle and the description as body, replaces a burst's notification under one identifier ("N sessions need you"), opens the session on click (a combined one opens the one waiting longest, reopening a closed window) and keeps the Dock badge. Settings (⌘,) holds the shell-integration switch; it is saved now and applies after a restart until the Host can switch it for new terminals. Contract refinement: `TerminalStatus.since` also restarts when the same outcome is reported again after the user typed, so Codex (completion only) gets an unread completion and a notification every turn; `onlyAuthoritativeStatusClearsStaleness` was updated to match. Verified on the demo host: badge 2 → 1 after reading, the switch saves, a notification click reopens the closed window. `swift test`: 456 tests in 49 suites. From the ad-hoc-signed `.app` built by `scripts/build-app.sh` (not installed, demo mode), the user granted authorization, saw the combined banner and its click opened a session. Requests from one catalogue update are posted once: replacing a request in the same instant left only the sound.

**Files:**
- Create: `Apps/MuxHavenMac/Notifications/AttentionNotifier.swift`, `Apps/MuxHavenMac/Views/SettingsView.swift`
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/NotificationPolicy.swift`
- Test: `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/NotificationPolicyTests.swift`

**Interfaces:**
- Produces: `public struct NotificationPolicy { public mutating func observe(_ transition: AttentionTransition, visible: Bool, muted: Bool, at: Date) -> [PendingNotification] }` — one per transition into waiting, failed, completed or a new attention hint; nothing when visible or muted; combines within 3 s. `AttentionNotifier` uses `UNUserNotificationCenter` only when `Bundle.main.bundleIdentifier` is set, asks for permission at the first agent session, and opens the session on click; the Dock badge shows the Needs you count. `SettingsView` holds the shell-integration switch.
- [ ] **Step 1:** Tests: `visibleSessionDoesNotNotify`; `mutedGroupDoesNotNotify`; `burstWithinThreeSecondsCombines`; `eachTransitionNotifiesOnce`.
- [ ] **Step 2–4:** Fail, implement, pass; verify from the installed `.app` (Task 15) that an ad-hoc-signed app gets authorization, or record the failure and the signing fallback (spec §8).
- [ ] **Step 5:** Commit `feat(mac): notifications, Dock badge and settings`.

### Task 15 [E]: `.app` bundle

**Files:**
- Create: `scripts/build-app.sh`, `scripts/app/Info.plist`, `scripts/app/AppIcon.icns` (placeholder)
- Modify: `Apps/MuxHavenMac/AppDelegate.swift` (bundled hook discovery)
- Test: `scripts/app/test-build-app.sh`

**Interfaces:**
- Produces: `scripts/build-app.sh [--install]` builds release products, assembles `build/MuxHaven.app` (executable, `Contents/Helpers/muxhaven-hook`, resource bundle, `Info.plist` with a local bundle identifier, `LSMinimumSystemVersion` 14.0, `CFBundleLocalizations` en and zh-Hans), signs it ad hoc and with `--install` copies it to `~/Applications`. The app finds the hook at `Contents/Helpers/muxhaven-hook`, or next to its executable in a development build.
- [ ] **Step 1:** Write the test script: builds, then checks the bundle layout, `codesign --verify`, `plutil -lint`, and that the hook inside has no AppKit, Metal, CoreText or SwiftTerm load commands — Review Focus 5.
- [ ] **Step 2:** Run it; expect failure. **Step 3:** Implement. **Step 4:** Run it; expect pass.
- [ ] **Step 5:** Commit `build: assemble and install MuxHaven.app`.

### Task 16 [D]: Phase 2 acceptance page and report

> Step 1 done 2026-10-22 by the design agent: the [Phase 2 acceptance page](https://claude.ai/artifact/1QKei6xdHyBEFsMDzBTAAC) (private to the user; results in its own `results` collection, the week of daily use in `issues`) covers spec §11 in 42 cases: launch panel L01–L09, typed harnesses T01–T05, status S01–S05, Needs you Y01–Y03, notifications and badge P01–P06, mute M01–M02, workspaces W01–W08, preferences after a restart R01–R02 and the shell-integration switch I01–I02, run from the `.app` installed with `scripts/build-app.sh --install` and started from the Dock. Steps 2–3 wait for the user's run.
>
> Run 1 (2026-10-22, operated by an automated agent at the user's request) is recorded in [the acceptance report](../reports/2026-10-22-phase-2-acceptance.md): 23 pass, 11 fail, 8 blocked, not accepted. Root causes RC1–RC7 are triaged there; the design fixes RC5–RC7 and the RC1 spec amendment are made, the executor's RC1–RC4 are open.

- [ ] **Step 1:** Publish an acceptance page like G1-R's covering spec §11, saved to its own database.
- [ ] **Step 2:** After the user's run, transcribe results to `docs/superpowers/reports/<date>-phase-2-acceptance.md`; the exit stays one week of daily use with issues triaged.
- [ ] **Step 3:** Commit `docs: Phase 2 acceptance`.

## Order

Task 1 first (both sides depend on it). Then the executor runs Tasks 2 → 3 → 4 → 5 → 6, then 7, 8, 9 and 15; the design agent runs Tasks 10 and 11 after Task 6, 12 after Task 8, 13 after Task 9, 14 after Task 15, and 16 last.
