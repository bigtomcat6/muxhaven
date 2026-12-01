# Preview readiness repairs and verification

Date: 2026-10-24, Australia/Sydney. Base: `0e0a29a`, with the uncommitted readiness diff described below. Scope: the user's six preview-readiness work packages; Claude file-tool capture was explicitly deferred by the user. No background Host or deferred UI redesign.

**Status: local repairs verified; V0.1 acceptance remains open.** Nothing in this report marks the historical acceptance failures as passing or substitutes automated work for the user's sign-off.

Follow-up: the user subsequently authorized real Claude Write/Edit capture, including narrowly scoped directory-trust and current-session mode exceptions. The four requested permission scenarios are now captured; see the [capture report](2026-10-24-claude-file-tool-capture.md). This supersedes the earlier deferral below, but does not mark adapter integration or application acceptance complete.

## Delivered repairs

1. **Adapter outcome identity.** Claude Stop carries a valid prompt ID, Codex completion a turn ID, OpenCode completion a message ID, and OpenCode failure/cancellation an event ID. Namespaced identities reach the existing tracker. A replay of the most recent outcome after input preserves staleness and timing and produces no new unread result/notification transition. A completed OpenCode message remains the same outcome even under a new event envelope. A distinct authoritative outcome restarts the timestamp and can create unread/notification transitions even without intervening input; this covers queued prompts and delayed completion delivery. Existing strict payload schemas/capabilities are unchanged; unusable Claude prompt IDs retain the previous identity-free behavior rather than collapsing unrelated completions.
2. **Cancelled launch ownership.** The view owns and cancels its launch task, captures the request/availability coherently, and checks the original panel identity after executable lookup. The model checks cancellation/panel identity before creation and after its result. A late-created terminal is terminated without selecting it, saving preferences, or closing a replacement panel. Request controls are disabled while launching, while Cancel stays available. If the program already ran during startup, cancellation cannot undo its side effects. Termination uses the existing Host policy and may finish asynchronously; an ended catalogue record can remain.
3. **Cmd-W focus.** Only an event belonging to the key main session window, with no attached sheet or modal window, returns Home. Settings and sheets retain native close handling. Main-window close behavior does not terminate the session.
4. **Current documentation.** README now describes actual implementation, open evidence and roadmap rather than the old executor-only status. A separate [acceptance checklist](2026-10-24-preview-acceptance-checklist.md) covers remaining manual steps and daily-use tracking.

## Verification

Evidence is in ignored `.superpowers/sdd/2026-10-24-preview-readiness-fixes/`, scoped to the [implementation plan](../plans/2026-10-24-preview-readiness-fixes.md). It is local evidence, not a portable release artifact.

| Check | Result and boundary |
| --- | --- |
| Baseline | 484 tests / 50 suites, build and Mac product passed before changes |
| Adapter identity RED | 2 tests / 1 suite, 29 issues; six provider/outcome cases plus changed OpenCode envelope |
| Adapter/status focused GREEN | 43 tests / 6 suites |
| Launch cancellation RED → GREEN | 4 tests / 1 suite, 15 issues before repair; then pass, including replacement-panel variants |
| First full suite | 491 tests / 52 suites failed with 3 expectations in two OpenCodeMonitor tests still omitting new identities; literal expectations updated without weakening semantics |
| Pre-review full suite | 491 tests / 52 suites PASS, 110.684 s |
| Review regression | Six no-input different-outcome scenarios failed with 16 issues before the Core repair; focused 47 tests / 5 suites PASS afterward |
| Final reviewed-fix suite | **492 tests / 52 suites PASS**, 115.249 s; builds and Mac product PASS |
| Builds | `swift build` and `swift build --product MuxHavenMac` PASS |
| Linux | Final Swift 6.2 source-copy `swift build --build-tests -j 2` PASS, 74.87 s after the Core repair; compile/link only |
| Capture Python | 63 tests PASS; synthetic tests only |
| Publication | Initial sandbox run blocked at compiler-cache access, before tests; authorized run 7 tests PASS |
| Strict release bundle | Final PASS after Core repair: original/relocated signatures, English/Chinese resources, icon/metadata, hook isolation, short PATH and safe refusals; no installation |
| Fresh-context review | One Important finding (distinct outcomes without intervening input); accepted and fixed with RED → GREEN regression and final 492-test full suite. No Critical/Minor or other material findings; reviewer inspected pre-fix logs but did not rerun tests. No second review claimed |

## Native macOS observations

Used two separately identified, ad-hoc-signed debug review bundles built from the baseline/current app code, both using the existing DemoTerminalHost. No installed application was replaced. Demo sessions were visibly labelled; no real provider command was run. These observations establish routing/presentation only, before the final Core distinct-outcome repair; UI code was unchanged by that repair.

- Baseline: select a simulated zsh session, open Settings, press Cmd-W. Settings stayed open; closing it exposed Home. This reproduces the route bug.
- Fixed: the same sequence closes Settings and leaves zsh selected.
- Fixed: Cmd-W inside the launch sheet leaves it present; Escape returns to the same selected zsh session.
- Fixed: Cmd-W on the main session returns Home, with the simulated shell still running in the catalogue.
- Sidebar: dragging the simulated shell onto another group's row area moved it from `/` to `how`; source/destination counts changed from 2/1 to 1/2. This verifies the existing section drop target with native input, not real-process persistence.
- Needs you: Cmd-J first opened the ended unread OpenCode result (count 2 → 1), then the still-waiting Claude session. This is synthetic status evidence, not Claude file-tool approval delivery.
- Opening the launch panel found the locally installed provider executable paths, but no provider was launched. This is a lookup observation, not L05–L07 real-provider acceptance.

AX evidence: `settings-close-ax.txt`, `sheet-close-ax.txt`, `main-close-ax.txt`, `sidebar-drop-ax.txt`, `ended-unread-ax.txt`; screenshot `sidebar-drop.png`. The baseline app was closed after reproduction; both review apps were confirmed closed in the app inventory. A screenshot request immediately after baseline quit failed because its window had gone; no failed capture is counted as evidence.

## Remaining work and decisions

| Work package | State |
| --- | --- |
| Claude file-tool approval | Write/Edit allow-once and deny capture COMPLETE in the follow-up report; strict adapter integration, state recovery and real application acceptance remain OPEN. Other file tools were not tested |
| Completion replay | Implemented and covered through adapter → tracker → read-state/notification transition; no claim of unlimited historical replay retention |
| Real Agent verification | OPEN: panel/typed starts, Codex consecutive completions and approval hints, OpenCode startup/permissions/monitoring; no provider sessions run by the agent |
| OS notification acceptance | OPEN: banner, badge, combined click, mute/unmute and window reopening must be observed in person without screen-sharing suppression |
| Launch/window/organization | Local cancellation and native focus/drop checks above pass; provider-bearing launch cancellation and real-process/native integration remain part of acceptance |
| One-week daily use | NOT STARTED: user chooses start date after core acceptance, then logs and triages daily issues |

macOS 14 runtime, complete accessibility/localization acceptance, hidden first-prompt UI, independent background Host and distribution signing/notarization remain outside this repair's completion claims. The release bundle is local/ad-hoc, not notarized.

### Rulings

- Reused the existing clean feature checkout and left all edits uncommitted for review, rather than creating a separate checkout. Cost: isolation relies on checking for concurrent changes.
- The user's new integrated-fix authorization covers Core/UI defects despite historical executor ownership divisions. Cost: cross-layer changes require integrated regression checks.
- Claude file-tool capture stays deferred by explicit user instruction. Cost: the real approval gap remains open.
- Kept the local plan ledger/logs without commit-driven cleanup. Cost: those logs are local-only; this tracked report preserves their conclusions.
- Added a macOS-only application-model test target for deterministic asynchronous ownership tests. Cost: one test target to maintain, no new production dependency or UI automation framework.
- Verified Cmd-W with native baseline/fixed observations instead of a predicate-only unit test. Cost: the evidence applies to the observed macOS runtime and must be repeated for other supported versions.

### Review dispositions

The fresh reviewer identified that distinct outcome IDs still depended on intervening input to update the timestamp. This could miss a queued turn's completion after delayed delivery of the previous one. The repair is in the existing Core tracker, with six adapter-to-tracker/read-state/notification cases and replay checks. Identity-free outcomes and resynchronization retain their previous behavior.

The reviewer did not independently judge real provider/OS notification delivery, user-deferred Claude schemas, macOS 14/accessibility/localization/installation/daily use, unlimited historical replay retention, background Host/UI redesign, or real-process cancellation side effects/descendant termination. The author retains those as explicit boundaries: no evidence is promoted, no unbounded history is added, and existing lifecycle policy is unchanged. Cost: those cases remain unaccepted or unguaranteed. No minor findings were deferred.

## Final artifact and repository state

`build/MuxHaven.app` is the rebuilt local ad-hoc-signed release artifact; not installed or notarized. Changes remain uncommitted on the existing feature branch; no staging, push or PR. Both temporary Demo instances exited; the installed app was not replaced. Final source/artifact hashes are recorded in the local evidence directory. `git diff --check` and local documentation-link validation passed.
