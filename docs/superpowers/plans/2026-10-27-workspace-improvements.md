# Workspace Improvements 1–5 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans for native execution, or superpowers:subagent-driven-development if the user selects delegation. Steps use checkbox (`- [ ]`) syntax for tracking. No implementation starts before user approval of the design/plans and execution authorization.

**Goal:** Deliver the five selected improvements as independently verified increments: status, performance, navigation, Git review and worktree launch.

**Architecture:** Keep current terminal/Host ownership and reuse the existing status pipeline and launch flow. Add a bounded Host repository service only for Git operations, with explicit older-Host capability gates. Keep UI state and external-editor integration in the Mac app.

**Tech Stack:** Swift 6, SwiftPM 6.2, macOS 26+ arm64, SwiftUI/AppKit, Foundation, system Git, existing SwiftTerm and SQLite.

**Spec:** [Workspace improvements design](../specs/2026-10-27-workspace-improvements-design.md).

**Execution checkpoint, 2026-10-30:** implementation and automated checks have progressed through phase 5; full acceptance remains PARTIAL. The original planning checklists below are historical, not current execution proof. See the [integrated acceptance report](../reports/2026-10-27-workspace-improvements-acceptance.md) for exact results and open gates.

## Global Constraints

- SwiftPM tools 6.2, Swift 6 language mode, macOS 26+, Apple Silicon.
- Core stays Foundation-only; Host stays free of SwiftUI/AppKit.
- No new third-party dependencies. Use system Git through explicit argv, not shell command interpolation.
- Host owns PTYs and canonical screens. Closing a view never implicitly ends its terminal; clients receive Host-generated presentation data only.
- TerminalSessionID is a terminal lifetime; HarnessSessionID is a provider conversation; SessionRecordID is a retained workbench record.
- Source identifiers, comments and committed documentation are English. User-facing copy uses Strings and both en/zh-Hans localizations.
- Preserve existing sessions, global harness/shell configuration, notify chains, ingress permissions, generation checks and bounded streams.

## Review Focus

- Missing provider events/trust support leave a capability visibly unsupported; they never become a fabricated success. Owned by S1–S4.
- Shared repository identity must not conflate different worktrees' HEADs; old asynchronous work cannot overwrite a newer selection. Owned by P2, Q2 and G3.
- Git failures, large output and slow checkout must not freeze typing, exhaust pipes or tear down the Host connection. Owned by G1, G3 and W2.
- A late/cancelled mutation may leave a worktree, but may never start work in a replacement panel or delete user changes. Owned by W2–W4.
- UI navigation, focus restoration and Chinese IME must preserve input/control ownership. Owned by Q2–Q3, G4 and W3–W4.

## Delivery map

| Order | Plan | Tasks | Completion gate |
| --- | --- | --- | --- |
| 1 | [Agent status and attention](2026-10-27-workspace-01-agent-status.md) | S1–S4 | Verified permission coverage, truthful capability limits, real-provider evidence |
| 2 | [Responsiveness](2026-10-27-workspace-02-responsiveness.md) | P1–P4 | Matched benchmark, off-main deduplicated HEAD reads, no terminal regressions |
| 3 | [Quick switch](2026-10-27-workspace-03-quick-switch.md) | Q1–Q3 | Keyboard/IME-safe search, filters, navigation and legacy preferences |
| 4 | [Git review](2026-10-27-workspace-04-git-review.md) | G1–G4 | Bounded read-only Git, isolated RPC failures, usable diff/editor handoff |
| 5 | [Worktree launch](2026-10-27-workspace-05-worktree-launch.md) | W1–W4 | Correct new/existing-worktree launch, race/cancellation/partial-failure handling |

Use one focused branch/PR per phase by default, starting from its predecessor's reviewed integration. Task commits provide smaller review units; integrate by squash merge (`git merge --squash` followed by one commit, or GitHub Squash and merge), not merge commits or fast-forward merges. After authorization, start with S1 then S2; S3/S4 provider evidence gates remain separate. Phase 1 provider acceptance can remain separately open while unrelated phase 2–5 work proceeds; the final bundle cannot be called fully complete with that gate open. No new version number, release date or calendar-duration commitment is assigned by this plan.

## File ownership

- Phase 1: Core status evidence; existing adapters, ingress launch arguments and router; Mac attention presentation; versioned sanitized tests.
- Phase 2: performance tooling and opt-in telemetry; branch-reading worker and AppModel refresh lifecycle; presentation cadence only if measurements justify changing it.
- Phase 3: pure quick-switch matcher, Mac panel/model/commands, bounded recent-record preferences.
- Phase 4: Core repository models, Host RepositoryService/GitCommandRunner/parsers, existing RPC/client/service forwarding, Changes sheet and editor preference.
- Phase 5: worktree models/parser/mutation, optional Host capability, launch-panel mode and cancellation behavior.

Files and public interfaces are specified in each linked plan; S3/S4 provider correlation fields remain evidence-gated, not invented implementation contracts. Do not extract unrelated infrastructure or enlarge this into a generic tool/plugin system.

## Preparation snapshot, not execution acceptance

- Reviewed checkout: `1345ba3efe1807aedffa0806a5db80c6fd1cebdd` on the legacy-recovery branch; local `main` is still `f2619895b8fa3b5880d1eba7071eb59cee8a160f`.
- Known local `origin/main`: `bf336ff9ad00cefeb9cc8a3a9ca5867238bb0af9`, including IME diagnostics #42, workspace launch #43, recovery #44 and OpenCode v2 #45. Its tree and the separate v2 branch at `0df6f38632ecf1c9ddf22897ce10d3289fa24a7f` are both `77c7e544cde8234e26d58510d28d2c08276572b0`. No fetch was performed; this is a known integrated snapshot, not confirmation of the latest remote state.
- That integrated source has status revision 3 and `openCodeLaunchRevision=2`; native v2 and real-provider acceptance remain separately open. After baseline selection, reread its source and tracked `docs/superpowers/plans/2026-10-27-opencode-v2-compatibility.md` and `docs/superpowers/reports/2026-10-27-opencode-v2-compatibility-acceptance.md`. The current checkout's old untracked v2 documents must not overwrite the integrated versions.
- Controller-reported read-only environment checks found macOS 26.7.1 arm64, Swift 6.4, selected Xcode and installed XcodeGen. An installed MuxHaven GUI was observed; no Host matched that bounded process query, which does not prove Host absence. Full executing App/Host identities are unestablished. Tool presence is not build, packaging or runtime acceptance.

## Before implementation

- [ ] Review this master, the design and five child plans; record requested changes in those files before execution.
- [ ] Inspect current branch, dirty files and attached worktrees. Only after authorization, prefer a fresh phase-1 worktree from reviewed `origin/main` or its reviewed successor; do not occupy the v2 worktree or switch the current checkout containing untracked user work. Preserve the old v2 drafts and all investigation reports in place.
- [ ] Recheck the actual integrated baseline and executing App/Host identities. Preserve recovery confirmation/older-Host guidance, IME activation/diagnostics, status behavior and empty claimed-workspace launch regressions; they are baselines, not new deliverables.
- [ ] Reconcile shared ingress/router/launch/wire ownership with the selected baseline's tracked v2 source, plan and report. Preserve the integrated OpenCode launch capability (revision 2 at this snapshot) and existing recovery deadlines while adding independent repository/worktree capabilities. Allocate any status revision from the final integrated baseline, not a hardcoded candidate number; code integration does not close provider acceptance.
- [ ] Obtain user approval of the design/plans and execution method. Execution handoff remains pending; this preparation does not authorize production implementation, provider sessions or runtime changes.

## Definition of done for each phase

- [ ] Relevant failing tests were observed before behavior changes; focused GREEN was inspected.
- [ ] Full `swift test`, `swift build` and `swift build --product MuxHavenMac` pass on the phase's final macOS revision.
- [ ] New native source files are included in the Xcode app/test inventory; run affected inventory checks. Run app packaging validation when assembly/inventory/resources require it, without bypassing running-bundle protection.
- [ ] Both localizations, affected focus/resize/attach behavior and older-Host behavior were exercised where applicable.
- [ ] The phase report records exact source/runtime identities, test commands/results, synthetic measurements, real-provider checks and remaining human acceptance separately.
- [ ] Review findings are resolved; README claims match that report. No unstated installation, Host replacement or release is performed.

Native source inventory is `release/MuxHaven.xcodeproj/project.pbxproj`, maintained from `release/project.yml`. After adding Mac/hook/service sources, use the already-installed XcodeGen with `xcodegen generate --spec release/project.yml --project release`, or update only the necessary generated entries if that tool is unavailable; do not install global tools silently. Verify with `python3 -B -m unittest discover -s scripts/release/tests -p 'test_native_project.py' -v`. When the generated release project or release tooling changes, also run the full `python3 -B -m unittest discover -s scripts/release/tests -v`. These instructions apply to every child plan that says native source inventory.

## Final integrated acceptance

- [ ] Start a controlled Claude/Codex/OpenCode session only under its applicable operator/trust rules; verified permission events focus the correct terminal and duplicate outcomes do not notify twice.
- [ ] Run a busy synthetic terminal alongside Git status/diff and worktree preparation; meet phase 2 latency budgets and retain bounded memory/process counts.
- [ ] Use ⌘⇧P to select a known session, inspect its own worktree's changes, open that directory in the selected editor, and create a second task in a separate worktree.
- [ ] Cancel/reopen the launch panel during delayed operations; verify no cross-panel adoption, unrelated terminal termination, forced removal or lost dirty files.
- [ ] Quit/reopen the GUI while a created terminal is live; reconnect through the existing Host. Reboot/release acceptance remains separately tracked unless actually exercised.
- [ ] Produce `docs/superpowers/reports/2026-10-27-workspace-improvements-acceptance.md` only after execution, with every phase labeled complete or carrying its specific open gate. Do not create a pre-filled passing report during planning.
