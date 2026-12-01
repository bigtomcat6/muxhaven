# Worktree-aware Launch Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans for native execution, or superpowers:subagent-driven-development if the user selects delegation. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Launch an existing harness/shell in the current directory, a verified existing worktree, or a newly created worktree with a new local branch.

**Architecture:** Reuse phase 4's Host repository service and bounded Git runner, then feed the returned canonical directory into the current host.create flow. Keep worktree preparation and terminal creation as separate results with explicit partial-failure handling. Existing Host persistence continues to own the resulting terminal.

**Tech Stack:** Swift 6, Core Codable contracts, system Git, existing Host RPC and launch panel, SwiftUI/AppKit, Swift Testing.

**Spec:** [Workspace design §§2,6–8](../specs/2026-10-27-workspace-improvements-design.md); [master](2026-10-27-workspace-improvements.md). Depends on G1–G4; integrates its quick action with Q3.

**Execution checkpoint, 2026-10-30:** W1–W4 implementation and automated integration executed under user authorization; native/provider/physical/performance acceptance remains PARTIAL. The original task checklist is retained as the approved brief; see the [acceptance report](../reports/2026-10-27-workspace-05-worktree-launch-acceptance.md).

## Global Constraints

- SwiftPM tools 6.2, Swift 6 language mode, macOS 26+, Apple Silicon.
- Core stays Foundation-only; Host stays free of SwiftUI/AppKit.
- No new third-party dependencies. Use system Git through explicit argv, not shell command interpolation.
- Preserve existing sessions, global harness/shell configuration, notify chains, ingress permissions, generation checks and bounded streams.
- Source identifiers, comments and committed documentation are English. User-facing copy uses Strings and both en/zh-Hans localizations.
- No force, automatic fetch/merge/prune/removal, copying of dirty/ignored files, setup-script system or conversation fork. Keep firstPromptSupported false.

## Review Focus

- Common repository grouping must retain independent worktree/branch identity: W1/W4.
- A path/branch checked earlier may change before Git executes; preflight never permits force/overwrite: W2.
- Same operation ID cannot create twice or accept different parameters; restart/disconnect must not silently replay a mutation: W2.
- Cancellation/replacement after preparation cannot launch into a newer panel or remove dirty files: W3/W4.
- New GUI with a phase-4 Host has repositoryRevision=1 but no worktreeRevision; normal launch/Git review must still work: W1/W3.

## Task W1: worktree contracts, enumeration and capability

**Files:** Create `Packages/MuxHavenCore/Sources/MuxHavenCore/Repository/WorktreeCreation.swift`, `Packages/MuxHavenHost/Sources/MuxHavenHost/Repository/GitWorktreeParser.swift`; extend G2 Core repository contracts/HeadState use, `RepositoryService.swift`, `TerminalHost.swift`, `LocalTerminalHost.swift`, `Persistence/PersistentTerminalHost.swift`, Core `RuntimeBuildIdentity.swift`, Host `Service/{HostWire,HostRPCServer,RemoteTerminalHost}.swift`; create `Packages/MuxHavenHost/Tests/MuxHavenHostTests/GitWorktreeTests.swift` and extend `RepositoryRPCTests.swift`.

**Interfaces:** `GitWorktree` fields: `path: String`, `branch: String?`, `commit: String?`, `isBare/isDetached/isLocked/isPrunable: Bool`. `WorktreeCreation`: `sourceDirectory/destination/newBranch/baseCommit: String`. RepositoryService adds `worktrees(at directory: String) async throws -> [GitWorktree]`. TerminalHost exposes the same method with an unsupported default. Add optional `worktreeRevision: Int?`, supported=1, absent=0, gating enumeration and mutation independently of repositoryRevision. Phase 4 Hosts do not claim this capability.

- [ ] Write parser tests using `git worktree list --porcelain -z` synthetic records, including NUL-separated blank-record boundaries, spaces/newlines/Unicode, main/linked/detached/bare/locked/prunable entries and missing required fields. Add real disposable linked-worktree enumeration from a subdirectory; resolve each listed usable path with the existing RepositoryResolver, then assert those RepositoryInfo values share commonDirectory and have distinct gitDirectory values, with the expected independent branches. Do not add identity fields to GitWorktree merely for this assertion; unusable entries retain their explicit flags/errors. Cap enumeration at 1,000 entries and the G2 encoded-body limit.
- [ ] Observe RED: `swift test --filter 'GitWorktreeTests|RepositoryRPCTests'`.
- [ ] Implement NUL parsing and canonical-root enumeration through G1. Handle unavailable Git features explicitly; never fall back to whitespace/newline splitting. Mark unusable entries rather than pruning/repairing them. Gate requests before sending unknown operations to an older Host.
- [ ] Observe GREEN including old-Host fixtures; commit `feat(git): list worktrees through an explicit Host capability`.

## Task W2: bounded creation, races and operation identity

**Files:** Create `Packages/MuxHavenHost/Sources/MuxHavenHost/Repository/WorktreeCreationService.swift`; extend `RepositoryService.swift`, `TerminalHost.swift`, `LocalTerminalHost.swift`, `Persistence/PersistentTerminalHost.swift`, `Service/{HostWire,HostRPCServer,HostRPCChannel,RemoteTerminalHost}.swift`; create Host tests `WorktreeCreationTests.swift` and `WorktreeOperationTests.swift`, extend `RepositoryRPCTests.swift`, reusing `Support/GitRepositoryFixture.swift`.

**Interfaces:** `RepositoryService.createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree`; matching TerminalHost method with an unsupported default. New wire request/body are `createWorktree(WorktreeCreation)` and `worktree(GitWorktree)`, using HostRequest.id as operationID. WorktreeCreationService owns request validation, bounded operation cache and G1 mutation execution. Same generation/ID/identical payload joins; same ID/different payload throws invalidRequest. HostRPCChannel must compare all WorktreeCreation fields before coalescing pending worktree requests; a different payload is rejected locally, not joined to another caller's success. The Host cache independently validates equality for requests arriving over different connections or after a reply. Keep existing terminal-create/recovery semantics unchanged. Maximum 128 retained mutations; completed retention 120 seconds, never expire an active operation.

- [ ] Write real-repository tests with disposable HOME/config and no user hooks/filters: explicit local branch/base OID success; dirty source remains byte-for-byte unchanged and dirty/untracked/ignored files are not copied; invalid/ref-option-like branch, unborn source, nonexistent base, existing destination, missing/unwritable parent, bare source and branch-in-use fail before destructive work. Reuse G1's A/B fixture with inherited Git overrides pointing at B: preflight and mutation must target requested A, register the new worktree only there, and leave B's files/index/refs unchanged. Race a destination/branch creation after preflight; assert no force or overwrite and no root checkout change.
- [ ] Add exact argv/correlation tests: `worktree add -b <branch> -- <path> <oid>`; pin baseCommit through Git verification before mutation, not a moving branch name. Test a changed source/parent identity before launch, native checkout failure, cancellation/timeout after partial creation, repeated IDs, different payload reuse, cache bound, two concurrent requests for the same destination, lost reply and Host-generation change. Assert `mutationInvocationCount == 1` for duplicate identical IDs and no retry on a changed generation.
- [ ] Add `clientRejectsDifferentPayloadBeforeCoalescing` in RepositoryRPCTests using the production RemoteTerminalHost/HostRPCChannel path: hold the first mutation pending, issue the same ID/generation with different arguments on the same connection, and assert invalidRequest, no second transmission/mutation and no success replay to that caller. Identical concurrent arguments join exactly once. Also test different-payload reuse through another connection and after completion at the Host cache; a rejected request must leave the original operation and subsequent list/input usable.
- [ ] Observe RED: `swift test --filter 'WorktreeCreationTests|WorktreeOperationTests|RepositoryRPCTests|GitCommandRunnerTests'`.
- [ ] Implement validation with Git's ref rules and verified commit OID, canonical source/root/parent checks, G1's isolated child environment, non-existing destination and no force/-B. Use G1's 60-second deadline; only this RPC gets a 90-second client deadline. Recheck exact operation payload before both client coalescing and Host cache joining. Git owns atomic branch/path refusal; do not promise that preflight removes every external race.
- [ ] Keep mutation ownership in the Host across GUI disconnection. Preserve created/partial paths and branches on any later failure; report partialCreation with the attempted destination and a safe reason. Re-list before retrying an ambiguous result. After Host restart, discard old generation authority and never auto-replay a request. Do not add a cleanup journal or automatic branch/worktree deletion.
- [ ] Observe GREEN; inspect owned-child and operation-cache cleanup. Commit `feat(git): create worktrees with bounded operation ownership`.

## Task W3: launch modes and safe handoff

**Files:** Modify Core `LaunchRequest.swift`, Mac `AppModel+Organization.swift`, `Views/LaunchPanel.swift`, `QuickSwitchModel.swift`, `Strings.swift` and both localizations; create Core `Repository/LaunchLocation.swift`, Mac `AppModel+WorktreeLaunch.swift`, `WorktreeLaunchModel.swift`; extend Core `LaunchRequestTests.swift`; create Mac `WorktreeLaunchTests.swift` and extend `LaunchCancellationTests.swift`, `OpenCodeConfigurationModelTests.swift`, `SessionOrderTests.swift`.

**Interfaces:** `LaunchLocation: Equatable, Sendable` has `.currentDirectory`, `.existingWorktree(path: String)`, `.newWorktree(WorktreeCreation)`; LaunchRequest adds `location: LaunchLocation = .currentDirectory`. ValidatedLaunch carries it without claiming filesystem preflight succeeded. `WorktreeLaunchModel` owns mode, source, selected worktree, explicit branch, pinned base commit, destination and presentation generation. Add quick action `.newWorktree`; close quick switch before presenting launch.

- [ ] Write tests showing the old initializer/normal-folder launch still works; existing worktree selection is revalidated against the current source repository; unavailable capability disables only new worktree modes. Validate harness/config/workspace choices before mutation. Assert `.firstPrompt == nil` in created startup, even after the mode changes.
- [ ] Add a delayed fake repository boundary and use the real AppModel launch flow: cancel before preparation creates nothing; dismiss/replace the panel while Git finishes cannot call host.create; successful prepare + failed terminal launch preserves the returned worktree and offers explicit reuse; successful late terminal creation follows the existing cancellation ownership and cannot dismiss a replacement panel. Preserve OpenCode configuration and workspace/manual-order metadata.
- [ ] Observe RED: `swift test --filter 'WorktreeLaunchTests|LaunchRequestTests|LaunchCancellationTests|OpenCodeConfigurationModelTests|SessionOrderTests'`.
- [ ] Implement Current/Existing/New controls in the existing panel. Require a user-entered branch, verified local base and editable sibling destination suggestion. No account-specific branch prefix is hardcoded. Show current session count for an existing worktree. Once mutation starts, disable the panel's Cancel button and show progress; window disappearance still invalidates the generation and prevents later terminal launch.
- [ ] After successful preparation or a replayed result, check panel/task generation and re-list to verify the path is still a registered worktree of the same canonical repository, then create the terminal in that directory through the existing code. Recheck panel generation after the re-list. On failure preserve the worktree, show its destination and explicit re-list/reuse actions; no silent retry or rollback. For normal create cancellation, end only that newly created terminal as current behavior requires. Never end a pre-existing session in a reused worktree.
- [ ] Observe GREEN plus localization/grouping tests and the selected integrated baseline's `WorkspaceLaunchDirectoryTests` (empty claimed-workspace launches must still use their verified repository); commit `feat(mac): launch tasks in existing or new worktrees`.

## Task W4: end-to-end isolation, persistence and acceptance

**Files:** Create `Packages/MuxHavenHost/Tests/MuxHavenHostTests/WorktreeLaunchIntegrationTests.swift`; extend existing `PersistentTerminalHostTests.swift`, `HostRPCTests.swift`, Core `RepositoryResolverTests.swift` and Mac launch tests; update native source inventory/README and create `docs/superpowers/reports/2026-10-27-workspace-05-worktree-launch-acceptance.md` after execution.

- [ ] Write/observe RED for the complete production service/RPC/create chain using controlled shell processes: source + two worktrees keep distinct files/HEADs, share only grouping identity, retain the configured harness metadata, and surviving terminals remain live after GUI attachment disconnect. Use temporary store/socket paths and clean only test-owned processes/repositories.
- [ ] Implement only gaps exposed by those regressions; observe GREEN with `swift test --filter 'WorktreeLaunchIntegrationTests|PersistentTerminalHostTests|HostRPCTests|RepositoryResolverTests|WorktreeLaunchTests'`.
- [ ] Run full `swift test`, `swift build`, `swift build --product MuxHavenMac`, affected native-inventory tests and `bash scripts/app/test-build-app.sh` when safe. Before rebuilding its bundle, quit that candidate app and use its `--stop-if-idle` only when authorized; honor refusals and do not force a busy Host to exit.
- [ ] Native acceptance: create Current/Existing/New shell sessions, then verified harness launches under their operator rules; exercise spaces/Chinese paths, invalid/occupied branch, destination race, slow checkout, GUI close/reopen, launch failure, both IMEs and phase-4-Host compatibility. Confirm worktree preparation does not violate phase 2 input-latency budgets while another PTY is busy. Verify the app displays local file isolation without claiming port/process/service isolation.
- [ ] Record exact App/Host identities, automated/native/provider evidence, retained partial outcomes and remaining human acceptance. Review the integrated five-phase result and create the master acceptance report only from executed evidence. Commit `docs(worktree): record launch isolation and lifecycle acceptance`.
