# OpenCode v2.1.4 Compatibility Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task after written review and execution-method selection. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** Support the local OpenCode 2.1.4 TUI, including configuration, reliable
status and explicit recovery, while retaining v1 and preserving existing terminals.

**Architecture:** Select a small verified launch profile for the actual executable.
Use a launch-local TUI plugin and native private server for v2; retain the existing
v1 bridge/SSE path. Normalize both through the existing Host state and presentation
contracts, with additive Host capability and recovery provenance fields.

**Tech Stack:** Swift 6, SwiftPM 6.2, macOS 26+, Foundation, existing SQLite,
dependency-free embedded JavaScript, node:test, Python standard-library smoke tools.

**Spec:** [OpenCode v2.1.4 compatibility design](../specs/2026-10-27-opencode-v2-compatibility-design.md)

## Global Constraints

- Swift 6 language mode, SwiftPM tools 6.2, macOS 26.0 minimum, Apple Silicon.
- Core remains Foundation-only; Host remains free of SwiftUI/AppKit.
- No new third-party dependencies or global user configuration writes.
- Host owns PTYs and canonical screens; clients consume existing presentation data.
- TerminalSessionID identifies a terminal lifetime; HarnessSessionID identifies an OpenCode conversation.
- Existing terminals, launch scripts and running Host executables are never migrated or hot-replaced.
- Success requires an observed, attributed root conclusion; idle, silence, disconnect and process exit are not success.
- Current activity, monitoring health, pending requests and the previous turn result remain distinct.
- Source identifiers, comments and committed documentation are English; GUI copy uses Strings and both localizations.
- This work does not authorize installation, Host replacement, global OpenCode service changes or release.

The pinned target is upstream `v2.1.4` / `68bc26b7da1990ce10ffecfbc1e09eb13aa5d824`.
The user selected installed v1.19.4 as the native v1 regression target in place of a separate v1.19.3 run. Check every task against the spec, rather
than interpreting this plan as permission to broaden version or transport support.

## Review Focus

- An inherited CLI overlay in a tool-spawned OpenCode must not impersonate the parent TUI; Task 3 tests PID attribution.
- A slow runtime probe must not expand the legacy 250 ms helper deadline or outlive cancellation; Task 1 tests both bounds.
- CLI arrays, relative plugin entries and disable directives must survive injection; Task 2 tests effective-list preservation.
- A live plugin with a dead upstream stream must report monitoring loss without inventing a result; Task 4 tests transport freshness.
- A session older than the latest 100 entries, or present only in a leftover v1 table, must not be falsely recovered/created; Task 5 tests exact identity.

## File structure and preparation

Only the two documentation files are delivered by the preparation turn. Before
implementation, inspect the branch and all changes again. The source baseline was
`f261989`; legacy recovery, its model/resources and HostRPCChannel are being changed
separately. Base execution on their reviewed integration, retaining their tests.
Use an isolated checkout at execution time; do not move the active dirty checkout,
copy private captures, or stage unrelated files. No baseline test or build is run
against a loaded personal bundle merely to prepare this plan.

| Unit | Owning files / responsibility |
| --- | --- |
| Shared profile/provenance | New Core `OpenCodeLaunchProfile.swift`; existing `OpenCodeResumeContext.swift`, `ShellIntegrationEvent.swift`, `OpenCodeBridgeSnapshot.swift`, `RuntimeBuildIdentity.swift`. |
| Runtime and config boundary | New Ingress `OpenCodeRuntime.swift`, `OpenCodeVersionProbe.swift`, `OpenCodeCLIConfiguration.swift`, `OpenCodePluginDirectory.swift`; existing `OpenCodeBridgeLaunch.swift`, `PrivateRuntimeFile.swift`, `HarnessLaunchArguments.swift`. |
| Launch wiring | Existing Host `Harness/HarnessAdapter.swift`, `LocalTerminalHost.swift`, `Terminal/HostedTerminal.swift`, `ShellIntegration/ZshIntegration.swift`, `Status/TerminalStatusRouter.swift`; `Apps/MuxHavenHook/main.swift`. |
| Service compatibility | Existing Host `Service/HostWire.swift`, `Service/HostRPCServer.swift`, `Service/RemoteTerminalHost.swift`, and runtimeInfo providers; preserve HostRPCChannel's independent fixes. |
| v2 observations | Existing Ingress `OpenCodeBridgeScript.swift`, Host `Harness/OpenCodeBridgeState.swift`; production-script tests in `scripts/opencode-bridge/bridge.test.mjs`. |
| Recovery | Existing/WIP Host `Harness/OpenCodeRecovery.swift`, `Harness/OpenCodeRecoveryMetadata.swift`, `Persistence/PersistentTerminalHost+Recovery.swift`; new Core `OpenCodeRecoveryProposal.swift`; Mac recovery model/form. |
| Copy and assembly | `Apps/MuxHavenMac/Strings.swift`, both `Resources/*/Localizable.strings`, `scripts/app/resource-check.swift`, `release/MuxHaven.xcodeproj/project.pbxproj`. |
| Acceptance | Existing `scripts/opencode-bridge/real-smoke.py`; new `scripts/opencode-bridge/README.md`, `scripts/opencode-bridge/tests/test_real_smoke.py`; README and a new dated acceptance report. |

New Swift files must be added to the owning native target's source inventory in
the task that creates them. Enumerated Create paths below are proposed files;
Modify paths refer to existing files or the separately reviewed legacy-recovery
files identified above. Keep helpers near their owning boundary.

## Task 1: Runtime profiles and bounded version discovery

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/OpenCodeLaunchProfile.swift`
- Create: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeRuntime.swift`
- Create: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeVersionProbe.swift`
- Create: `Packages/MuxHavenIngress/Tests/MuxHavenIngressTests/OpenCodeVersionProbeTests.swift`
- Modify: `Apps/MuxHavenHook/main.swift` (new bounded command dispatch only)
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/HookExecutableTests.swift`
- Modify: `release/MuxHaven.xcodeproj/project.pbxproj`

**Interfaces:**
- Produce Core `enum OpenCodeLaunchProfile: String, Codable, Sendable { case v1, v2_1_4 }`.
- Produce public Ingress `OpenCodeRuntime: Equatable, Sendable` with `executable: URL`, `version: String?`, `profile: OpenCodeLaunchProfile?`.
- Produce `OpenCodeRuntime.classify(executable: URL, versionOutput: String) -> OpenCodeRuntime`.
- Produce `OpenCodeVersionProbe.read(executable: URL, environment: [String: String], workingDirectory: String, until: ContinuousClock.Instant) throws -> OpenCodeRuntime`.

- [x] **Write `classifiesPinnedAndLegacyVersions` and owned-process regression tests.**
  Include these assertions through the production classifier:

  ```swift
  #expect(OpenCodeRuntime.classify(executable: binary, versionOutput: "1.19.4\n").profile == .v1)
  #expect(OpenCodeRuntime.classify(executable: binary, versionOutput: "opencode v2.1.4\n").profile == .v2_1_4)
  #expect(OpenCodeRuntime.classify(executable: binary, versionOutput: "opencode v2.1.5\n").profile == nil)
  #expect(OpenCodeRuntime.classify(executable: binary, versionOutput: "0.0.0-beta-19507\n").profile == nil)
  ```

  Add bare `2.1.4`, v1.19.3, malformed/multiple answer lines, 16 KiB overflow,
  a sleeping executable, cancellation, replaced executable identity, path spaces/
  quotes/Unicode, and a fake CLI that records exact argv/environment. Assert no
  lookup of a second PATH binary, no stdin inheritance and no leftover owned child.
  A legacy helper query must retain its 250 ms watchdog; the new command is bounded
  by 3 seconds, with the probe itself capped at 2 seconds.
- [x] **Observe RED.** Run `swift test --filter 'OpenCodeVersionProbeTests|HookExecutableTests'`;
  verify failure is missing production behavior rather than a broken fixture.
- [x] **Implement the interfaces and new command budget.** Reuse the existing
  bounded spawn/read/reap patterns without moving process work onto MainActor or
  widening the legacy helper handler. Preserve cancellation and executable identity.
- [x] **Observe GREEN and check inventory.** Run the focused tests and
  `python3 -B -m unittest discover -s scripts/release/tests -p test_native_project.py -v`.
- [x] **Commit only Task 1 files:** `feat(opencode): identify supported native runtimes`.

## Task 2: Scoped v2 CLI configuration and private plugin directories

**Files:**
- Create: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeCLIConfiguration.swift`
- Create: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodePluginDirectory.swift`
- Create: `Packages/MuxHavenIngress/Tests/MuxHavenIngressTests/OpenCodeCLIConfigurationTests.swift`
- Create: `Packages/MuxHavenIngress/Tests/MuxHavenIngressTests/OpenCodePluginDirectoryTests.swift`
- Modify: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeBridgeLaunch.swift`
- Modify: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/PrivateRuntimeFile.swift`
- Modify: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/HarnessLaunchArguments.swift`
- Modify: `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/HarnessAdapter.swift`
- Test: `Packages/MuxHavenIngress/Tests/MuxHavenIngressTests/OpenCodeBridgeLaunchTests.swift`
- Modify: `release/MuxHaven.xcodeproj/project.pbxproj`

**Interfaces:**
- Consume Task 1 profile/runtime.
- Produce `OpenCodeCLIConfiguration.overlay(environment: [String: String], workingDirectory: URL, pluginDirectory: URL) throws -> String`; output is bounded inline JSON, with no filesystem mutation.
- Produce public `OpenCodePluginDirectory: Equatable, Sendable` with `url: URL`, `source: Data`.
- Add optional `pluginDirectory: OpenCodePluginDirectory? = nil` to `HarnessLaunchArguments.Result` and `HarnessLaunch`, retaining existing initializer defaults.
- Add package `IngressDirectory.writeOpenCodePlugin(_ artifact: OpenCodePluginDirectory, until: ContinuousClock.Instant) throws` for the fixed immediate-child/tui.js shape.
- Extend `OpenCodeBridgeLaunch.prepare` with `profile: OpenCodeLaunchProfile = .v1`, retaining the v1 result and adding the optional directory artifact.

- [x] **Write failing configuration and filesystem tests.** `preservesEffectivePluginList`
  asserts that inherited inline arrays replace global arrays before the bridge is
  appended, including an explicit `[]`. Also assert nested unrelated inline fields,
  JSONC input, options, disable/re-enable order, correct relative path bases, missing
  global config, invalid/unreadable explicit input, and over-budget rejection.
  `writesOnlyPrivateTUIEntry` asserts mode 0700/0600, no server entry, fresh launch
  IDs and unchanged source files. Inject symlink/hard-link/directory-swap races,
  an outside-runtime URL, write failure and partial cleanup; a replacement inode
  must remain untouched. Existing v1 overlay tests must keep their expectations.
- [x] **Observe RED.** Run `swift test --filter 'OpenCodeCLIConfigurationTests|OpenCodePluginDirectoryTests|OpenCodeBridgeLaunchTests'`.
- [x] **Implement the interfaces.** Read only the CLI plugin list needed to preserve
  merging; do not import or rewrite provider configuration. Keep the existing flat
  writer's constraints. Use one fixed directory writer and identity-pinned cleanup,
  propagating preparation errors for managed v2 launches.
- [x] **Observe GREEN.** Repeat focused tests and the native source inventory check.
- [x] **Commit only Task 2 files:** `feat(opencode): prepare private v2 TUI plugins`.

## Task 3: Version-aware launch wiring and old-Host compatibility

**Files:**
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/ShellIntegrationEvent.swift`
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/OpenCodeResumeContext.swift`
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/RuntimeBuildIdentity.swift` (capability field, not status bump yet)
- Modify: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/HarnessLaunchArguments.swift`
- Modify: `Apps/MuxHavenHook/main.swift`
- Modify: Host `Harness/HarnessAdapter.swift`, `LocalTerminalHost.swift`, `Terminal/HostedTerminal.swift`, `ShellIntegration/ZshIntegration.swift`, `Status/TerminalStatusRouter.swift`
- Modify: Host `Service/HostWire.swift`, `Service/HostRPCServer.swift`, `Service/RemoteTerminalHost.swift`, plus `LocalTerminalHost.swift` and `Persistence/PersistentTerminalHost.swift` runtimeInfo providers
- Modify: `Apps/MuxHavenMac/Strings.swift`, both localization tables, `scripts/app/resource-check.swift`
- Test: Ingress `HarnessLaunchArgumentsTests.swift`; Host `AdapterLaunchTests.swift`, `HookExecutableTests.swift`, `HostRPCTests.swift`, `RuntimeIdentityTests.swift`, `NativeOpenCodeRetentionTests.swift`
- Create: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/OpenCodeV2LaunchTests.swift`

**Interfaces:**
- Consume Tasks 1/2 and pass the probed runtime into argument generation; no v2 path may use its default v1 profile.
- Add `HarnessLaunchArguments.make(..., openCodeProfile: OpenCodeLaunchProfile = .v1)` while retaining existing call-site defaults.
- Add `ShellIntegrationEvent.openCodeStartV2(context: OpenCodeLaunchContext)`; v1 event and helper output remain unchanged.
- Add optional `OpenCodeLaunchContext.profile`, `reportedVersion`, `databaseOverride` fields and backward-compatible init defaults. Capture only nonsecret provenance.
- Add optional `openCodeLaunchRevision: Int?` to `HostHello` and `HostRuntimeInfo`; candidate value is 2, absent is legacy. Remote managed OpenCode create/recover requires 2 before sending the operation.
- `opencode-launch-v2 <absolute executable> -- <original argv>` produces the exact fixed-field NUL receipt specified in design section 6.

- [x] **Write failing two-path and compatibility tests.**
  `v2LaunchHasNoLegacyPort` asserts exactly one standalone flag, v2 CLI environment,
  and a bridge-only start event for direct and zsh launches. `v1LaunchKeepsLegacyTransport`
  asserts existing port, overlay and SSE behavior. `helperReceiptIsData` rejects
  malformed headers/NULs, preserves quoted argv and accepts only fixed config keys.
  Parameterize pass-through tests for help/version, every subcommand, explicit
  server, background/subshell, unknown flags and a prompt/directory named `serve`.
  Assert that an old helper cannot trigger v1 flag injection into v2, and that a
  recognized runtime's configuration/artifact failure aborts rather than silently
  launching with the default service. Include the runtime version in the receipt.
  `descendantCannotReuseParentBridge` checks the exec trampoline's PID environment;
  native TUI PID matches, while an inheriting child is rejected.
  `oldHostPreservesAttachmentsButRefusesNewManagedOpenCode` decodes an old hello,
  proves attach/input/resize/detach and other launches still work, and verifies no
  create/recover request or service-update action is sent for the gated operation.
  A shell-record recovery through an old Host remains outside the OpenCode gate.
- [x] **Observe RED.** Run `swift test --filter 'OpenCodeV2LaunchTests|HarnessLaunchArgumentsTests|AdapterLaunchTests|HookExecutableTests|HostRPCTests|RuntimeIdentityTests|NativeOpenCodeRetentionTests'`.
- [x] **Implement equivalent launch paths.** Probe asynchronously before HostedTerminal
  initialization; supply the same profile/environment to either path. Execute the
  exact receipt executable using the non-login PID trampoline. Preserve user's
  original argv and selected config. Start v2 bridge-only routing, with no dummy
  port or v1 SSE fallback. Keep wire version 1 and old functions/terminals intact.
  Map failure categories through Strings in English and Simplified Chinese; use
  the existing explicit Host update instructions without triggering that action.
- [x] **Observe GREEN.** Repeat focused tests; exercise the actual Strings resolver
  through the packaging checks in Task 7. No personal Host is used for these tests.
- [x] **Commit only Task 3 files:** `feat(opencode): launch v1 and v2 through explicit profiles`.

## Task 4: v2 fresh snapshots, event identities and transport health

**Files:**
- Modify: `Packages/MuxHavenIngress/Sources/MuxHavenIngress/OpenCodeBridgeScript.swift`
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/OpenCodeBridgeSnapshot.swift`
- Modify: `Packages/MuxHavenCore/Sources/MuxHavenCore/RuntimeBuildIdentity.swift` (status revision 3)
- Modify: `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeBridgeState.swift`
- Modify: `Packages/MuxHavenHost/Sources/MuxHavenHost/Status/TerminalStatusRouter.swift`
- Modify: `scripts/opencode-bridge/bridge.test.mjs`
- Test: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/OpenCodeBridgeTests.swift`, `OpenCodeActivityHistoryTests.swift`, `RuntimeIdentityTests.swift`

**Interfaces:**
- Preserve `createBridge(configuration)` and the existing v1 entry; v2 setup requires
  exact `api.app.version`, the owner PID and the APIs listed in design section 7.
- Add optional `providerVersion: String?` to `OpenCodeBridgeSnapshot`; v1 revision is
  1, v2 revision is 2. Host ties revision/profile/version to the current launch.
- v2 owns `api.client.event.subscribe({ signal, onActivity })`; no second event
  parser and no health inference from the local report heartbeat.
- IDs are `v2:execution:<start-event-id>` / `v2:event:<conclusion-event-id>`.
  Retain all existing bounds/cadences; upstream freshness is 45 seconds and
  reconnect backoff is 500 ms through 8 seconds. Replay tracking retains at most
  128 session cursors and 512 execution-event IDs per invocation; exhaustion loses
  completeness until a new invocation instead of evicting replay protection.

- [x] **Write failing production-script socket regressions.** Use native-shaped
  `{ id, type, created, data, durable: { aggregateID, seq, version } }` events, with
  no invented executionID. Add `v2DuplicateConclusionHasOneOutcome`, reordered and
  gapped sequence tests, unsupported envelopes/API/version, dummy route, A/B/A,
  same root in two terminals, new child hydration, undefined caches, late replied
  requests and foreign traffic. Assert root success with a child blocker retains
  waiting activity and independent history; form cancellation clears only its ID.
  Cover retry -> step start, all interruption reasons and stale selection work.
  `v2LocalHeartbeatCannotRenewUpstream` advances an injected clock: 15-second
  comment activity keeps the stream healthy, 45 seconds without activity loses
  authority, stream end/error loses it immediately, and a cached connected event
  without onActivity does not establish initial health. Reconnect hydrates before
  authority, cannot replay a missed conclusion, and dispose cancels all workers.
  Replay the same start/conclusion after A/B/A and after reconnect; assert no new
  result. Exhausting replay tracking must lose completeness, not permit a replay.
- [x] **Write failing Swift validation regressions.** Revision-1 v1 decoding remains
  accepted; mismatched v2 launch/version/schema cannot take over. An old lease,
  invalid report or unknown upstream state cannot publish completion.
- [x] **Observe RED.** Run `node --test scripts/opencode-bridge/bridge.test.mjs` and
  `swift test --filter 'OpenCodeBridgeTests|OpenCodeActivityHistoryTests|RuntimeIdentityTests'`.
- [x] **Implement the mapping and reconciliation from design section 7.** Subscribe
  before fresh SDK reads, retain/replay deltas, advance owned-session sequence for every durable
  event, cancel stale hydration and require a fresh observed pair after a gap.
  A v2 bridge failure leaves the PTY alive with explicit monitoring loss. Inject
  clock/sleep only at the external timing boundary so tests need no 45-second wait.
- [x] **Observe GREEN.** Repeat both commands and all existing v1 JavaScript cases.
- [x] **Commit only Task 4 files:** `fix(opencode): validate v2 execution and monitoring evidence`.

## Task 5: Exact v2 recovery with preserved legacy behavior

**Files:**
- Create: `Packages/MuxHavenCore/Sources/MuxHavenCore/OpenCodeRecoveryProposal.swift`
- Modify: Core `OpenCodeResumeContext.swift`
- Modify: Host `Harness/OpenCodeRecovery.swift`, `Harness/OpenCodeRecoveryMetadata.swift`, `Persistence/PersistentTerminalHost+Recovery.swift`
- Modify: Mac `RecoveryFormModel.swift`, `Views/RecoveryForm.swift`, `Strings.swift`, both localization tables
- Test: Host `OpenCodeRecoveryTests.swift`, `OpenCodeLegacyRecoveryTests.swift`, `NativeOpenCodeRetentionTests.swift`; Mac `RecoveryFormModelTests.swift`
- Create: `Packages/MuxHavenHost/Tests/MuxHavenHostTests/OpenCodeV2RecoveryTests.swift`
- Modify: `scripts/app/resource-check.swift`, `release/MuxHaven.xcodeproj/project.pbxproj`

**Interfaces:**
- Consume runtime/profile from Task 1 and optional context provenance from Task 3.
- Produce Core `OpenCodeRecoveryProposal: Equatable, Sendable` with `original: OpenCodeResumeContext`, `resolved: OpenCodeResumeContext`, `requiresRuntimeConfirmation: Bool`, and computed `requiresConfirmation: Bool` (root changed or runtime confirmation required).
- Add `OpenCodeRecovery.proposal(_: OpenCodeResumeContext, executable: URL, configuration: OpenCodeConfigurationReference?) async throws -> OpenCodeRecoveryProposal`.
- Keep `resolve` and `validate` as compatibility entrypoints; validate refuses an
  unresolved child/runtime transition. The form consumes the explicit proposal,
  and Host revalidates the confirmed target before spawning.
- Add `profile: OpenCodeLaunchProfile = .v1` to the metadata reader's `root` method;
  use only fixed v1 `session` or v2 `session_v2` identity queries. v2 obtains the
  path with `debug paths db`, with saved HOME/XDG/OPENCODE_DB restored.

- [x] **Write failing recovery regressions.** `v2ExactLookupIgnoresListLimit` places
  the root behind 101 newer records. `v1LeftoverIsNotV2Identity` puts the target only
  in `session`; assert refusal and zero launch/import/database-write invocations.
  Cover v1 roots and nested-child proposals, v2 children, project/directory mismatch,
  cycles/missing parents, Unicode/absolute POSIX directory encoding, empty legacy
  directory rejection, custom absolute/relative database overrides, non-filesystem
  DB refusal, v2-record/v1-runtime downgrade refusal, cancellation and old Codable
  records. Assert read-only/no creation.
  `runtimeTransitionRequiresConfirmation` presents a v1/unknown -> v2 proposal;
  cancel performs no mutation/launch, confirm revalidates, and missing target is
  never passed to v2 `--session`. A still-live retained terminal is never recovered.
- [x] **Observe RED.** Run `swift test --filter 'OpenCodeV2RecoveryTests|OpenCodeRecoveryTests|OpenCodeLegacyRecoveryTests|RecoveryFormModelTests|NativeOpenCodeRetentionTests'`.
- [x] **Implement the interfaces and confirmation.** On macOS, v2 directoryColumn
  is a TEXT absolute POSIX path; reject empty/foreign-platform paths rather than
  guessing a directory. Retain the existing reader's transaction, 32-ancestor limit,
  2-second SQLite work budget, owner checks and cancellation. Keep native metadata
  subprocess output/deadline bounds. Never read messages or run import/migration.
  Persist resolved provenance only after successful explicit recovery.
- [x] **Observe GREEN.** Repeat focused tests and native source inventory checks.
- [x] **Commit only Task 5 files:** `feat(opencode): verify v2 recovery identities`.

## Task 6: Real-loader smoke tooling and version-specific acceptance procedure

**Files:**
- Modify: `scripts/opencode-bridge/real-smoke.py`
- Create: `scripts/opencode-bridge/README.md`
- Create: `scripts/opencode-bridge/tests/test_real_smoke.py`

**Interfaces:**
- Extend the smoke CLI with required `--opencode <absolute path>` and
  `--expect-version <1.19.3|1.19.4|2.1.4>`; retain `--host <absolute path>`.
- Add `--scenario selection|synthetic-turns`, default selection. Synthetic turns
  use only a loopback fixture model and throwaway files, never inherited accounts.
- The result records versions, executable hashes, Host identity/capability, profile,
  artifact modes, structural observations and owned cleanup; raw data stays private.

- [x] **Write failing offline tooling tests.** Fake only subprocess/HTTP boundaries.
  `refusesUnexpectedRuntimeBeforeHostStart` checks exact version/path and rejects a
  substituted PATH binary. Other cases assert sanitized environment, no default
  Host namespace, no inherited provider credentials, loopback addresses, correct
  v1/v2 seed API selection, no global service commands, private files and cleanup
  on timeout. No offline test launches an installed provider or uses real HOME.
- [x] **Observe RED.** Run `python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v`.
- [x] **Implement tooling and the runbook.** Seed sanitized native identities using
  a disposable explicit loopback server and fixture auth, then stop that seed
  server; the managed v2 TUI must start its own standalone service. Do not discover
  or extract that service's credentials. Verify actual loader selection and initial
  resume through production Host observations. Document user-operated A/B/A,
  pending-request and GUI interaction steps separately from automated checks;
  do not claim them from a setup(fake) call. Stop at real trust/login/update gates.
- [x] **Observe GREEN.** Repeat offline tooling tests. Review the runbook against
  `scripts/harness-capture/README.md`; no general capture-kit change is required.
- [x] **Commit only Task 6 files:** `test(opencode): add isolated v1 and v2 acceptance tooling`.

## Task 7: Integrated verification, review and evidence

**Files:**
- Modify: `README.md`
- Create: `docs/superpowers/reports/2026-10-27-opencode-v2-compatibility-acceptance.md`
- Update: this plan's checkboxes only after the corresponding evidence exists

**Interfaces:**
- Consume Tasks 1-6. Publish exact supported versions and the acceptance matrix;
  fixture, real-loader, synthetic-provider and human acceptance are separate fields.
- No new product interface or installation step is introduced by this task.

- [x] **Run required full checks from the isolated repository root.** Execute and
  inspect each result; do not reuse another chat's counts:

  ```sh
  swift test
  swift build
  swift build --product MuxHavenMac
  node --test scripts/opencode-bridge/bridge.test.mjs
  python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v
  python3 -B -m unittest discover -s scripts/release/tests -v
  python3 -B scripts/app/test-runtime-provenance.py
  bash scripts/app/test-build-app.sh
  git diff --check
  ```

  A pass means every command exits 0 and its complete output has been inspected.
  If the existing Node runner requires `--test-isolation=none`, record the original
  failure/environment and the exact rerun; do not silently substitute the command.
  Packaging must use this isolated checkout's unloaded output. A running-bundle
  refusal is a blocker to report or solve by using a fresh isolated output, never
  permission to stop/replace a personal process. If capture-kit code changes during
  implementation, add its required disposable-HOME unittest procedure as well.
- [x] **Run native disposable acceptance for each explicit binary.** Use the Task 6
  selection scenario, for example `python3 scripts/opencode-bridge/real-smoke.py
  --host "$MUXHAVEN_TEST_HOST" --opencode "$MUXHAVEN_TEST_OPENCODE"
  --expect-version 2.1.4 --scenario selection`. The two variables name explicit
  isolated products/binaries selected by the operator, not guessed installations.
  Repeat for the selected v1.19.4 baseline and for the packaged candidate Host. Record missing
  binaries as blocked; do not install/upgrade them implicitly.
- [ ] **Exercise the full design acceptance matrix.** In disposable runtimes, verify
  two configurations simultaneously, same-session independent attribution,
  selection A/B/A, pending requests before plugin load, retries/results/children,
  stream loss, plugin reload, GUI detach/reconnect, interrupted recovery and owned
  cleanup. Run synthetic-turns separately. Human keyboard/IME, focus, resize,
  scrollback/theme and notification checks require native interaction evidence;
  mark each unperformed case open. Compare the personal Host identity/terminals
  read-only before/after if observable; never use them as test fixtures.
- [x] **Review the integrated branch and resolve material findings.** Follow the
  execution method chosen after written review; do not spawn reviewers until that
  method authorizes them. Each behavioral fix needs a failing regression and a
  relevant rerun. Repeat the full suite only if changes/failures justify it.
- [x] **Write the acceptance report and align README.** Include exact code/runtime
  revisions, commands, results, blocked steps, private evidence paths and remaining
  human acceptance. Explicitly state that existing invocations were not retrofitted
  and the personal App/Host were not installed/replaced. Treat any failure of
  required automated or real-loader checks as an incomplete compatibility claim.
- [x] **Commit only the evidence/docs:** `docs(opencode): record v2 compatibility evidence`.

## Review handoff and coverage

The preparation turn delivered this plan and its linked design only. Execution
status is recorded below and in the acceptance report; incomplete native and human
acceptance remains explicitly open. The user requested both documents in
one turn; preparing the plan alongside the design does not claim written review
has already happened. Review both before execution and select native execution or
subagent-driven execution. Native execution is the suggested default because the
launch/profile/receipt interfaces are tightly coupled; delegation is not assumed.

| Spec requirement | Owning task |
| --- | --- |
| Exact scope, versions and source boundaries | 1, 6, 7 |
| Per-terminal standalone config and private artifacts | 2, 3 |
| Shell classification, helper budgets, exact executable and PID attribution | 1, 3 |
| Optional Host capability, legacy decoding and live-terminal preservation | 3, 7 |
| Versioned snapshots, hydration, sequence/result semantics and upstream freshness | 4 |
| v1/v2 recovery, legacy proposal confirmation and storage provenance | 5 |
| Offline, native, provider and human evidence kept distinct | 6, 7 |
| No installation/global mutation; safe packaging and cleanup | All tasks, enforced by 7 |

## Execution clarifications

- Native v1 acceptance uses 1.19.4 per the user's later instruction. Native 2.1.4
  is unavailable locally and must remain unverified; no binary is installed.
- Plugin option declarations follow the pinned v2 string/object schema. Legacy
  tuples are rejected. Pending native first-run CLI plugin migration produces an
  explicit preparation refusal; an inherited inline plugin array still wins.
- Synthetic turns submit a fixture prompt only after an idle, live binding through
  a disposable TUI-only driver using the native SDK. No terminal keys or permission
  answers are sent.

- Fresh review found native UI sync to be memoized rather than a completeness
  barrier. Task 4 now uses bounded direct SDK reads for ancestry, paginated children,
  active state and requests. Delayed active/unloaded children and stale reconnect
  caches have failing-then-passing regressions.
- Managed v2 resume IDs are checked in Host.create before allocation. A managed
  v2 resume uses direct startup to preserve the validated environment. Recovery
  clears inherited config/database overrides absent from its saved scope.
- Both execution paths retain the version probe's file identity through a private
  launch-scoped receipt and recheck it at final exec. A binary changed after
  preparation is refused; no second PATH resolution occurs.
- Production disallows combining firstPrompt and resumeSessionID. Native v1.19.4
  firstPrompt was then observed while the route was still home, before binding;
  it cannot establish an attributed turn result. Final synthetic tooling resumes
  seeded sessions, waits for live idle binding, then releases a private per-terminal
  SDK prompt gate. Cleanup enumerates only the run's random Host namespace,
  including retained failed-create rows. This changes acceptance timing, not v1
  production attribution or the hidden first-prompt UI.
- Library sources remain owned by their existing SwiftPM targets. The native
  release project consumes those package products; only app-owned additions need
  individual native source entries.

## Verification checkpoint

Pre-integration implementation revision: `00822d67ebf74c70b4b9c3e56240eafca3de299a`.
The full Swift suite passed with `--no-parallel` (782 tests); the initial default
run had failed under concurrent native loading and unversioned old fakes. No test
deadline was widened. Final Node default runner: 34/34; smoke-tool unittests: 12/12;
release tools: 109/109; runtime provenance: 1/1. Swift build, Mac product build and
app packaging checks passed. Debug and packaged Host v1.19.4 selection/synthetic
runs passed, including cleanup; native v2 is recorded blocked (binary unavailable).
The full native/human matrix checkbox remains open for unavailable/unperformed
cases in the report. Acceptance tooling is verified at `24fef32`; it changes no
packaged production source.

Commit boundaries changed where launch and bridge contracts needed to remain
functional together. Tasks 3/4 shipped together in `c248974`, followed by scoped
replay/ownership, CLI-schema and final-review fixes; Task 5 shipped in `a252df0`.
This differs from the proposed separate Task 4 commit title without changing scope.

## PR integration checkpoint

Integrated reviewed main `67d52ac` before PR creation, preserving #44 older-Host
localization, #43 workspace paths and #42 IME diagnostics. Integration source
`8bcc3e6` passed fresh full Swift **788**, Node **34**, offline smoke **12**, release
**109** and provenance **1** tests, both builds, packaging, and packaged native
v1.19.4 selection/synthetic acceptance. See the report's PR integration section.
Native v2 and the human acceptance matrix remain open; no install or running-Host
replacement is performed by the requested PR/squash integration.
