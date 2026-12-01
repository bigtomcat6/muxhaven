# Executor Handoff — Phase 0–1

- **Date:** 2026-10-20
- **From:** design agent (owns design decisions and the macOS UI)
- **To:** executor agent (owns everything else in Phase 0–1)
- **Branch:** `feat/ui-shell`, committed locally on top of `main` and not pushed; see §2.

## 1. Read first

1. [AGENTS.md](../../../AGENTS.md) — repository rules (English code and docs, TDD, never claim unrun checks).
2. [Phased delivery and G1 revision](../specs/2026-10-19-phased-delivery-design.md) — approved; the architecture you implement.
3. [UI information architecture](../specs/2026-10-20-ui-information-architecture-design.md) — approved; what the client expects.
4. [Phase 0–1 plan](../plans/2026-10-19-phase-0-1-terminal-core-and-status.md) — your task list; §4 below says which tasks are already done.
5. For background only: the [lifecycle design](../specs/2026-10-16-local-host-lifecycle-design.md) and the [G1 reports](../reports/).

## 2. Repository state

- The design agent's work is committed on `feat/ui-shell` (not pushed): the October 16 validation documents, the approved specs, the plan and this handoff, and the code including `Package.resolved`. Work in this checkout or in a worktree made from `feat/ui-shell`.
- Ask the user before each commit; commit only on this branch or a branch made from it; never push.
- The G1 probe worktree lives at `../muxhaven-host-compatibility-20261016` (branch `probe/host-compatibility-20261016`, uncommitted evidence). Do not modify or delete it.
- Toolchain verified: Apple Swift 6.2.4, Xcode 26.3, macOS 26 (arm64). `swift build` and `swift test` pass: 29 tests in 8 suites.

## 3. Decisions already made (do not reopen)

- Phased delivery decisions 1–3 approved as written; decision 4 approved except that **plan Task 2 needs the user's explicit consent before running any real harness session** (it uses their accounts and quota); decision 5 stays with the user.
- UI text ships in English (base) and Simplified Chinese.
- The client renders a **Host-generated VT stream** in a display-only SwiftTerm `TerminalView` (spec §4). Never forward raw PTY bytes to clients.

If you find that a decision cannot be implemented as written, stop and report it to the user with a concrete proposal; do not change a spec on your own.

Decisions after the handoff:

- **2026-10-20, Task 8 blocker:** the grid minimum is 2 × 2 (2–512 columns, 2–256 rows) because pinned SwiftTerm never goes below 2 columns. Specs, plan, the `TerminalHost` doc comment and the demo host are updated.
- **2026-10-20, Task 8 Sixel finding:** Sixel stays not advertised and is not patched out. Its decoding cost is accepted risk (c) in spec §5; Task 11 leaves Sixel out of the budget fixture and Task 13 lists the risk. Test what the configuration does (no Sixel in device-attribute replies), not that decoding is impossible.
- **2026-10-20:** macOS is the only target platform; Linux is a compile-and-test check. Docker is running on this Mac, so run the Linux check from plan Task 8 Step 4 at the end of each task that changes `Package.swift` or Host code. It copies the sources into the container and never writes to the repository's `.build`.

## 3a. Standing authority for unattended runs (2026-10-20)

The user wants work to continue without waiting for answers. Decide and continue — do not stop — when a problem (a spec text that cannot be met as written, a dependency limitation, an ambiguous step) can be resolved without any of the following:

- changing a `TerminalHost` protocol signature or any file under `Apps/MuxHavenMac/` other than `AppDelegate.swift` (§6);
- adding, upgrading, patching or forking a dependency;
- weakening a safety invariant: clients get raw PTY bytes, a network listener appears, global user configuration is edited, a status is inferred from silence or exit codes, a limit is raised;
- running a real harness session with the user's accounts.

How to decide: pick the more conservative option (reject, cap or disable rather than accept), keep tests honest (assert the behavior you can actually guarantee; never assert something the dependency cannot do), and record it in that task's report under **Decisions taken under standing authority** — the problem, the choice, the risk and when to revisit. Pinned-dependency limitations that cannot be fixed without patching go into the same section as accepted-risk candidates for the Task 13 report. The design agent reviews these decisions afterwards and may reverse them.

When something does need the user or the design agent, do not wait: record it under **Needs a decision** in the task report, leave that piece undone, and move on to the next task that does not depend on it.

## 4. What is done

| Plan task | State | Notes |
| --- | --- | --- |
| 1 | Step 1 done | Spec status lines record the approvals. Steps 2–6 (README, AGENTS.md, October 16 headers) are yours. |
| 1a | Done | `AttentionText` with tests. |
| 8 | Partly done | Root manifest is `swift-tools-version: 6.2` with the pinned SwiftTerm dependency; only `MuxHavenMac` links it (macOS only). CI uses `swift:6.2` and `macos-26`. Everything else in Task 8 is yours, including adding SwiftTerm to `MuxHavenHost`. |
| 10 | Contract done | Core: `TerminalProcessState` (with `isLive`) and `TerminalSession.process`, `createdAt`, `lastActivityAt`. Host: the `TerminalHost` protocol, `PresentationUpdate`, `TerminalAttachment`, `TerminalHostError`, `TerminalLaunchSpec` (+ `loginShell`). `LocalTerminalHost` and everything behind it are yours. |
| 12a | Done | `RepositoryResolver`, `GroupAssigner`, `SessionGrouping` with 13 tests. |
| 12 | Done against a demo host | Home, session page, sidebar, pin, rename, end, forget, collapse, pinned previews, ⌘T, ⌘0, ⌘W, ⌃⌘S, quit confirmation, localization. Runs on `DemoTerminalHost` until yours exists. |
| 2–7, 9, 11, 13 | Not started | Yours. |

### Differences from the plan text

- `TerminalLaunchSpec` has `argv0: String?` (the plan said `execName`); pass it to `LocalProcess` as `execName`. `loginShell` sets it to `"-" + shell name`.
- `TerminalLaunchSpec.columns`/`rows` default to literal 80 × 24; switch them to `TerminalLimits.defaultColumns`/`defaultRows` when you add `TerminalLimits` (Task 8).
- `TerminalSession.lastActivityAt` is a parameter of the initializer (defaults to `createdAt`).
- The app holds `any TerminalHost`, not `LocalTerminalHost`.

## 5. The contract the UI depends on

File: `Packages/MuxHavenHost/Sources/MuxHavenHost/TerminalHost.swift`. Signatures are frozen; propose changes instead of making them.

| Member | What the UI relies on |
| --- | --- |
| `create(_:)` | Returns the new session (state `.starting` or `.running`). Failures found before the child runs throw `.launchFailed(String)` (or the size or limit error) and leave no record; the UI shows "Can't start <executable>". A child that starts and then cannot exec is an ordinary record that ends with its exit status (decision D3). |
| `sessionUpdates()` | Yields the full catalogue immediately, then after every change: create, process state, **title**, `lastActivityAt`, forget. The UI's lists, labels and titles come only from this stream. Coalesce to ≤ 1 snapshot / 250 ms. |
| `attach(_:)` | The first `.bytes` update is a full resynchronization; later ones are incremental. The UI currently uses only `.bytes`; send the other cases anyway. |
| `detach(_:)` | Called when a session page disappears (⌘W, switching sessions). Must never end the process. Detaching a focused attachment counts as losing focus. |
| `setFocus(_:focused:)` | Sent in order with input whenever the view's effective focus changes (first responder in the key window), and once after attaching if the view already has focus. The Host reports focus to programs that enabled `?1004` (decision D1). |
| `sendInput(_:to:)` | Bytes already encoded by the client's display emulator (keys, paste, mouse), delivered in order from one task per view. Forward unchanged. |
| `resize(_:columns:rows:)` | Sent only from a visible view, never below 2 × 2 and never above 512 × 256 (the view stops growing at the maximum). Reject outside 2–512 columns × 2–256 rows with `.invalidSize`. |
| `terminate(_:)` / `forget(_:)` | "End session…" (after the UI's confirmation) and "Forget" (ended sessions only). |
| `preview(_:lines:)` | Polled once per second with `lines: 3` for pinned sessions on Home. Plain text, no escapes, read-only. |

Client-side presentation expectations (Task 9 encoder): the display view starts with SwiftTerm defaults, `scrollback: 2_000`, foreground `NSColor.textColor` and background `NSColor.textBackgroundColor`. Your stream sets modes and palette explicitly, so these defaults only matter before the first resync.

## 6. Switching the app to the real Host

When `LocalTerminalHost` passes Task 10's tests:

1. In `Apps/MuxHavenMac/AppDelegate.swift`, make `makeHost()` return `LocalTerminalHost()` and create the model with `isDemo: false`.
2. Keep the demo reachable for UI work: when the environment variable `MUXHAVEN_DEMO=1` is set, use `DemoTerminalHost(seedDirectory:)` with `isDemo: true`.
3. Run `swift run MuxHavenMac` and repeat the Task 12 Step 9 smoke test with real shells.

These are the only UI edits you need. Do not change other files under `Apps/MuxHavenMac/`, the Core grouping API, or `AttentionText` without asking; report UI bugs to the user instead.

## 7. Your tasks, in order

1. **Task 1** Steps 2–6 (document reconciliation). Also change the AGENTS.md invariant that still calls `TerminalSessionID` "a UI terminal tab".
2. **Track B:** Task 8 (rest), Task 9, Task 10 (`LocalTerminalHost`, delete `SessionRegistry` and its tests after porting their assertions, then §6), Task 11. Task 13 needs the user: prepare its checklist and report skeleton, then stop there.
3. **Track A:** Tasks 3 and 4 need no real harness and may run any time. Task 2 needs the user's consent; Tasks 5–7 need Task 2's fixtures. Task 1a is already done.
4. Phase 2 (wiring status into the UI, launch panel, workspaces, notifications) is **not** in scope; it needs its own plan.

Recommended execution method: one task at a time, TDD as written, full `swift build` and `swift test` after each task, one whole-branch review at the end.

## 8. Needs the user or the design agent

Record these under **Needs a decision** and continue with other tasks (§3a); never act on them yourself:

- running a real harness session (Task 2) and anything that depends on it (Tasks 5–7);
- a budget measurement above 67,108,864 bytes (Task 11): record the value and proposed caps, change no limit;
- the Linux check (local Docker or CI) failing because of SwiftTerm;
- the display-only view failing G1-R acceptance (Task 13) — this goes back to the design agent;
- a `TerminalHost` signature, UI file, dependency or safety invariant that would have to change;
- pushing or opening a pull request (never), and committing unless the user's prompt allows it.

## 9. Known limitations of the UI part

- Status, attention, Needs you, ⌘J, the launch panel, workspaces and notifications are Phase 2; every session shows "Not monitored".
- In the bare `swift run` executable, system menu items (Quit, Hide, Toggle Sidebar) stay English because there is no app bundle; MuxHaven's own strings are localized. The Phase 2 `.app` bundle fixes this.
- Verified on 2026-10-20 by the design agent with the demo host: Home grouping (repository with branch, directory groups), pinned previews updating, ended section, collapse, the session page rendering colored output, typed input reaching the Host in order, ⌘T, ⌘W, the end-session confirmation, and English and Simplified Chinese strings. Not verified: Chinese IME input, drag-resizing, and the final terminal padding and color tweak.

## 10. Prompt for the executor agent (first run, kept for reference)

Paste the following into the executor agent's session, started in `muxhaven/` on branch `feat/ui-shell`:

```text
You are the executor agent for MuxHaven, a native macOS workbench for terminal coding agents.
Another agent (the design agent) owns design decisions and the macOS UI. You implement
everything else in Phase 0–1.

Start by reading docs/superpowers/handoffs/2026-10-20-executor-handoff.md in full, then the
documents it lists in §1. The handoff says what is already done, the TerminalHost contract
the UI depends on, the order of your tasks and when you must stop and ask.

Rules:
- Talk to the user in Simplified Chinese. Write code, comments, commit messages and
  documents in English, following AGENTS.md.
- Follow the plan's tasks test-first: write the failing test, run it, implement, run the full
  `swift build` and `swift test`. Never claim a check passed unless you ran it and read the output.
- Do not change files under Apps/MuxHavenMac/ except AppDelegate.swift as described in
  handoff §6, and do not change the TerminalHost protocol or the approved specs. If something
  there must change, stop and explain the proposal to the user.
- Before running any real Claude Code, Codex or OpenCode session (plan Task 2), ask the user
  for consent: it uses their accounts.
- Do not commit, push, delete the probe worktree, or edit the user's global configuration
  (~/.claude, ~/.codex, ~/.config/opencode, shell startup files). Ask the user before committing.
- After each task, report to the user in a few lines: what changed, which tests ran and their
  result, and anything you could not verify.

Begin with plan Task 1 (Steps 2–6), then continue with Track B (Tasks 8–11), reporting after each task.
```

## 11. Round 2 (2026-10-20, after the first unattended run)

The first run finished Tasks 1, 3, 4 and 8–11 and prepared Task 13 (`45cf5fb`): 151 tests in 17 suites passed with 3 known issues, and G1-R is BLOCKED on the decisions below and on human acceptance. The design agent reviewed every decision taken under standing authority and every **Needs a decision** item.

### Decisions

| # | Question | Decision | Work |
| --- | --- | --- | --- |
| D1 | Focus reporting versus no client bytes | The Host owns focus (spec §4 **Focus**). `TerminalHost.setFocus(_:focused:)` is added; the encoder keeps resetting `?1004`. | Contract, demo host and UI done; Host is R1 |
| D2 | Shift capture versus the closed alphabet | Add XTSHIFTESCAPE (`CSI > 0 s` / `CSI > 1 s`): in pinned SwiftTerm it only sets `mouseShiftCapture` and sends no reply. | R2 |
| D3 | exec/chdir and the no-record guarantee | Narrow the guarantee (spec §4 **Launch failures**, `create` doc comment). | Contract done; test is R3 |
| D4 | The display can grow past 512 × 256 | The UI stops the display grid at the maximum and leaves a margin; the Host keeps rejecting larger sizes. | UI done and verified; report is R8 |
| D5 | 0.5 s final drain | Accepted risk (d) in spec §5. `LocalProcess.drainTimeout` is public at the pin; set it to 2 s. | R4 |
| D6 | Launch directories for N01–N03 | ⇧⌘T "New shell in folder…" (UI spec §8). | UI done; report is R8 |
| D7 | Real harness sessions (Task 2) | The user consented on 2026-10-20 for all three harnesses, within the scope in §12. Tasks 5–7 stay fixture-driven. | Task 2, then 5–7 |
| D8 | Review finding: ended records are evicted by creation time | Evict the record that ended longest ago (spec §5). | R5 |
| D9 | Review finding: `muxhaven-hook` links SwiftTerm, AppKit and Metal through `MuxHavenHost` (10.8 MB debug), yet runs on every hook event | Foundation-only `MuxHavenIngress` target (spec §9). | R6 |
| D10 | Review finding: full resyncs are encoded on the terminal's serial queue; `floodIsCoalesced` takes 15 s and the styled-history test 94 s in debug | Measure in release before deciding anything. | R7 |

Decisions taken under standing authority in the first run are accepted as recorded (controller summary items 1–5, 7–9 and 11–19), except: item 6 is superseded by D1 and D2, item 10 by D8, and the "keep the dependency's bounded final drain" part of item 11 by D5. Item 12 (stop writing and terminate the child when the reply backlog exceeds 64 KiB) stands; revisit it if a real program trips it.

### Done by the design agent in round 2

- `TerminalHost.setFocus(_:focused:)` and the narrowed `create` doc comment; `DemoTerminalHost.setFocus` (no-op); a no-op placeholder `LocalTerminalHost.setFocus` that keeps current behavior until R1 replaces it.
- `TerminalAttachmentView`: `FocusTrackingTerminalView` reports effective focus through the ordered outgoing queue; `TerminalContainerView` keeps the grid within the limits; the size guard uses `TerminalLimits`.
- `AppModel.suggestedDirectory` and `newShellInFolder()`, `FolderPicker`, the ⇧⌘T command, the Home New button's menu, and English and Chinese strings.
- Spec §4, §5 and §9, UI spec §3, §7, §8 and §11, and plan Tasks 9, 10, 10b and 12 updated.
- Verified with the real Host (temporary probe, removed): with a 2-point font the display stopped at 512 × 256 and only sizes within the limits reached the Host; with the normal font the child's `stty size` matched each size sent (50 × 142, 29 × 79, 53 × 154); focus was reported false and true on responder changes and on hiding and unhiding the app. `swift build`, `swift test` (151 tests, the same 3 known issues) and the Linux Docker check passed.

### Your tasks in round 2

Plan Task 10b, R1 to R8 in order; then Task 2 within the consent scope in §12; then Tasks 5, 6 and 7 from its fixtures. Finish with the full verification (both builds, `swift test`, both products, the isolated budget test, the Linux check) and one independent review of everything after `45cf5fb`. The scope rules of §3a still apply; R1 replacing the placeholder is not a protocol change.

## 12. Prompt for the executor agent (round 2)

```text
You are the executor agent for MuxHaven, continuing in muxhaven/ on branch feat/ui-shell.
This is round 2: the design agent has reviewed your first run.

Read docs/superpowers/handoffs/2026-10-20-executor-handoff.md §11 first, then plan Task 10b,
then the changed parts of the specs: phased delivery §4 (Focus, Launch failures), §5 and §9,
and UI spec §7–§8. The design agent's round-2 changes should already be committed on
feat/ui-shell. If `git status` shows changes you did not make, leave them unstaged and mention
them in your summary; never stage files you did not change.

The user is away and wants you to get through as much as possible without stopping. The
standing authority in handoff §3a still applies: decide conservatively, record each choice under
"Decisions taken under standing authority", record anything that needs the user or the design
agent under "Needs a decision", and move on to work that does not depend on it.

Order:
1. Plan Task 10b, R1–R8: test-first, one local commit per item on feat/ui-shell.
2. Plan Task 2 within the consent below, then Tasks 5, 6 and 7 from its fixtures.
3. Full verification (swift build, swift test, both products, the isolated budget test, the
   Linux check) and one independent review of everything after 45cf5fb.
Run the Linux check (plan Task 8 Step 4) after each item that changes Package.swift or Host code.

Consent for Task 2, given by the user on 2026-10-20. You may run short Claude Code, Codex and
OpenCode sessions with the user's existing logins, only as plan Task 2 describes, and only:
- in a new scratch directory outside the repository and the probe worktree, holding nothing but
  throwaway files you create;
- with trivial prompts; the one permission request is to create a throwaway file in that
  directory;
- with at most three sessions per harness; if a harness asks to log in, upgrade, or change its
  configuration, stop that harness and record it instead;
- reading ~/.claude/settings.json once to check for user hooks; never edit ~/.claude, ~/.codex,
  ~/.config/opencode or shell startup files, and never pass an option that writes to them;
- committing only structure and synthetic values: no prompts, transcripts, paths, account
  names, session IDs or tokens.
This consent covers no other real session. Tasks 5–7 are fixture-driven; if an adapter needs a
live check, record it under "Needs a decision".

Unchanged rules: talk to the user in Simplified Chinese; write code, comments, commit messages
and documents in English (AGENTS.md); never claim a check you did not run and read; never push
or open a pull request; do not modify or delete the probe worktree; do not change the
TerminalHost protocol, files under Apps/MuxHavenMac/, or the approved specs, plan and handoff.

When you finish, give the user one summary in Simplified Chinese: the tasks completed with
commit hashes, test counts and known issues, what you could not verify, "Decisions taken under
standing authority", and "Needs a decision".
```

## 13. Round 3 (2026-10-20, after round 2)

Round 2 finished R1–R8, Task 2 in part, Task 5 for the observed subset and the generic pieces of Task 7 (`302dc7c`): 208 tests in 23 suites, no known issues. G1-R is still BLOCKED on human acceptance.

### Decisions

| # | Item | Decision | Work |
| --- | --- | --- | --- |
| E1 | UI focus and input ordering around attach and detach | Fixed by the design agent: `TerminalConnection` attaches first, then delivers input, size and focus in order, and detaches only after earlier messages (five suspension tests). Also fixed: after ⌘T the terminal sometimes did not take keyboard focus. | Done; S4 records it |
| E2 | Incremental encode 13.3 ms against the 5 ms target | Authorized: profile and optimize inside the encoder and the canonical screen. | S3 |
| E3 | The third Claude Code process from Task 2 | The design agent checked the process table: the only Claude Code processes are the desktop app's own sessions, all started before round 2, and there is no orphan. Nothing was signalled. | S4 records it |
| E4 | Codex trust prompt and the user's notify | Per-launch trust for one directory; chain the user's notify (spec §9). | S1, S2 |
| E5 | OpenCode cannot run in the executor's environment | The user runs all three harnesses with a capture kit (the user's choice, 2026-10-20). | S1, then the user |
| E6 | Claude Code's unobserved scenarios and hook merging | The same kit; a marker hook in the capture directory's project settings shows whether hooks merge. | S1, then the user |
| E7 | Human acceptance | After round 3 the user runs the G1-R checklist and the captures in one sitting; the design agent gives the user a guide in Chinese. | The user |

The round-2 decisions taken under standing authority are accepted as recorded.

### Done by the design agent in round 3

- `Packages/MuxHavenHost/Sources/MuxHavenHost/Client/TerminalConnection.swift` and `TerminalConnectionTests`. They belong to the design agent; treat them like `Apps/MuxHavenMac/`.
- `TerminalAttachmentView` uses `TerminalConnection`. `FocusTrackingTerminalView` takes keyboard focus when it first enters a window; the earlier `makeFirstResponder` call in `makeNSView` could run before the view had one.
- Verified with the real Host (temporary probe, removed; three runs): a program that enabled `?1004` got `ESC [ I` once while the session page had focus, `ESC [ O` when the app was hidden, `ESC [ I` when it was shown again, `ESC [ O` on going Home and `ESC [ I` on reopening, with no spurious pairs. `swift test`: 213 tests in 24 suites, no known issues. The Linux Docker check passed.

### Your tasks in round 3

Plan Task 10c, S1 to S4, then full verification and one independent review of everything after `302dc7c`. Then stop: fixtures and Tasks 5–7 wait for the user's captures (round 4).

## 14. Prompt for the executor agent (round 3)

```text
You are the executor agent for MuxHaven, continuing in muxhaven/ on branch feat/ui-shell.
This is round 3: the design agent has reviewed round 2.

Read docs/superpowers/handoffs/2026-10-20-executor-handoff.md §13 first, then plan Task 10c
and phased delivery spec §9 (the part "Decided 2026-10-20 after the first captures"). The
design agent's round-3 changes should already be committed on feat/ui-shell. If `git status`
shows changes you did not make, leave them unstaged and mention them in your summary; never
stage files you did not change.

Work without stopping, as in round 2: the standing authority in handoff §3a applies. Record
choices under "Decisions taken under standing authority" and open questions under
"Needs a decision", and move on.

Order: plan Task 10c S1–S4, test-first where behavior changes, one local commit per item on
feat/ui-shell. Then full verification (swift build, swift test, both products, the isolated
budget test, and the Linux check after any Package.swift or Host change) and one independent
review of everything after 302dc7c. Then stop: fixtures and Tasks 5–7 wait for the user's
captures.

Do not start Claude Code, Codex or OpenCode in this round, not even to try the capture kit;
test only its non-interactive parts. The user will run the kit.

Boundaries: Packages/MuxHavenHost/Sources/MuxHavenHost/Client/ and its tests belong to the
design agent, like Apps/MuxHavenMac/. Unchanged rules: talk to the user in Simplified Chinese;
write code, comments, commit messages and documents in English (AGENTS.md); never claim a
check you did not run and read; never push or open a pull request; do not modify or delete the
probe worktree; never edit ~/.claude, ~/.codex, ~/.config/opencode or shell startup files; do
not change the TerminalHost protocol or the approved specs, plan and handoff.

When you finish, give the user one summary in Simplified Chinese: the items completed with
commit hashes, test counts and known issues, the S3 measurements against their targets, how to
run the capture kit (one short block per harness, with what to send back), what you could not
verify, "Decisions taken under standing authority", and "Needs a decision".
```

## 15. Review of round 3 (2026-10-20)

Round 3 finished S1–S4 and a review fix (`7d76628`). The design agent ran `swift test` at that revision: 228 tests in 25 suites, no failures and no known issues. No protected path changed. The release encode medians meet every target: (c) 0.980 ms and (d) 0.285 ms.

Decisions:

- **F1 — Claude Code folder trust in captures.** Interactive Claude Code asks whether to trust a new folder and records the answer in its own state file (`~/.claude.json`, which it rewrites on every run), not in `~/.claude/settings.json`. Accepting it for the throwaway capture directory is allowed. Codex and OpenCode keep the stop rule. In round 4, update `scripts/harness-capture/README.md` to say so.
- **F2 — Captures run inside MuxHaven.** The user runs the kit in a MuxHaven shell, so each capture also covers H04–H06. If MuxHaven cannot be used for one of them, the user reruns that capture in Terminal and records the H item as failed.
- **F3 — Acceptance record.** The user records results in a private claude.ai page with one database document per check (`results/<H01…N13, C1…C3, R-a…R-e, ENV, SIGN>`). The design agent reads them and transcribes the outcome into the acceptance report.

Round 4 starts from the user's captures and acceptance results: fixtures and Tasks 5–7, then fixes for any failed check. Its prompt is written after those results are in.

## 16. Round 4 (2026-10-20, after human acceptance run 1)

The user ran the G1-R checklist at `7d76628` and captured all three harnesses. Results are in the acceptance report (§ Human acceptance run 1).

### Decisions

| # | Finding | Decision | Work |
| --- | --- | --- | --- |
| G1 | Text wrapped at 80 columns and Claude Code's first screen was incomplete until a resize | The first grid size was computed before the view joined a window and was dropped, so the PTY stayed 80 × 24. Fixed by the design agent: the view sends its grid when it joins a window or is shown, without duplicates. Verified: the child's `stty size` matched the display (29 × 104) without any resize. | Done |
| G2 | Prompt icons showed as boxes; colors and opacity ignored the user's Terminal profile | The client reads the system Terminal app's default profile (font, colors, opacity, selection) and passes the colors to the Host with the new `TerminalHost.setAppearance`; the window becomes translucent when the profile is. Verified: MesloLGS NF renders the powerlevel10k icons; Home and the header stay opaque. | Client done; Host is U2 |
| G3 | "End session" stayed at "Ending…" | SIGHUP to the process groups, SIGKILL after 3 s (spec §4). | U1 |
| G4 | vim filled with repeated `123` | Most likely vim's count prefix; the user reruns H02 with explicit steps. No code change. | — |
| G5 | Codex capture reported `~/.codex/config.toml` changed | Codex's own bookkeeping (its notice counter, or the Codex desktop app writing the same file), not the kit. The kit should name the changed keys. | U4 |
| G6 | OpenCode shows no execution status | Status UI is Phase 2. | — |
| G7 | One full-suite run failed `saturatedConnectionsRecoverAndStopIsBounded` | Flaky under load. | U5 |

Capture evidence (file names only were inspected): Claude Code fired SessionStart, UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse, Stop and SessionEnd, and the capture directory's project hooks fired alongside the per-launch hooks (merge, not replace). Codex delivered notify payloads. OpenCode produced its API document and three event streams.

### Done by the design agent in round 4

- `TerminalAppearance` and `TerminalHost.setAppearance`; demo host and test double no-ops; a no-op placeholder in `LocalTerminalHost`.
- `TerminalProfile` (reads Terminal's preferences read-only), the profile in `AppModel` (sent at start and when MuxHaven becomes active), the view's font, colors and opacity, `WindowTranslucency`, opaque Home and header backgrounds, and the initial grid fix.
- Specs (phased delivery §4, UI §7), plan Task 10d, the acceptance report's run-1 section and this section.
- Checks: `swift build`; `swift test` 228 tests in 25 suites (one of two full runs hit the flaky test in G7); the Linux Docker check.

### Your tasks in round 4

Plan Task 10d, U1 to U6, then full verification and one independent review of everything after `7d76628`.

## 17. Prompt for the executor agent (round 4)

The user appends the three capture directory paths, which are machine-specific and stay out of committed files.

```text
You are the executor agent for MuxHaven, continuing in muxhaven/ on branch feat/ui-shell.
This is round 4: the user ran human acceptance (run 1) and captured all three harnesses.

Read docs/superpowers/handoffs/2026-10-20-executor-handoff.md §15–§16 first, then plan
Task 10d, phased delivery spec §4 (Appearance, Ending a terminal) and the acceptance report's
"Human acceptance run 1" section. The design agent's round-4 changes should already be
committed on feat/ui-shell. If `git status` shows changes you did not make, leave them
unstaged and mention them in your summary; never stage files you did not change.

Work without stopping: the standing authority in handoff §3a applies. Record choices under
"Decisions taken under standing authority" and open questions under "Needs a decision", and
move on.

Order: plan Task 10d U1–U6, test-first where behavior changes, one local commit per item on
feat/ui-shell. Then full verification (swift build, swift test, both products, the isolated
budget test, and the Linux check after any Package.swift or Host change) and one independent
review of everything after 7d76628.

The user's capture directories are listed below. They are private raw evidence: read them
only to derive structure; commit only structure and synthetic values, never prompts,
transcripts, paths, account names, session IDs or tokens, and never copy raw files into the
repository. Do not start Claude Code, Codex or OpenCode in this round; if an adapter needs a
live check, record it under "Needs a decision".

Boundaries: Apps/MuxHavenMac/, Packages/MuxHavenHost/Sources/MuxHavenHost/Client/ and its
tests, the TerminalHost protocol, and the approved specs, plan and handoff belong to the design
agent. Unchanged rules: talk to the user in Simplified Chinese; write code, comments, commit
messages and documents in English (AGENTS.md); never claim a check you did not run and read;
never push or open a pull request; do not modify or delete the probe worktree; never edit
~/.claude, ~/.codex, ~/.config/opencode or shell startup files.

When you finish, give the user one summary in Simplified Chinese: the items completed with
commit hashes, test counts and known issues, which harness scenarios are now observed and which
adapters declare them, what you could not verify, "Decisions taken under standing authority",
and "Needs a decision".

Capture directories:
```

## 18. Round 5 (2026-10-21, after round 4)

Round 4 finished U3–U6 (`5a5fe20`; 252 tests in 30 suites, no failures) and left U1 and U2 blocked on two questions. Decisions:

| # | Question | Decision | Work |
| --- | --- | --- | --- |
| H1 | U1: signalling without a race on stale PIDs or process groups | Use the PTY itself: `ioctl(TIOCSIG)` on the Host's own duplicate of the master makes the kernel signal the current foreground process group. Checked on this Mac with `zsh -f -i`: SIGTERM is ignored; one TIOCSIG SIGHUP ends an idle shell; two end a shell running `sleep`; with HUP ignored, two TIOCSIG SIGKILL end it. | V1 |
| H2 | U2: changing default colors without feeding bytes | Set the canonical terminal's properties (`installPalette`, `foregroundColor`, `backgroundColor`, `cursorColor`) under its lock between feeds; OSC 112 through `registerOscHandler`. `installPalette` makes OSC 104 return to the appearance. Live changes reset program-set palette entries (no public per-entry API); accepted, since they happen only when the user edits their Terminal profile. OSC 110 and 111 are not implemented at the pin. | V2 |
| H3 | Profile refresh could overwrite Host or program colors in the client | Fixed by the design agent: the client sets default colors only before the first frame; later profile changes update only font, opacity and selection. | Done |
| H4 | Stacked translucent backgrounds | Fixed by the design agent: the container paints padding and margins outside the terminal only, and the window backdrop paints everywhere except terminals (clearing the whole window background broke the sidebar material). Measured from a window-only screenshot: alpha 243 in the terminal and 244 in the padding for a 95.16 % profile; sidebar and header opaque and unchanged. | Done |
| H5 | OpenCode session identity and status evidence | Derive candidates from the captured API document; the kit polls them during the user's next capture. | V3, then the user |

Round 4's decisions taken under standing authority are accepted as recorded. `swift test` after the design agent's round-5 changes: 252 tests in 30 suites, no failures.

## 19. Prompt for the executor agent (round 5)

```text
You are the executor agent for MuxHaven, continuing in muxhaven/ on branch feat/ui-shell.
This is round 5: the design agent decided round 4's two blockers.

Read docs/superpowers/handoffs/2026-10-20-executor-handoff.md §18 first, then plan
Task 10e and phased delivery spec §4 (Appearance; Ending a terminal, mechanism revised
2026-10-21). The design agent's round-5 changes should already be committed on
feat/ui-shell. If `git status` shows changes you did not make, leave them unstaged and
mention them in your summary; never stage files you did not change.

Work without stopping: the standing authority in handoff §3a applies. Record choices under
"Decisions taken under standing authority" and open questions under "Needs a decision", and
move on. The two mechanisms in §18 are decided; if one turns out not to work as described,
record the evidence and the closest safe alternative under "Needs a decision" rather than
choosing a weaker guarantee yourself.

Order: plan Task 10e V1–V4, test-first, one local commit per item on feat/ui-shell. Then
full verification (swift build, swift test, both products, the isolated budget test, and the
Linux check after any Package.swift or Host change) and one independent review of everything
after 5a5fe20. Then stop: the user reruns the failed acceptance cases and the OpenCode
capture.

Do not start Claude Code, Codex or OpenCode in this round. The capture directories from
round 4 stay private: read them only to derive structure.

Boundaries: Apps/MuxHavenMac/, Packages/MuxHavenHost/Sources/MuxHavenHost/Client/ and its
tests, the TerminalHost protocol, and the approved specs, plan and handoff belong to the design
agent. Unchanged rules: talk to the user in Simplified Chinese; write code, comments, commit
messages and documents in English (AGENTS.md); never claim a check you did not run and read;
never push or open a pull request; do not modify or delete the probe worktree; never edit
~/.claude, ~/.codex, ~/.config/opencode or shell startup files.

When you finish, give the user one summary in Simplified Chinese: the items completed with
commit hashes, test counts and known issues, how to rerun the OpenCode capture, what you could
not verify, "Decisions taken under standing authority", and "Needs a decision".
```

## 20. Round 6 (2026-10-21, after round 5)

Round 5 delivered V1 (TIOCSIG ending), V2 (appearance), V3 (OpenCode session GET evidence in the kit) and V4 (`51d9cff`; 283 tests, one failing). Decisions on its two blockers:

| # | Question | Decision | Work |
| --- | --- | --- | --- |
| I1 | P1: a child that ignores HUP and TERM and has closed every terminal descriptor survives TIOCSIG (the PTY has no foreground process group left) | Add a final stage: at 3.5 s release the `LocalProcess`; its deinitializer is SwiftTerm's supported forced-ending path (reaper-owned SIGTERM, SIGKILL after `killEscalationDelay`, background reap; `terminate`'s own documentation points to it). The record ends as exited with an unknown status. Detached descendants that ignore SIGHUP keep running, as with any terminal window. | W1, W2 |
| I2 | P2: an opacity-only change reset program palette colors in the client | Fixed by the design agent: the client uses the `.xterm` palette strategy, so it never re-derives palette entries; the Host sends all 256. Reproduced and verified with window screenshots (see plan W3). | Done; W3 records it |

Round 5's decisions taken under standing authority are accepted as recorded. The Linux limitation (no TIOCSIG in Glibc's Swift module) is covered by I1's final stage.

## 21. Prompt for the executor agent (round 6)

```text
You are the executor agent for MuxHaven, continuing in muxhaven/ on branch feat/ui-shell.
This is round 6: the design agent decided round 5's two blockers.

Read docs/superpowers/handoffs/2026-10-20-executor-handoff.md §20 first, then plan
Task 10f and phased delivery spec §4 (Ending a terminal, the final stage decided
2026-10-21). The design agent's round-6 changes should already be committed on
feat/ui-shell. If `git status` shows changes you did not make, leave them unstaged and
mention them in your summary; never stage files you did not change.

Work without stopping: the standing authority in handoff §3a applies. The mechanism in §20
is decided; if it does not work as described, record the evidence and the closest safe
alternative under "Needs a decision" rather than choosing a weaker guarantee yourself.

Order: plan Task 10f W1–W3, test-first, one local commit per item on feat/ui-shell. Then
full verification (swift build, swift test, both products, the isolated budget test, and the
Linux check after any Package.swift or Host change) and one independent review of everything
after 51d9cff.

Do not start Claude Code, Codex or OpenCode. Boundaries: Apps/MuxHavenMac/,
Packages/MuxHavenHost/Sources/MuxHavenHost/Client/ and its tests, the TerminalHost protocol,
and the approved specs, plan and handoff belong to the design agent. Unchanged rules: talk to
the user in Simplified Chinese; write code, comments, commit messages and documents in English
(AGENTS.md); never claim a check you did not run and read; never push or open a pull request;
do not modify or delete the probe worktree; never edit ~/.claude, ~/.codex,
~/.config/opencode or shell startup files.

When you finish, give the user one summary in Simplified Chinese: the items completed with
commit hashes, test counts and known issues, what you could not verify, "Decisions taken under
standing authority", and "Needs a decision".
```

## 22. After round 6 (2026-10-21)

Round 6 delivered W1–W3 (`4513945`): the final ending stage works (the record ends at about 3.5 s and the child's lock is released about 0.25 s later). Its review left one protected-UI finding: an opacity change on an attached view could write SwiftTerm's cached default background over a color the Host had just set.

- **J1 — Decided and done by the design agent:** a font or opacity change recreates the terminal view (keyed on them in `SessionPageView`) instead of changing an attached view; the new view sets its colors before its first frame and receives a full resynchronization. Evidence is in the acceptance report (§ Design-agent resolution of the round-6 review finding). `swift test`: 284 tests in 33 suites, no failures.

No executor round is pending. Next: the user reruns H01, H02, H05, H06, H14, N08, N09 and the OpenCode capture (C3). Round 7 is then written from those results: fixtures and adapter updates from the new OpenCode evidence, and fixes for any case that fails.

## 23. G1-R passed (2026-10-21)

The user decided G1-R **PASS WITH ACCEPTED RISK** on 2026-10-21 (acceptance report § G1-R outcome). Phase 1B is complete. Phase 1A remains partly open: adapters exist for the observed scenarios, and OpenCode still lacks native permission prompts (the user's configuration auto-allows the test commands) and an authoritative source for the TUI's selected session. The next design step is the Phase 2 plan (status UI, launch panel, notifications and the `.app` bundle), which will also decide how the remaining OpenCode evidence is gathered.
