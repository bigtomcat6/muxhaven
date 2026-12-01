# Host Compatibility Validation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Produce reproducible evidence that the approved local Host architecture is feasible, or identify a blocking architectural incompatibility without implementing the product.

**Architecture:** Four sequential gates use a disposable, independently built probe package, not shipped targets. Headless terminal state feeds a passive renderer; narrowly scoped lifecycle, ordered-stream, and IPC experiments then challenge that boundary. A failed or blocked gate stops dependent work and returns a decision to the user.

**Tech Stack:** Swift 6 language mode, SwiftPM, macOS 14+, Foundation/Darwin, AppKit for the disposable renderer/app, and documented macOS launchd/ServiceManagement facilities. Third-party candidates, revisions, licenses, and APIs are investigated during execution; none is selected or installed by this plan.

**Spec:** [User-approved local Host architecture](../specs/2026-10-16-local-host-lifecycle-design.md), especially section 12; read alongside [AGENTS.md](../../../AGENTS.md), [README.md](../../../README.md), and the [foundation baseline](../specs/2026-10-15-muxhaven-foundation-design.md).

**Status:** Proposed validation plan—pending user review and execution-method choice. Architecture approved 2026-10-16; feasibility unverified; no probes executed.
**Superseded in part:** Task 1 by G1-R (Phase 1B); Tasks 2–4 deferred to Phase 3 and re-planned against the product Host.

## Global Constraints

- Manage only PTYs that MuxHaven creates; never adopt external sessions. All probe children must be newly created synthetic fixtures.
- Existing README/AGENTS/foundation/type contracts remain operational until separately authorized reconciliation; do not modify them, shipped targets, or the root `Package.swift` in this plan.
- Run one per-user LaunchAgent in that user's macOS GUI login domain, not a root LaunchDaemon or system-wide service.
- launchd restarting the Host restores service availability, **not** the original PTYs, screen state, or tasks. Never automatically rerun their commands.
- The Host starts at 80 columns by 24 rows, then accepts validated dimensions only from the controller's visible viewport.
- Initial caps are 32 live terminals, a 512-column by 256-row grid, 2,000 scrollback lines and 64 MiB of canonical/parser state per terminal, and 1 MiB of queued updates per attachment.
- Cap each snapshot at 64 MiB and transfer it in bounded frames outside the delta queue; reject oversized requests/payloads and treat canonical resource exhaustion as a visible screen failure, not silent truncation of live output.
- Request shutdown with TERM, allow a two-second grace, then use KILL only for still-verifiably-owned groups; close the PTY and reap the owned child as part of cleanup.
- Verify peer UID using OS peer credentials on both sides; filesystem permissions or a claimed user/Host ID alone are insufficient.
- Use a Unix domain socket in a private, OS-provided per-user runtime location; no public TCP/WebSocket endpoint in the local release.
- English artifacts only; no credentials in argv, real transcripts, personal paths, or secret-bearing environments in retained evidence. No commits unless subsequently requested explicitly.
- Execution needs next user approval plus an execution method; use a temporary/feature workspace with its own manifest/build products. No probe files or reports are created at plan-authoring time.
- Use probe-local identifiers; do not import or reinterpret the production tab/session types. No production dependency, backend, renderer, or remote protocol is selected by a successful experiment.
- Every gate arms cleanup before acquiring resources and runs it on success, failure, cancellation, or partial startup. Cleanup failure blocks the next gate; the executor must not leave a service running while awaiting review.

## Review Focus

1. **RF1 → Task 1:** Split UTF-8, alternate-buffer transitions, and input modes must restore without raw replay or duplicate device replies: `testPassiveRestoreAcrossSplitUTF8AndModes`.
2. **RF2 → Task 2:** GUI death must not kill a healthy Host's PTY; Host restart must not replay commands or imply success: `testGUIExitAndHostRestartDoNotReplay`.
3. **RF3 → Task 2:** Stale/unverifiable process-group ownership must produce refusal/incomplete cleanup, never speculative signals: `testUnverifiedGroupNeverSignalled`.
4. **RF4 → Task 3:** Output racing with attach and a stalled consumer must converge through monotonic updates or explicit resync: `testAttachRaceAndOverflowRequireResync`.
5. **RF5 → Task 4:** Forged peer identity, a live socket collision, or path substitution must fail closed on either endpoint: `testBothPeersAndEndpointReplacementFailClosed`.

---

## File map, evidence, and dependency order

This revision changes only the plan; the approved design remains unchanged. The following paths are **future execution artifacts** inside the isolated workspace:

| Files | Responsibility / owner |
| --- | --- |
| `Probes/HostCompatibility/Package.swift` | Independent SwiftPM package, extended only as each gate needs targets; Task 1. |
| `Probes/HostCompatibility/Sources/ProbeSupport/Evidence.swift` | Sanitized case evidence and gate exit semantics; Task 1. |
| `Probes/HostCompatibility/Sources/ProbeSupport/ProbeRun.swift` | Run-private resource ownership and cleanup registry, extended by Tasks 1–4; Task 1. |
| `Probes/HostCompatibility/Sources/ProbeSupport/TerminalProbe.swift` | Candidate adapter and canonical fixture observations; Task 1. |
| `Probes/HostCompatibility/Sources/CompatibilityProbe/main.swift` | Probe CLI, extended by Tasks 1–4; never a product Host API. |
| `Probes/HostCompatibility/Sources/PassiveRendererProbe/main.swift` | Disposable passive AppKit grid renderer; Task 1. |
| `Probes/HostCompatibility/Tests/ProbeTests/TerminalProbeTests.swift` | Terminal fixtures and RF1; Task 1. |
| `Probes/HostCompatibility/Sources/ProbeSupport/LifecycleProbe.swift` | Owned PTY fixtures, bundle assembly, lifecycle runner; Task 2. |
| `Probes/HostCompatibility/Sources/HostServiceProbe/main.swift` | Disposable LaunchAgent executable; Task 2. |
| `Probes/HostCompatibility/Sources/ProbeApp/main.swift` | Disposable registration/client app; Task 2. |
| `Probes/HostCompatibility/Sources/FixtureJob/main.swift` | Synthetic job-control workload with a hard self-exit deadline; Task 2. |
| `Probes/HostCompatibility/Resources/ProbeApp-Info.plist` | Minimal probe bundle metadata; unique run-specific service plist generated at execution; Task 2. |
| `Probes/HostCompatibility/Tests/ProbeTests/LifecycleProbeTests.swift` | Lifetime assertions and refused-signal tests; Task 2. |
| `Probes/HostCompatibility/Sources/ProbeSupport/StreamProbe.swift` | In-process deterministic snapshot/queue experiment; Task 3. |
| `Probes/HostCompatibility/Tests/ProbeTests/StreamProbeTests.swift` | Attach barriers, resync, queue bounds; Task 3. |
| `Probes/HostCompatibility/Sources/ProbeSupport/IPCProbe.swift` | Real local socket/credential/cleanup experiment; Task 4. |
| `Probes/HostCompatibility/Tests/ProbeTests/IPCProbeTests.swift` | Peer-policy and endpoint race tests; Task 4. |
| `docs/superpowers/reports/2026-10-16-host-compatibility-validation.md` | Future sanitized evidence index and final decision, incrementally updated by each task. |

Set `PROBE_RUN` to a newly created private temporary directory, `PROBE_EVIDENCE` to its `evidence` child, and `PROBE_LABEL` to `dev.muxhaven.probe.<run-UUID>` at execution. Verify parent directories before creating them. No user's existing app, login item, LaunchAgent, shell profile, socket, or real session may be replaced.
CLI gates without `--run-dir` derive the run directory from the validated evidence directory's parent; cleanup never follows an arbitrary client-supplied path without ownership checks.
Task 1's manifest declares `ProbeSupport`, executable products `CompatibilityProbe`/`PassiveRendererProbe`, and XCTest target `ProbeTests` at the mapped paths. Task 2 adds only `HostServiceProbe`, `ProbeApp`, and `FixtureJob` executable products; later tasks add files, not speculative packages.

`Evidence.swift` defines `CaseEvidence: Codable` with fields `gate: String` (`terminal|lifecycle|stream|ipc`), `caseID: String`, `verdict: String` (`pass|fail|blocked`), `expected: String`, `observed: String`, `metrics: [String: Int64]`, `limitations: [String]`, and `cleanup: String` (`pass|fail|not-needed`). Text contains fixture labels and sanitized observations, never arbitrary runtime dumps.
Each CLI gate writes `<gate>.json` as an array of those records in `PROBE_EVIDENCE`; exit 0 requires every mandatory case and cleanup to pass, exit 1 means disproven, exit 2 means blocked/unverified. Missing equipment/permissions is not a pass. JSON is ephemeral; retain only sanitized summaries and reproducible fixture definitions in the report.
The CLI rejects unknown verbs/case identifiers instead of executing arbitrary commands. `ProbeRun.swift` defines `cleanupOwnedResources(runDirectory: URL) throws -> [CaseEvidence]`; each gate registers verified resources with its cleanup registry before use. The `cleanup --run-dir DIR` verb exists from Task 1, extended as later tasks add resource kinds. Preserve sanitized partial evidence even on teardown failure; never convert a thrown cleanup error into success.
The report sections are `Environment`, `Candidate Evidence`, `G1 Terminal`, `G2 Lifecycle`, `G3 Stream`, `G4 IPC`, `Cleanup`, `Decision`, and `Deferred Coverage`. Each gate records commands, OS/toolchain/build mode, expected/observed values, limitations, verdict, and cleanup; candidate evidence records official URL, access date, immutable revision, license/SPDX evidence, and relevant source symbols/paths.

**Order:** approve plan/execution method → Task 1/G1 → Task 2/G2 → Task 3/G3 → Task 4/G4 → user decision. Tasks 2–4 require prior gates to pass; do not substitute mocks for missing empirical gates. No downstream backend/snapshot/attachment-dependent **product** tasks are planned here.

### Task 1: Establish a headless canonical emulator / passive-renderer boundary

**Files:** Create the Task 1 paths in the map and the future report; no shipped manifest changes.

**Interfaces:** `TerminalProbe.swift` defines these probe-owned adapter interfaces, not third-party APIs:

- `HeadlessTerminalProbe.init(columns: Int, rows: Int) throws` creates blank state without a window or GUI-owned emulator; a non-UI event loop is allowed if documented.
- `HeadlessTerminalProbe.feed(_ bytes: Data) throws` consumes PTY bytes once, including partial UTF-8 sequences.
- `HeadlessTerminalProbe.resize(columns: Int, rows: Int) throws` changes canonical dimensions.
- `HeadlessTerminalProbe.snapshot() throws -> Data` exports canonical state, not replay bytes.
- `HeadlessTerminalProbe.encodeInput(_ event: String) throws -> Data` handles fixture events `up`, `paste:xy`, and `mouse:left-down:1:1` using current modes.
- `HeadlessTerminalProbe.drainReplies() -> [Data]` returns device replies exactly once.
- `@MainActor PassiveGridProbe.render(snapshot: Data) throws -> Data` produces the passive observation; the protocol lives in ProbeSupport, its AppKit implementation only in the renderer executable.
- `runTerminal(caseID: String) throws -> CaseEvidence` runs `buffers`, `unicode`, `modes-replies`, `resize-style`, or `limits`.

Snapshots/render observations use probe-local JSON: dimensions, primary/alternate cell arrays (`text`, `width`, `style`), active buffer, zero-based cursor, input-mode flags, and bounded scrollback. This is not a production wire schema. The passive process receives structured snapshots over an inherited bounded pipe, never PTY descriptors or VT output; its returned observation describes rendered cells/modes, not a replay emulator.
Use `ESC` for byte 0x1B. The Unicode fixture is explicitly `A\u{754C}e\u{0301}`; compare grapheme content NFC-equivalently and assert widths/continuation cells separately. Reinitialize blank state for each row; take checkpoints during alternate-buffer use as well as after returning to primary.

- [ ] **Step 1:** Record official documentation, repository API/source evidence, and license terms for at most three plausible parser/renderer candidates before installing/building their dependencies. Check headless creation, state export, input modes, resize, device replies, bounded buffers, platform support, and redistribution constraints.

- [ ] **Step 2:** Mark candidates exposing only a GUI-owned emulator, private/unavailable state, visible-text export, or raw-byte replay as incompatible with this gate. If none remains, record G1 fail/blocked and stop; do not invent an API or force a dependency choice.

- [ ] **Step 3a:** Create the independent manifest and compile-ready adapter interface declarations; pin experimental candidates only to inspected revisions/licenses. A native-library recipe must cite upstream build instructions, not guessed APIs.

- [ ] **Step 3b:** Define the evidence contract/cleanup interfaces and add `testCleanupFailureCannotPassGate` in `TerminalProbeTests.swift`: a deliberately failed cleanup must produce nonzero exit status, `cleanup=fail`, and retained prior case evidence. Leave behavior for the red/green cycle below.

- [ ] **Step 3c:** Add CLI dispatch for `terminal --evidence DIR` and `cleanup --run-dir DIR`, rejecting unknown verbs/cases. This is probe scaffolding, not a Host management API.

- [ ] **Step 4a:** Add RF1 `testPassiveRestoreAcrossSplitUTF8AndModes` with the deterministic checkpoints below.

- [ ] **Step 4b:** Add `testCanonicalLimitsFailVisibly`: reject zero/negative sizes, 513 columns, 257 rows, and oversized state; enforce bounded scrollback without silently losing unparsed output.

| Deterministic input / action | Expected checkpoint |
| --- | --- |
| Blank 80×24; `ESC[2JESC[HMAIN`; `ESC[?1049hALT`; `ESC[?1049l` | Primary `MAIN`; alternate checkpoint `ALT`; return restores primary, cursor, and active-buffer identity without replay. |
| Feed `A界é` as hex-byte chunks `[41,E7]`, `[95,8C,65]`, `[CC]`, `[81]` | Cells: `A` width 1, `界` width 2 plus continuation, `é` width 1; cursor column 4; passive view matches canonical cells. |
| Enable `ESC[?1h`, `ESC[?2004h`, `ESC[?1000h`, `ESC[?1006h`; set home; query `ESC[6n` | Snapshot carries modes; `up` → `ESCOA`, `paste:xy` → `ESC[200~xyESC[201~`, `mouse:left-down:1:1` → `ESC[<0;1;1M`; Host emits `ESC[1;1R` once, renderer emits no reply. |
| Resize 80×24 → 100×30 → 40×12; feed `ESC[31mXESC[0m` and checkpoint; then `L0001`…`L2050`, each followed by CRLF | Both processes agree on dimensions, red `X` style, and cursor; after scrolling retain 2,000 scrollback lines and a screen containing `L2050`. Record reflow behavior, not pixel identity. |

- [ ] **Step 5:** Run `swift test --package-path Probes/HostCompatibility --filter TerminalProbeTests`; first observe fixture assertions fail with the absent adapter, not a download/toolchain error.

- [ ] **Step 6a:** Implement only the headless adapter using documented APIs. Ensure all device-response generation is Host-side.

- [ ] **Step 6b:** Implement the minimal passive grid and bounded snapshot pipe; renderer input events use exported modes rather than parsing output again.

- [ ] **Step 6c:** Implement evidence writing and run-private cleanup/error propagation so the deliberately failed cleanup cannot produce a successful gate result.

- [ ] **Step 7:** Rerun the filtered tests; expected result is passing fixtures for a feasible candidate. An irreducible mismatch is a valid negative result, not permission to weaken the assertions.

- [ ] **Step 8:** Run `swift build --package-path Probes/HostCompatibility`; expect the independent package and passive executable to build on macOS.

- [ ] **Step 9:** Run `swift run --package-path Probes/HostCompatibility CompatibilityProbe terminal --evidence "$PROBE_EVIDENCE"`; CLI runs the fixtures through the real passive process and records `terminal.json`.

- [ ] **Step 10:** Manually inspect the disposable AppKit renderer on macOS for primary/alternate buffers, Unicode, styles, cursor, resize, mouse/paste mode encoding, and no duplicate device replies. Record visual/manual observations separately from model assertions.

- [ ] **Step 11:** Record how parser/cell/snapshot budgets are enforceable, including oversized payload refusal. RSS alone is not proof of the 64 MiB canonical/parser bound; unavailable enforcement is blocked, not inferred from a small fixture.

- [ ] **Step 12:** Close the renderer, inherited pipes, and temporary inputs through the cleanup registry; record G1 verdict/cleanup. Only empirical headless/passive feasibility with supported APIs permits G2.

### Task 2: Validate GUI-login-domain packaging and owned PTY lifecycle

**Files:** Create the Task 2 paths; extend the independent manifest/CLI and report only.

**Interfaces:** `LifecycleProbe.swift` defines:

- `packageProbe(runDirectory: URL) throws -> URL`, returning the disposable `.app`.
- `runLifecycle(runDirectory: URL) throws -> [CaseEvidence]`, returning lifecycle observations.
- `runPTYFixture(caseID: String, onOutput: (Data) throws -> Void) throws -> CaseEvidence`, draining a fresh owned fixture's PTY; Task 3 reuses `numbered-output` (10,000 newline-delimited numbered synthetic records).

CLI adds `package --run-dir DIR` and `lifecycle --run-dir DIR --evidence DIR`; package output is `HostCompatibilityProbe.app` and lifecycle output is `lifecycle.json`.
Run-private synthetic control/progress records coordinate the app/service/fixture; they are not product RPC. Every fixture self-exits within 60 seconds, including any deliberately detached fixture; retain no command output. `FixtureJob` accepts only fixture-case identifiers, not arbitrary commands/PIDs.
Its cases are `steady-output`, `job-control`, `inherited-fd`, `detached-deadline`, and `numbered-output`. For automated tests, inject only ownership observations/signal recording; real Darwin lifetime and job-control cases remain empirical/manual gate evidence.
`runPTYFixture` also supports mandatory case `omz-startup`, exercised by `testIsolatedOhMyZshStartupIsBoundedAndInteractive` in `LifecycleProbeTests.swift`. Clean Zsh and a synthetic profile alone cannot satisfy this case or pass G2.

**Isolated OMZ fixture contract (future execution only):**
- Next execution approval must explicitly include staging/sourcing this fixture and its per-process network-denial mechanism. Absent consent, source, license/API evidence, or enforceable network denial, record `gate=lifecycle`, `caseID=omz-startup`, `verdict=blocked`; G2 and dependent gates stay BLOCKED, not skipped/passing.
- Inspect the official `https://github.com/ohmyzsh/ohmyzsh` repository, license, startup/update paths, and documented controls before staging; pin an immutable commit and archive SHA-256 in the evidence index. Stage that reviewed source only under `$PROBE_RUN/omz-home/.oh-my-zsh`, never a floating branch, installer, or user's existing OMZ checkout. No source is fetched or executed by authoring this plan.
- Use a fresh temporary HOME/ZDOTDIR at `$PROBE_RUN/omz-home` and an allowlisted environment, not inherited user variables. Set `ZSH`, `ZSH_CUSTOM`, `ZSH_CACHE_DIR`, and `ZSH_COMPDUMP` to run-private locations within it, and `HISTFILE=/dev/null` before/after sourcing. A minimal generated `.zshrc` sets `ZSH_THEME=''`, `plugins=()`, and auto-update disabling verified against the pinned source (`zstyle ':omz:update' mode disabled` must be confirmed before use), then sources only the staged `oh-my-zsh.sh` and sets `PROMPT='OMZ_PROBE> '`. Missing effective update controls makes the case BLOCKED.
- Launch `/bin/zsh -d -i` for this case so the isolated `.zshrc` actually runs; `-f` would bypass the evidence. Permit normal OS startup files, never real user profiles. Deny network to the shell and descendants using the reviewed per-process mechanism, without machine-wide network changes; no startup network, auto-update, plugin/theme installation, installer scripts, or real-user-home modifications are allowed. Any observed startup network/update attempt fails the case even if denied.
- Require successful source completion and a standalone `OMZ_READY` marker within 10,000 ms; shell flags must show interactive mode and stdin/stdout must be PTYs. Send `builtin print -r -- OMZ_INPUT_OK` and require its standalone response within 5,000 ms (command echo alone is not evidence); resize 80×24 → 100×30 and require the shell's size query to observe 30 rows/100 columns within 5,000 ms. Explicit exit must yield observed status 0; timeout/mismatch is FAIL, unavailable evidence is BLOCKED.
- In `lifecycle.json` and `G2 Lifecycle`, retain only the pin/license/control evidence, synthetic case labels, timing/TTY/size/exit observations, and cleanup verdict; sanitize environments/logs and replace temporary paths with run-relative labels. Close/reap the owned shell/jobs, remove only verified run-owned source/profile/cache files, and check no updates/background jobs remain on success, failure, or cancellation. Failed/uncertain cleanup prevents G2 passing.
- This proves one pinned, empty-theme/no-plugin synthetic configuration only; it does not validate arbitrary OMZ versions, themes, plugins, or the user's configuration. G2 requires an observed `omz-startup` PASS plus successful cleanup before G3 may start.

- [ ] **Step 1:** Inspect current official Apple registration, bundle placement, signing/permission, GUI-domain, and Darwin PTY/job-control documentation; record supported mechanisms and OS assumptions before implementing the bundle or process launcher.

- [ ] **Step 1a:** Obtain the explicit isolated-OMZ execution consent and record the official source revision/hash/license plus startup/update-control and network-denial evidence required above; do not stage or source anything until these prerequisites hold. Otherwise record the mandatory case BLOCKED and stop G2.

- [ ] **Step 2:** Add RF2 `testGUIExitAndHostRestartDoNotReplay`: a monotonically numbered synthetic job continues across graceful GUI exit and forced GUI self-exit, reattachment observes the same terminal/run identity, and a deliberately crashed/restarted Host starts empty with a fresh generation and zero command replays. Never assert Host-crash PTY survival or infer harness success.

- [ ] **Step 3:** Add RF3 `testUnverifiedGroupNeverSignalled` using an injected ownership-check failure/stale generation and signal recorder; assert zero OS signal attempts and visible refusal/incomplete cleanup. Do not force real PID reuse or signal a guessed PID.

- [ ] **Step 4:** Add `testJobControlAndNaturalExitCleanup`: the fixture creates a controlling PTY, foreground job group distinct from the shell group, and an inherited-descriptor case; verify two-second TERM grace, bounded natural-exit drain, owned-child reaping, and truthful incomplete-cleanup reporting.

- [ ] **Step 4a:** Add `testIsolatedOhMyZshStartupIsBoundedAndInteractive` with the fixture contract's timing, interactive/TTY, command-response, resize, exit, and cleanup assertions; missing consent/source must generate BLOCKED evidence and make the G2 aggregate nonzero, even when every clean-Zsh case passes.

- [ ] **Step 5:** Run `swift test --package-path Probes/HostCompatibility --filter LifecycleProbeTests`; confirm failures come from missing lifecycle behavior, not a missing macOS GUI session.

- [ ] **Step 6a:** Implement `FixtureJob` and `runPTYFixture` with the hard self-exit deadline and an interactive `/bin/zsh -f -i` for clean job-control cases. Never read/alter real user profiles, install OMZ into the user's real environment, or run installer scripts; only the explicitly approved isolated fixture above may be staged/sourced.

- [ ] **Step 6b:** Implement the minimal service's owned launch/cleanup observations and synthetic progress records; a restarted service has no live catalogue and never replays a command.

- [ ] **Step 6c:** Implement the disposable registration app, `packageProbe`, and `runLifecycle` from Step 1's documented mechanism. Use the unique run label; include a separate synthetic shell-profile case confined to temporary HOME/ZDOTDIR.

- [ ] **Step 6d:** Stage the approved pinned OMZ source and generated isolated `.zshrc` at execution, implement `omz-startup` under the documented network-denial mechanism, and include its mandatory evidence record in `runLifecycle` aggregation; never substitute the synthetic profile case for OMZ sourcing.

- [ ] **Step 7:** Revalidate ownership immediately before any group signal; target only the supervised terminal session's verifiable groups. Document remaining check/signal race limitations; do not claim PID checks create an atomic kernel capability. If safe targeting cannot be established, stop with a refusal/blocked gate; never broaden the kill scope.

- [ ] **Step 8:** Rerun the filtered tests; deterministic ownership policy success does not replace real PTY/job-control observations.

- [ ] **Step 9:** Run `swift build --package-path Probes/HostCompatibility`; expect the disposable app/service/fixture executables to build.

- [ ] **Step 10:** Run `swift run --package-path Probes/HostCompatibility CompatibilityProbe package --run-dir "$PROBE_RUN"`; expect only the new run's disposable bundle to be created.

- [ ] **Step 11:** Manually open the returned app and approve only its distinct probe registration if macOS requests consent. Confirm registration failure is visible, with no in-GUI ownership fallback.

- [ ] **Step 12:** Inspect `launchctl print "gui/$(id -u)/$PROBE_LABEL"` locally; verify the executable belongs to this run and registration is in the GUI domain. Do not copy machine paths from that output into the report.

- [ ] **Step 13:** Run `swift run --package-path Probes/HostCompatibility CompatibilityProbe lifecycle --run-dir "$PROBE_RUN" --evidence "$PROBE_EVIDENCE"`; repeat RF2/RF3, foreground/background jobs, and the mandatory `omz-startup` case against the packaged service. Require the pinned OMZ startup/interactive/resize observations and cleanup before recording G2 PASS; retain no PTY bytes.

- [ ] **Step 14:** Record bundle/signing/sandbox configuration and registration UX observed. A manual `launchctl bootstrap` alone is insufficient packaging evidence; required unavailable signing/entitlements make the relevant gate blocked. Logout behavior requires a disposable macOS login/test account with separate consent, not logging the user out; otherwise record it unverified and block that required case.

- [ ] **Step 15:** Unregister the disposable service using its tested mechanism; verify absence with `launchctl print "gui/$(id -u)/$PROBE_LABEL"`. Use `launchctl bootout "gui/$(id -u)/$PROBE_LABEL"` only for the label this run demonstrably owns if normal cleanup fails; never operate on another label.

- [ ] **Step 16:** Wait for fixture deadlines, close PTY endpoints, reap owned children where applicable, and confirm no fixture jobs remain. No process-name scanning/broad kills; uncertain cleanup is a failed gate requiring operator attention. Record G2 verdict/cleanup before G3.

### Task 3: Challenge atomic snapshot attachment and bounded slow-consumer behavior

**Files:** Create the Task 3 files; extend CLI/report; reuse Task 1's real adapter and passive snapshot contract.

**Interfaces:** `StreamProbe.swift` defines `runStreamSchedule(_ schedule: String) throws -> [CaseEvidence]`; schedules are exactly `attach-race`, `overflow-resync`, `stale-generation`, and `read-only-resize`. CLI `stream --evidence DIR` runs all schedules and writes `stream.json`. Use an in-process sequencing harness plus the existing passive process, not a production transport/protocol.
Consume Task 2's `runPTYFixture` with case ID `numbered-output` and feed its output to Task 1's adapter. Assign one sequence per complete numbered fixture record, independent of OS read chunking; barrier tests control capture/register interleavings. Actual PTY draining must continue while a passive consumer is paused; direct-feed-only success is insufficient.
For `attach-race`, include application-cursor/bracketed-paste enablement and alternate-buffer entry in record 5,000, then return to primary in record 8,000; test capture barriers around both transitions. This challenges mode/buffer restoration, not merely counter delivery.

- [ ] **Step 1:** Add RF4 `testAttachRaceAndOverflowRequireResync`: deterministic barriers pause snapshot capture/registration while numbered updates 1…10,000 arrive; assert snapshot sequence N followed only by consecutive N+1…10,000, or explicit invalidation and a fresh snapshot, never a silent gap/duplicate applied update.

- [ ] **Step 2:** Add a paused consumer with 1,048,577 bytes of pending synthetic deltas and one healthy consumer. Assert queued data never exceeds 1,048,576 bytes and the paused view becomes stale/resync-required or disconnected. Keep it paused until parsing and the healthy view reach record 10,000, proving they do not wait for that consumer.

- [ ] **Step 3:** Add `testStaleGenerationAndReadOnlyResize`: reconnect rejects old generation/grant messages, input is disabled until synchronized, and read-only size requests leave canonical dimensions at the last controller-owned value (start 80×24). No collaborative ownership machinery is required.

- [ ] **Step 4:** Run `swift test --package-path Probes/HostCompatibility --filter StreamProbeTests`; observe failing ordering/bounds assertions before implementing the schedule runner.

- [ ] **Step 5:** Implement one serialized capture/register point, monotonic generation-scoped updates, and byte-accounted bounded queues in the harness. On overflow invalidate queued deltas before resnapshot; never drop raw output before canonical parsing. Memory exhaustion must be explicit, not a passing lossy display.

- [ ] **Step 6:** Rerun filtered tests; expected metrics include `parsedUpdates=10000`, `healthyLastSequence=10000`, `sequenceGaps=0` after successful synchronization, and `peakQueueBytes<=1048576`; invalidated views must not claim a synchronized final sequence prematurely.

- [ ] **Step 7:** Run `swift build --package-path Probes/HostCompatibility`; expect the independent package to build.

- [ ] **Step 8:** Run `swift run --package-path Probes/HostCompatibility CompatibilityProbe stream --evidence "$PROBE_EVIDENCE"`; compare final real-adapter snapshots with healthy/restored passive observations, including active buffer/modes, not just visible text.

- [ ] **Step 9:** Demonstrate snapshot transfer in probe frames of at most 65,536 bytes with a 67,108,864-byte total cap; reject an announced 67,108,865-byte synthetic snapshot before allocation. These are executable proof inputs, not a production framing/schema decision.

- [ ] **Step 10:** Close consumers/pipes/fixture PTYs and release queues/ephemeral snapshots; record G3 verdict/cleanup. A mock-only stream success without the G1 adapter is insufficient evidence for G4.

### Task 4: Validate same-user IPC mechanisms and consolidate the feasibility decision

**Files:** Create the Task 4 files; extend CLI/report. No TCP listener, remote client, or production authorization model.

**Interfaces:** `IPCProbe.swift` defines:

- `runIPC(runDirectory: URL) throws -> [CaseEvidence]` for the real two-process socket experiment.
- `peerAllowed(expectedUID: UInt32, observedUID: UInt32) -> Bool` for the probe-only UID policy seam.

CLI `ipc --run-dir DIR --evidence DIR` writes `ipc.json`; extend Task 1's `cleanup --run-dir DIR` for verified socket/lock resources, returning nonzero on uncertainty. Both endpoints are separate probe processes.

- [ ] **Step 1:** Inspect current Darwin documentation/source for Unix-socket peer credentials applicable to both client and server, descriptor-relative path checks, exclusive instance ownership, and safe stale-endpoint cleanup. Record exact mechanism/API evidence before coding; a server-only UID check is insufficient.

- [ ] **Step 2:** Add RF5 `testBothPeersAndEndpointReplacementFailClosed`: inject an unexpected UID independently on each endpoint; assert rejection before operations. Test live collision, symlink, regular-file substitution, and a deterministic check/remove path swap; assert the unrelated/live endpoint is never unlinked or replaced.

- [ ] **Step 3:** Add `testPrivateSocketAndStaleCleanup`: assert runtime directory mode 0700, socket mode 0600 and expected UID; one instance lock winner; refusal when staleness is uncertain; verified stale socket removable only under exclusive ownership in the verified directory.

- [ ] **Step 4:** Add `testPeerPolicyDoesNotTrustClaimedIdentity`: equal real UID is inside the trust boundary, a message claiming a different Host/user cannot bypass generation/access checks, and read-only input/resize/termination requests fail before PTY access. This is not isolation from malicious same-user code.

- [ ] **Step 5:** Run `swift test --package-path Probes/HostCompatibility --filter IPCProbeTests`; verify each unsafe operation fails its assertions before implementing the guards.

- [ ] **Step 6a:** Implement documented peer checks on both connected sockets, rejecting failed/mismatched OS observations before any operation.

- [ ] **Step 6b:** Implement fail-closed endpoint creation/cleanup under exclusive ownership using verified directory/endpoint identities. If Darwin mechanisms cannot meet the approved safety contract, report blocked rather than blindly unlink or relax permissions; document residual race/trust assumptions without claiming isolation from same-user code.

- [ ] **Step 7:** Rerun the filtered tests; require all peer-policy and endpoint race assertions to pass.

- [ ] **Step 8:** Run `swift build --package-path Probes/HostCompatibility`; expect the independent package to build.

- [ ] **Step 9:** Run `swift run --package-path Probes/HostCompatibility CompatibilityProbe ipc --run-dir "$PROBE_RUN" --evidence "$PROBE_EVIDENCE"`; record real credentials from both connected endpoints, expected UID equality, and collision/cleanup results. Injected wrong-UID tests prove the policy branch, not an actual cross-user OS experiment; label that distinction explicitly without elevating privileges.

- [ ] **Step 10:** Run `swift test --package-path Probes/HostCompatibility` after all individual gates pass; expected result is all probe tests pass on the recorded macOS configuration, not a product-suite or shipped-feature claim.

- [ ] **Step 11:** Review the evidence index: G1–G4 each need observed passing mandatory cases, supported APIs/license evidence, explicit limitations, and successful cleanup. Any fail/blocked/unexecuted case stops product planning and returns `revise architecture`, `narrow scope`, or `approve further investigation` to the user.

- [ ] **Step 12:** Run `swift run --package-path Probes/HostCompatibility CompatibilityProbe cleanup --run-dir "$PROBE_RUN"`; confirm no registered probe service, live fixture, socket, or pending consumer remains before removing owned temporary directories/build products. Keep sanitized summaries only; never recursively remove an unverified path.

- [ ] **Step 13:** Finalize the report's `Decision`: `feasible-in-recorded-environment` only if all mandatory gates/cleanup pass; otherwise `infeasible` or `blocked`, with the exact failed requirement and smallest next decision. Identify any empirically viable candidate without selecting a production dependency or claiming full spec compliance.

| Decision point | Required next action |
| --- | --- |
| No candidate has supported headless state export / passive restore | Stop at G1; report the incompatibility and request architecture revision or separately scoped research. |
| Packaging, process safety, bounded synchronization, or IPC remains unproven | Stop at the owning gate; report what is missing, run cleanup, and request the smallest additional authorization. |
| All mandatory gates pass with successful cleanup | Present the sanitized evidence for user review; request a separate product implementation plan and reconciliation scope, not permission inferred from this plan. |

## Self-review coverage and deliberate deferrals

- Spec sections 1–4: architectural ownership and identity boundaries constrain all gates; operational document/type reconciliation is deliberately deferred, not silently performed by probe models.
- Sections 5–6 and section 12's shell/Oh My Zsh proof: Task 2 tests GUI/Host/process lifetime, conservative cleanup, and mandatory pinned isolated OMZ startup/interactive behavior; missing OMZ evidence blocks G2. Task 3 checks stable read-only dimensions. Arbitrary themes/plugins and production session lists, create deduplication, Take Control UI/grant management, and one-GUI enforcement are deferred.
- Section 7: Task 2 records observed exit versus unknown/lost/restarted state only. Real harness monitoring, AgentStatus integration, OpenCode TUI v1/v2 compatibility, cancellation, and authoritative success events need later adapter/product acceptance.
- Section 8: Tasks 1/3 test the actual canonical/passive boundary, modes/replies, ordered resync, and boundedness. Production renderer completeness, accessibility, performance/load at 32 live sessions, and serialization/version negotiation remain later acceptance work.
- Sections 9–10: Tasks 2/4 test registration/IPC/termination mechanisms and no replay. Full shipping signing/notarization/sandbox matrix, production HostID storage, 100-record retention/Forget behavior, and durable recovery exclusions need later acceptance; no transcript persistence is added.
- Sections 11–13: no SSH, remote authorization, mobile/browser clients, daemon rollout, or product migrations are planned. Future transports must reuse Host operations without becoming PTY owners.
- RF1–RF5 are pinned to the named tests above; fixture/manual outcomes remain expected, not executed. Evidence types, CLI verbs, filenames, and gate order are probe-owned and consistent across tasks; no third-party API/version is presumed.
- G1–G4 are mandatory feasibility gates, not completion of the product acceptance table. A pass allows requesting a separate product plan/reconciliation authorization; it does not authorize implementation automatically.

## Execution handoff

Review this plan before any package, dependency, build, service registration, or experiment is created/run. Choose **subagent-driven** (recommended: four distinct security/lifecycle review gates) or **native inline execution** where supported; execution still requires explicit user approval and available tools under the active routing rules.
Stop here after authoring. No report/results artifact is created now; no runtime result, build, or test pass is claimed.
