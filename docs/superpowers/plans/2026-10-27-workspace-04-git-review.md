# Lightweight Git Review Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans for native execution, or superpowers:subagent-driven-development if the user selects delegation. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Inspect a session's local staged/unstaged changes and open its worktree in an editor without delaying terminal interaction.

**Architecture:** Add typed Core results and a bounded Host-owned RepositoryService/GitCommandRunner. Expose read operations over the existing RPC, independently of PTY queues. The GUI requests data only while its Changes sheet needs it.

**Tech Stack:** Swift 6, Foundation/Dispatch, system `/usr/bin/git`, existing Host RPC, AppKit NSTextView/NSWorkspace, Swift Testing.

**Spec:** [Workspace design §§2,6,8](../specs/2026-10-27-workspace-improvements-design.md); [master](2026-10-27-workspace-improvements.md).

**Status:** Draft; the repository capability does not exist in the inspected Host.

## Global Constraints

- SwiftPM tools 6.2, Swift 6 language mode, macOS 26+, Apple Silicon.
- Core stays Foundation-only; Host stays free of SwiftUI/AppKit.
- No new third-party dependencies. Use system Git through explicit argv, not shell command interpolation.
- Preserve existing sessions, global harness/shell configuration, notify chains, ingress permissions, generation checks and bounded streams.
- Source identifiers, comments and committed documentation are English. User-facing copy uses Strings and both en/zh-Hans localizations.
- Phase 4 is read-only: no stage/commit/reset/fetch/push, recursive repository discovery, watcher or PR polling.

## Review Focus

- Paths with whitespace, quotes, Unicode, newlines, a leading dash or pathspec syntax remain literal; unsupported encoding is explicit: G1/G2.
- Status/diff must not run configured external diff/textconv or contend on optional index writes: G1/G2.
- Huge JSON escaping, output limits and hung Git must not cause oversized RPC disconnects or leak child handles: G1/G3.
- Switching sessions/repositories while a request runs cannot display another task's diff: G3/G4.
- Old Hosts and missing editors fail visibly while ordinary terminal input/catalogues remain usable: G3/G4.

## Task G1: bounded system-Git runner

**Files:** Create `Packages/MuxHavenCore/Sources/MuxHavenCore/Repository/RepositoryProblem.swift`, `Packages/MuxHavenHost/Sources/MuxHavenHost/Repository/GitCommandRunner.swift`, `Packages/MuxHavenHost/Tests/MuxHavenHostTests/GitCommandRunnerTests.swift`, `Packages/MuxHavenHost/Tests/MuxHavenHostTests/Support/GitRepositoryFixture.swift`.

**Interfaces:** Internal `GitCommandRunner.run(directory: URL, arguments: [String], timeout: Duration, maximumOutputBytes: Int) async throws -> GitCommandResult`, with result `exitCode: Int32`, `stdout: Data`, `stderr: Data`. Use `/usr/bin/git` in production and an injected executable only at the subprocess boundary in tests. Own one service-wide limit of 2 concurrent children and 16 queued reads (excess → RepositoryProblem.busy); stdout ≤2 MiB, stderr ≤16 KiB, reads ≤5 seconds, closed stdin, no shell/pager/prompts. Mutations reuse this runner with 60 seconds in phase 5.

**Environment ownership:** Build one child-local environment for every Git resolution/preflight/read/enumeration/mutation. Remove inherited `GIT_DIR`, `GIT_WORK_TREE`, `GIT_COMMON_DIR`, `GIT_INDEX_FILE`, `GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_NAMESPACE`, `GIT_CONFIG_PARAMETERS`, `GIT_CONFIG_COUNT` and numbered `GIT_CONFIG_KEY_*`/`GIT_CONFIG_VALUE_*` overrides; `-C` alone does not isolate repository identity. Preserve normal file-backed user/repository configuration, including W2's native checkout hooks/filters, without global writes. Tests inject the inherited environment at the subprocess boundary and use disposable HOME/config, never real user hooks/filters.

Create the public Codable/Equatable/Sendable Error enum RepositoryProblem in this task, before G2 consumes it. Cases without payload: unsupported/notRepository/unsupportedPath/changed/cancelled/busy/timedOut/tooLarge/invalidRequest. Payload cases: `gitFailed(exitCode: Int32)` and `partialCreation(destination: String, reason: String)`; reason is a Host-owned code from timedOut/cancelled/gitFailed/identityChanged, never raw stderr. Strings maps these codes to localized text.

- [ ] Add tests using controlled fake executables and disposable HOME/config: exact argv preservation (`$(...)`, backticks, leading-dash filenames), simultaneous stdout/stderr drain beyond pipe capacity, nonzero exit, output cap, deadline, cancellation, process reaping and two-child concurrency. Assert sentinel files are never created from argument text, `peakChildren <= 2`, and cancellation leaves no owned running child/descriptor.
- [ ] Add `inheritedRepositoryEnvironmentCannotRetargetCommand` with disposable repositories A/B and distinctive changes: request A while inherited Git directory/worktree/index/object/namespace or inline `core.worktree` overrides point at B. Exercise overrides independently and together; assert resolved root/status/diff belong to A and B's files, index and refs are unchanged. Reuse this fixture in G2 service tests and W2 mutation tests so preflight and execution cannot use different environments.
- [ ] Observe RED: `swift test --filter GitCommandRunnerTests`.
- [ ] Implement bounded subprocess ownership off MainActor and PTY queues using existing low-level process patterns where appropriate; do not build a generic process framework. Apply the environment policy above before adding launch-local overrides (`GIT_TERMINAL_PROMPT=0`, `GIT_PAGER=cat`, `GIT_OPTIONAL_LOCKS=0`); use the same policy for all subsequent repository-service commands and never alter global Git config. Cleanup errors remain observable.
- [ ] Observe GREEN; commit `feat(git): add bounded repository command runner`.

## Task G2: typed status and diff queries

**Files:** Create Core `Sources/MuxHavenCore/Repository/RepositorySnapshot.swift`, Host `Sources/MuxHavenHost/Repository/{GitStatusParser,RepositoryService}.swift`; reuse G1's RepositoryProblem and modify Core `Grouping/RepositoryResolver.swift` only for HeadState Codable conformance; create Core `Tests/MuxHavenCoreTests/RepositoryContractTests.swift` and Host `Tests/MuxHavenHostTests/{GitStatusParserTests,RepositoryServiceTests}.swift`. All paths are under their existing `Packages/MuxHavenCore` or `Packages/MuxHavenHost` roots.

**Interfaces:** Core `RepositorySnapshot`, `GitFileChange`, `GitDiffSide`, `GitDiffPreview`, `RepositoryProblem` have the fields/cases defined in design §6. Host `public actor RepositoryService` exposes `snapshot(at directory: String) async throws -> RepositorySnapshot` and `diff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview`. It owns G1; keep file/path decisions out of views. GitFileChange remains one destination-path entry, even when both staged and unstaged.

- [ ] Write NUL-parser regressions for normal/staged/unstaged/both/untracked/unmerged/rename/deletion/submodule entries, newline/quote/pathspec characters, malformed records, invalid UTF-8 and >10,000 entries. Assert rename source/destination are preserved, unique changed count does not double-count and invalid data never yields a clean result. Use temporary real repos for unborn/detached HEAD, staged+unstaged edits and files deleted after snapshot. Reuse G1's conflicting-environment two-repo fixture through snapshot/diff, asserting both identity and content belong to requested A and B is unchanged. Ensure external-diff/textconv sentinel commands do not execute.
- [ ] Observe RED: `swift test --filter 'RepositoryContractTests|GitStatusParserTests|RepositoryServiceTests'`.
- [ ] Implement design §6 commands and canonical root resolution. Use `--literal-pathspecs` plus `--` and no ext-diff/textconv/color; status uses `--no-optional-locks`. Validate the requested path belongs to a currently observed change in that worktree and reject traversal/absolute input. Untracked files are listed without a fake diff; binary/large/changed files produce honest limited states. Cap preview text at 256 KiB.
- [ ] Bound encoded repository response bodies to 384 KiB before RPC wrapping. If status or escaped diff exceeds that cap, return RepositoryProblem.tooLarge or a smaller explicitly truncated preview; never pass an oversized ordinary message to HostSocket. Keep this separate from the 2 MiB subprocess-read bound.
- [ ] Observe GREEN with parser/service tests and `RepositoryResolverTests`; commit `feat(git): expose typed local changes and bounded diffs`.

## Task G3: compatible Host RPC and failure isolation

**Files:** Modify `Packages/MuxHavenCore/Sources/MuxHavenCore/RuntimeBuildIdentity.swift`; Host `TerminalHost.swift`, `LocalTerminalHost.swift`, `Persistence/PersistentTerminalHost.swift`, `Service/{HostWire,HostRPCServer,HostRPCChannel,RemoteTerminalHost}.swift`; create Host `Tests/MuxHavenHostTests/RepositoryRPCTests.swift`; extend existing `RuntimeIdentityTests.swift` and `HostDiscoveryCompatibilityTests.swift`.

**Interfaces:** Add `TerminalHost.repositorySnapshot(at:)`/`repositoryDiff(at:path:side:)` from design §6 with unsupported defaults. Add optional `repositoryRevision: Int?` to HostHello and HostRuntimeInfo, supported = 1, absent = 0. New operations/reply cases are `repositorySnapshot(String)`, `repositoryDiff(String,String,GitDiffSide)`, corresponding typed bodies and `repositoryFailure(RepositoryProblem)`. Keep wire version 1 and old operations unchanged. LocalTerminalHost owns one RepositoryService; PersistentTerminalHost forwards rather than doing subprocess work on its own actor.

- [ ] Write new-client/old-Host and old-client/new-Host tests. Assert an absent capability sends no unknown operation, gives update guidance, and leaves the existing terminal usable. Test wrong generation/expired request, missing Git, response limit, timeout, cancellation and a concurrent busy PTY; after a domain failure, a subsequent session list/input still succeeds. Check full encoded reply ≤512 KiB and no repository body requires the large presentation-snapshot allowance.
- [ ] Observe RED: `swift test --filter 'RepositoryRPCTests|RuntimeIdentityTests|HostDiscoveryCompatibilityTests'`.
- [ ] Implement capability gating on both sides, typed error replies and cancellable read-request ownership on the existing channel. The new read helper uses request IDs, sends cancellation for its own request and removes its pending timeout/continuation; server cancellation stops/reaps that owned read and returns a typed cancelled result. Do not change terminal-create/recover cancellation semantics. Add no automatic retry of repository operations. Do not increase HostSocket limits; repository requests/queued work are bounded, and normal socket-congestion protection remains unchanged. Do not make repository failures close a healthy transport.
- [ ] Observe GREEN plus existing `HostRPCTests|TerminalConnectionTests|HostedTerminalLifecycleTests`; commit `feat(host): serve repository queries with compatibility gates`.

## Task G4: Changes sheet and editor handoff

**Files:** Create Mac `RepositoryReviewModel.swift`, `AppModel+RepositoryReview.swift`, `Views/ChangesPanel.swift`, `Views/ReadOnlyDiffView.swift`, `ExternalEditor.swift`; modify `Views/MainWindowToolbar.swift`, `ContentView.swift`, `QuickSwitchModel.swift`, `Views/SettingsView.swift`, `Strings.swift`, both localizations and Core `Preferences.swift`; create Mac `Tests/MuxHavenMacTests/{RepositoryReviewModelTests,ExternalEditorTests}.swift`; extend Preferences/Localization tests and Q3's `QuickSwitchPanelTests.swift`; update native source inventory and README.

**Interfaces:** `@MainActor RepositoryReviewModel` owns selected terminal/worktree, snapshot/diff request generation and tasks. `ExternalEditor.open(directory: URL, bundleIdentifier: String) async throws` uses NSWorkspace open configuration. Preferences adds `externalEditorBundleIdentifier: String? = nil`; select an installed editor app in Settings, re-resolve its bundle identifier on use, show missing-app errors. Add `.showChanges` to the existing quick-action enum; toolbar/action requires a current session/repository.

- [ ] Write RED tests for A→B→A response races, files disappearing, stale refresh, unknown Host capability, non-repository folders, missing editor, preference-save failure and cancelled sheet restoring the terminal responder. Extend Q3's single-sheet tests: Changes blocks quick-switch opening, launch/recovery blocks Changes, and `.showChanges` dismisses quick switch before presenting Changes without submitting recovery or PTY input. Assert a late A response cannot populate B and editor-open receives the canonical worktree URL with no shell. Legacy preferences decode nil; both locales resolve summaries, truncation/conflict/error states. Saving the editor choice reports failure and does not silently claim persistence.
- [ ] Run `swift test --filter 'RepositoryReviewModelTests|ExternalEditorTests|QuickSwitchPanelTests|PreferencesTests|LocalizationTests'` and inspect failures before implementation.
- [ ] Implement open/manual/visible-sheet-activation refresh with 250 ms event coalescing, one current UI request per kind, bounded NSTextView diff and file-list summaries. Cancel unused read work, validate generation before applying results, and keep sidebar grouping/branch refresh independent. No refresh loop when the sheet is closed. Actions reveal/open untracked or oversized files without reading them into the transcript.
- [ ] Observe focused GREEN; run full `swift test`, `swift build`, `swift build --product MuxHavenMac` and affected native inventory/packaging checks with running-bundle safeguards. Exercise real disposable repositories, staged/unstaged/binary/untracked/conflicted files, large output, both IMEs and simultaneous terminal output; compare phase 2 latency budgets.
- [ ] Create `docs/superpowers/reports/2026-10-27-workspace-04-git-review-acceptance.md` with actual evidence; review and commit `feat(mac): add local changes review and editor handoff`.
