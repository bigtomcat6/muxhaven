# Agent Status and Attention Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans for native execution, or superpowers:subagent-driven-development if the user selects delegation. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Recognize verified Claude file-tool requests, explain attention structurally, and add richer Codex status only through a proven launch-scoped integration.

**Architecture:** Extend owning adapters and the existing ingress/router. Preserve independent activity, health and previous results; optional evidence fields keep old catalogues readable. Codex protocol/trust feasibility is a required evidence task, not an assumed capability.

**Tech Stack:** Swift 6, Foundation, existing hook/bridge pipeline, Swift Testing, SwiftUI/AppKit.

**Spec:** [Workspace design §§2–3,8](../specs/2026-10-27-workspace-improvements-design.md); [master](2026-10-27-workspace-improvements.md).

**Status:** Draft for review. Tasks unexecuted; live-provider gates remain pending.

## Global Constraints

- SwiftPM tools 6.2, Swift 6 language mode, macOS 26+, Apple Silicon.
- Core stays Foundation-only; Host stays free of SwiftUI/AppKit.
- No new third-party dependencies. Use system Git through explicit argv, not shell command interpolation.
- Preserve existing sessions, global harness/shell configuration, notify chains, ingress permissions, generation checks and bounded streams.
- Source identifiers, comments and committed documentation are English. User-facing copy uses Strings and both en/zh-Hans localizations.
- Raw provider payloads, prompts, paths and file contents never enter catalogue evidence, logs, Git or this plan's reports.

## Review Focus

- Bool/string substitution, extra fields and unknown permission suggestions fail closed: S1.
- A tool's completion or manually rejected dialog cannot prove whole-turn success: S1/S4.
- Old-session requests, duplicate notify/hook outcomes and stale launches cannot alter a current terminal: S2/S3.
- Configured but untrusted/unsupported Codex hooks do not advertise working/approval coverage: S3.
- Old saved catalogues/older Hosts remain readable and unsupported capabilities remain visible: S2/S4.

## Task S1: captured Claude Write/Edit support

**Files:** Modify `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/ClaudeCodeAdapter.swift`; extend `Packages/MuxHavenHost/Tests/MuxHavenHostTests/Fixtures/HarnessFixtures.swift`; create `Packages/MuxHavenHost/Tests/MuxHavenHostTests/ClaudeFilePermissionTests.swift`; extend `Round4ClaudeAdapterTests.swift` in the same test directory.

**Interfaces:** Keep `ClaudeCodeAdapter.parse(_ payload: Data) -> [ParsedSignal]`. Valid file requests emit `.status(.inputRequested)` with their actual HarnessSessionID and no outcome. Keep Bash validation independent of file-tool validation.

- [ ] Write synthetic fixtures from [the captured schema](../reports/2026-10-24-claude-file-tool-capture.md): Write has exactly file_path/content strings; Edit has exactly file_path/old_string/new_string strings and a JSON Boolean replace_all; suggestions are exactly setMode/acceptEdits/session. Add `writeAndEditBecomeWaiting`, `filePermissionShapesFailClosed`, `rejectionWithoutAnEventDoesNotCompleteTurn`, and `toolCompletionDoesNotCompleteTurn`. Pin the main assertion:
  ```swift
  #expect(ClaudeCodeAdapter.parse(ClaudeFilePermissionFixtures.write).contains(
      ParsedSignal(.status(.inputRequested), session: HarnessSessionID("synthetic-session"))))
  ```
  Malformed Boolean-as-number, missing/extra nested fields, unknown tool/suggestion and >65,536 bytes must emit no accepted request; unknown payloads must not change existing status.
- [ ] Observe RED with `swift test --filter 'ClaudeFilePermissionTests|Round4ClaudeAdapterTests'`; verify failures concern new request recognition, not fixture construction.
- [ ] Implement the smallest strict tool-shape extension. Do not accept arbitrary dictionaries or reinterpret missing reject/Stop events. Keep payload contents local to parsing.
- [ ] Observe GREEN with the same filter plus `AdapterOutcomeIdentityTests|TerminalStatusRouterTests`; keep all old Bash/Stop behavior green.
- [ ] Commit only this task: `fix(status): recognize captured Claude file permissions`.

## Task S2: structural attention and capability explanation

**Files:** Modify `Packages/MuxHavenCore/Sources/MuxHavenCore/StatusEvidence.swift`, `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/ClaudeCodeAdapter.swift`, `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/CodexAdapter.swift`, `Apps/MuxHavenMac/Views/SessionStatusPopover.swift`, `Apps/MuxHavenMac/Views/HomeView.swift`, `Apps/MuxHavenMac/Strings.swift`, both `Apps/MuxHavenMac/Resources/{en,zh-Hans}.lproj/Localizable.strings`; create `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/AttentionEvidenceTests.swift` and `Tests/MuxHavenMacTests/AttentionSummaryTests.swift`; extend `TerminalStatusRouterTests.swift`, `HarnessFixturePrivacyTests.swift`, `ClaudeCodeAdapterTests.swift` and `Round4ClaudeAdapterTests.swift` in Host tests. Existing exact parser-array expectations may add the new evidence signal while retaining their status/strict-shape assertions.

**Interfaces:** Add `StatusEvidence.permissionTool: String? = nil` and `transport: String? = nil`, preserving old Codable keys/cases. `Strings.attentionSummary(_ evidence: StatusEvidence?) -> String?` maps only known structural categories; `Strings.capabilitySummary(_ capabilities: AdapterCapabilities) -> String` reports actual coverage. Existing `openFromNotification`/session navigation stays the sole focus/control route.

- [ ] Write tests for old Codable fixtures with both fields absent; synthetic Write/Edit/Bash summaries; unknown tool yields generic permission text; no tool arguments in JSON; count/source/last-result preservation. Assert `decoded.permissionTool == nil`, `summary.contains("synthetic-secret") == false`, and a wrong-session `.evidence` signal leaves `tracker.current` unchanged. Add click/⌘J tests proving the exact TerminalSessionID is selected once, with no input sent.
- [ ] Observe RED: `swift test --filter 'AttentionEvidenceTests|AttentionSummaryTests|TerminalStatusRouterTests|HarnessFixturePrivacyTests'`.
- [ ] Implement optional structural evidence after owning-parser validation and session attribution. Label the existing `codexNotify` source as Codex integration; show notify versus verified-hook transport only when known. Keep completion-only capabilities visibly limited and preserve stale/monitoring labels. No reply buttons or raw request previews.
- [ ] Observe GREEN with the same filter and `LocalizationTests|NotificationPolicyTests|NeedsYouTests`; exercise long localized text and nil evidence.
- [ ] Commit: `feat(status): explain attention and observed capabilities`.

## Task S3: establish and implement Codex hook support

**Files:** First create `docs/superpowers/reports/2026-10-27-codex-hook-support.md`. If its evidence gate passes, create `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/CodexHookAdapter.swift` and `Packages/MuxHavenHost/Tests/MuxHavenHostTests/CodexHookAdapterTests.swift`; modify existing `HarnessLaunchArguments.swift` in Ingress, `HarnessLaunchContext` in `HarnessAdapter.swift`, `TerminalStatusRouter.swift`, `HarnessSignal.swift` (StatusSource ingress cases only), `Apps/MuxHavenHook/main.swift`; extend Ingress `HarnessLaunchArgumentsTests.swift`, Host `CodexAdapterTests.swift`, `TerminalStatusHandoffTests.swift`, `HookExecutableTests.swift`, `AdapterOutcomeIdentityTests.swift` and synthetic fixtures.

**Interfaces:** Keep `CodexAdapter.parse` as the notify parser. New `CodexHookAdapter.parse(_ payload: Data) -> [ParsedSignal]` handles only the pinned hook schema. A new private launch-profile value distinguishes notify-only from verified hooks; source/bridge/terminal/launch attribution continues through existing routing. No new catalogue Source enum discriminator is serialized to older GUIs.

- [ ] Record the installed CLI version through the permitted operator procedure, pin its source, and compare [official hooks/trust](https://learn.chatgpt.com/docs/hooks) with the local runtime. Verify a supported per-launch additive hook config, unchanged user/project hooks/notify, trusted-hook behavior and observable IDs for start/request/resume/interrupt/end. Follow `scripts/harness-capture/README.md`; this task does not authorize running the user's provider or automating trust/login/permission choices. Do not modify the capture kit without its disposable-HOME tests.
- [ ] Close the evidence gate explicitly. If no safe injection/trust path or sufficient event correlation exists, record **Codex enhanced status BLOCKED**, retain notify-only mode, and continue independent phases. Do not mark S3 or full phase 1 complete. If the gate passes, append the exact version, fields, argv/config merge and event-to-signal table to the report before implementing; this small refinement is required because those runtime facts are not established today.
- [ ] Write failing fixtures/tests against that frozen table: configured-but-untrusted emits no claimed coverage; prompt start/request/verified resume/interrupt map correctly; malformed/foreign/stale events are ignored; notify + hook completion with the same turn produces one result/notification; unsupported runtime uses notify-only without destructive config changes. Requests without stable identities never clear sibling requests by guessing. Test stdout remains free of decision JSON.
- [ ] Observe RED: `swift test --filter 'CodexHookAdapterTests|CodexAdapterTests|HarnessLaunchArgumentsTests|TerminalStatusHandoffTests|HookExecutableTests|AdapterOutcomeIdentityTests'`.
- [ ] Implement that verified mapping with the existing 65,536-byte payload bound, launch-scoped files and cleanup. Passive hooks return no permission decisions or context injection. Never add `--dangerously-bypass-hook-trust`. Upgrade capabilities only after verified integration is available for that launch; keep notification outcome deduplication intact.
- [ ] Observe GREEN with the same filters, original notify-chain/array-table/configuration tests and privacy checks; commit `feat(status): add verified Codex lifecycle hooks` only if the gate actually passed.

## Task S4: integration, compatibility and live acceptance

**Files:** Extend `Packages/MuxHavenHost/Tests/MuxHavenHostTests/HostRPCTests.swift`, `RuntimeIdentityTests.swift`, `TerminalStatusRouterTests.swift`, `Packages/MuxHavenCore/Tests/MuxHavenCoreTests/StatusCompatibilityTests.swift`; update status revision in `RuntimeBuildIdentity.swift` to the next integrated revision; update README and create `docs/superpowers/reports/2026-10-27-workspace-01-agent-status-acceptance.md` after execution. If the correlation evidence gate below passes, modify Host `Sources/MuxHavenHost/Harness/ClaudeCodeAdapter.swift`, `Sources/MuxHavenHost/Status/TerminalStatusRouter.swift` and Core `Sources/MuxHavenCore/{HarnessSignal,TerminalStatusTracker}.swift` under their existing package roots; extend Host `ClaudeCodeAdapterTests.swift`, `ClaudeFilePermissionTests.swift`, `Round4ClaudeAdapterTests.swift`, `AdapterOutcomeIdentityTests.swift`, `HarnessFixturePrivacyTests.swift`, `Fixtures/HarnessFixtures.swift` and Core `TerminalStatusTrackerTests.swift`, `NotificationPolicyTests.swift`. Reuse S2's Strings/localization and `AttentionSummaryTests.swift` ownership to explain unsupported correlation.

**Interfaces:** Existing `HostRuntimeInfo`/status revision gates and Update Background Host flow; no automatic service replacement. Reread the selected baseline's integrated OpenCode v1/v2 source, tracked plan and acceptance report. The known integrated baseline has status revision 3 and `openCodeLaunchRevision=2`, but native v2/provider acceptance remains open; do not reimplement v2 from the old untracked draft. Allocate the status revision relative to the final baseline.

**Correlation ownership:** The owning adapter validates provider turn/request correlation; typed optional correlation in ParsedSignal, if justified by evidence, carries it to the router/reducer. Internal launch/session generations only reject obsolete internal work. They are not provider turn IDs and cannot disambiguate an uncorrelated late completion. No general event-history framework or fabricated IDs are introduced.

- [ ] Before implementing correlation, pin the provider/version, observed event fields and cross-event identity relationships from sanitized captured evidence plus owning-provider validation. Do not assume UserPromptSubmit carries a real or stable `prompt_id`; existing synthetic fixtures are not proof. Record the verified mapping in the execution-time acceptance evidence. If no stable mapping exists, explicitly record **late-completion correlation unsupported / acceptance OPEN**, explain the limit through S2, and leave this correlation gate uncompleted. Do not change parser schemas merely to make invented correlated fixtures pass, or claim a local epoch solves missing provider identity. Further provider capture requires its own operator authorization.
- [ ] For a verified mapping only, add `delayedOldConclusionPreservesCurrentTurn` through the production parser/router/reducer: same session, A permission → B prompt → first delayed Stop(A), plus a variant with B permission before Stop(A). Assert current agent stays `.working` for the first variant and `.waitingForInput` for the second; boundSession, since, isStale, attentionSequence and B's current permission evidence/pending count equal their pre-Stop values. Record verified A only as `lastTurnResult`, never as B's result; emit no `.completed` AttentionTransition or completion notification through NotificationPolicy, and leave B's read state unchanged. Replaying Stop(A) changes neither current state nor history and emits no notification. Include malformed/missing/foreign correlation under the frozen schema; absence of correlation must not be synthesized from an internal generation or asserted to identify A.
- [ ] Add/observe RED for old-catalogue optional-field absence, new-GUI/old-Host capability explanations, new-Host/old-GUI-compatible serialized source values and launch/session replay. Run `swift test --filter 'HostRPCTests|RuntimeIdentityTests|StatusCompatibilityTests|TerminalStatusRouterTests|TerminalStatusTrackerTests|AdapterOutcomeIdentityTests|NotificationPolicyTests|AttentionSummaryTests'`; conditional correlation tests run only against the verified mapping, and their absence leaves that gate open.
- [ ] Implement only evidence-backed correlation and compatibility gaps revealed by those tests. If ParsedSignal gains optional correlation, update S1/S2 exact-array/contains expectations without weakening status, session attribution, no-outcome-for-permission, strict-shape or privacy assertions. Observe focused GREEN and rerun `swift test --filter 'ClaudeCodeAdapterTests|ClaudeFilePermissionTests|Round4ClaudeAdapterTests|HarnessFixturePrivacyTests|AttentionEvidenceTests'`, then full `swift test`, `swift build`, `swift build --product MuxHavenMac`. If bridge code changed, also run `node --test scripts/opencode-bridge/bridge.test.mjs`.
- [ ] Exercise actual pending Write/Edit/Bash, allow once, deny, interruption, clear/session switch and background notification click under the permitted operator rules. Record events that do not exist as unsupported; no fabricated denial/result. Compare actual App and Host identities before interpreting results. Check Sogou/Apple Pinyin after notification navigation.
- [ ] Record exact supported versions, automated versus live evidence, unresolved correlation/Codex/OpenCode gates, and notification/physical acceptance. Full phase 1 cannot be marked complete while the required correlation acceptance is open; S3's evidence and live gates also remain required if richer Codex support is claimed. Unit-only coverage never closes provider gates, and independent phases may proceed without claiming this phase complete.
- [ ] Review and commit the scoped evidence: `docs(status): record permission coverage and acceptance`.
