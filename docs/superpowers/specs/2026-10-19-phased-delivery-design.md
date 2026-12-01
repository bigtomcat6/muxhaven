# Phased Delivery and G1 Revision

- **Date:** 2026-10-19
- **Status:** Approved 2026-10-20. The user delegated design decisions to the design agent, which approved decisions 1–3 as recommended. Decision 4 is approved except that running real harness sessions with the user's accounts (Phase 1A, plan Task 2) still needs the user's consent at execution time. Decision 5 stays with the user: documents stay uncommitted until the user asks, and the probe worktree is kept as is.
- **Division of work (2026-10-20):** the design agent builds the macOS UI, the UI-facing Core logic and the `TerminalHost` contract with a demo host; an executor agent builds everything else from the [handoff](../handoffs/2026-10-20-executor-handoff.md).
- **Amends, if approved:** [Local Host lifecycle design](2026-10-16-local-host-lifecycle-design.md) §8 (canonical screen and synchronization) and §12 (validation gates); the ordering of the [host compatibility validation plan](../plans/2026-10-16-host-compatibility-validation.md). Closes the [G1 recovery proposal](2026-10-16-g1-recovery-proposal.md).
- **Keeps:** every other decision of the lifecycle design — background Host as the V1.0 deployment, identities, lifecycle semantics, single controller, termination safety, IPC trust boundary, retention, SSH boundary and roadmap direction.
- **Implementation plan:** [Phase 0–1 plan](../plans/2026-10-19-phase-0-1-terminal-core-and-status.md).

## 1. Summary

1. **Correct the G1 criteria.** A passive client needs the active screen, bounded scrollback and input-relevant modes — not the inactive buffer. Memory is bounded by configured caps, a measured worst case and recorded accepted risks instead of per-allocation admission. Drawing fidelity becomes a product acceptance check signed off by a person.
2. **Reorder delivery.** Build the Host terminal core and the harness status adapters as product code first, with the Host running inside the app process behind a `TerminalHost` boundary. Move the Host out of process (former G2–G4) once an in-process V0.1 is in daily use.
3. **Add a "pass with accepted risk" gate outcome**, so a known, bounded limitation is recorded and acknowledged instead of blocking all dependent work.

## 2. Evidence used

| Source | What it establishes |
| --- | --- |
| [G1 report](../reports/2026-10-16-host-compatibility-validation.md) | SwiftTerm `37cc25e` passes the canonical model checks headlessly: split UTF-8, MAIN/ALT/return, input modes including SGR 1006, key/paste/mouse encoding, one DSR reply, resize/style, 2,000-line scrollback, per-write limits. Blocked: inactive-buffer export, aggregate budget, drawing, manual inspection. |
| SwiftTerm source at `37cc25e`, re-inspected 2026-10-19 | Public `Terminal.makeRenderSnapshot(scope: .full / .dirty)` (dimensions, `isAlternateScreen`, dirty and scroll ranges, colors, palette, reverse video, synchronized output, cursor, cells with text/width/attributes). Public `contentSnapshot(region: .viewport / .history(maximumScrollbackRows:))` with monotonic `absoluteRow`/`liveTopRow` and a `TerminalInputStateSnapshot` (application cursor/keypad, bracketed paste, mouse mode, Kitty keyboard flags, focus reporting). `hostPointerModes`; `TerminalOptions.scrollback` and `.maximumOscBytes`; `LocalProcess` (PTY spawn with an async-signal-safe child path, reaping, output drain, kill escalation); `TerminalDelegate` callbacks for OSC 777 notifications, OSC 9;4 progress and OSC 7501 program status. The Mac `TerminalView` implements `NSTextInputClient`. The package requires swift-tools-version 6.2 and has Linux (Glibc) code paths. |
| libvterm reports | Two fixture-level decoder defects (one patched locally, one open), no both-buffer API, unsafe allocation-failure paths; the fork is no longer used by Neovim. No further investment is proposed. |
| Harnesses installed locally (2026-10-19) | OpenCode 1.18.35, Claude Code 2.1.299, codex-cli 0.144.5. |
| Public documentation | OpenCode's TUI starts an HTTP server (random port unless `--port`/`--hostname` are given) with an SSE event stream ([server docs](https://opencode.ai/docs/server/)). Claude Code provides `Notification` (permission request, idle prompt), `Stop` (turn finished; not fired on user interrupt), `SessionStart`/`SessionEnd` and other hooks ([hooks docs](https://code.claude.com/docs/en/hooks)). Codex CLI `notify` is believed to fire on turn completion — unverified. All three are confirmed against the installed versions in Phase 1A. |
| Product context | According to its README, [cmux](https://github.com/manaflow-ai/cmux) is a native Swift/AppKit macOS terminal for coding agents built on libghostty; it surfaces attention through OSC 9/99/777 and a notify CLI hooked into Claude Code and OpenCode. |

## 3. Why the current path stalls

- **G1 asks for more than the architecture needs.** The validation plan's snapshot schema carries primary and alternate cell arrays. Both buffers matter only if a client keeps *parsing* from a restored state, for example a snapshot followed by raw PTY bytes. The approved architecture already forbids clients from consuming child output, and lifecycle §10/§13 exclude restoring a canonical emulator after a Host restart. With the Host as the only parser, nothing outside the Host needs the inactive buffer: when a program leaves the alternate screen, the Host publishes the primary screen. tmux attaches clients the same way.
- **The memory criterion is unattainable with an off-the-shelf emulator.** Pre-allocation admission across every grid, history, grapheme and parser allocation is offered by none of SwiftTerm, libvterm or libghostty, and we know of no mainstream terminal that offers it. Meeting it means writing or forking an emulator. The threat is also mismatched: terminal input comes from the user's own processes, so the realistic risk is an accidental flood (`cat` of a large binary, a runaway OSC string), which configured caps and measurement address.
- **Drawing fidelity and human inspection are product work.** They are answered by building the renderer and using it on real TUIs, not by a pre-product feasibility probe.
- **Risk is ordered backwards.** Reliable per-agent status is the product's reason to exist and its main differentiator, yet no harness integration surface has been exercised. It is cheaper to validate than terminal emulation.
- **Gates have no exit for known limitations.** Each imperfection became a new proposal and approval cycle. Three days produced about 1,400 lines of specs, plans and reports and 3,000 lines of disposable probes, and no product behavior.

## 4. Revised canonical-screen contract (amends lifecycle §8)

Unchanged: the Host is the sole PTY reader, the sole parser and the sole source of device replies; slow clients never block PTY draining, and a client that falls behind receives a full resynchronization; updates are ordered per Host generation and terminal.

**Presentation state** — what the Host publishes to clients:

- the active screen: cells (text, width, attributes), cursor (position, visibility, style, blink), default colors, palette, reverse video;
- bounded primary scrollback (at most 2,000 lines);
- input-relevant modes: application cursor, application keypad, bracketed paste, mouse tracking mode and encoding plus shift capture (`hostPointerModes`), Kitty keyboard flags. Focus reporting is not mirrored; see **Focus** below (decided 2026-10-20);
- out-of-band events: title, bell, terminal notifications (OSC 777).

**Host-internal only:** the inactive buffer, saved cursors, character sets, scroll margins, parser and UTF-8 decoder continuations, and pending string payloads. These never leave the Host.

**Buffer switches.** Entering or leaving the alternate screen makes the Host publish the newly active screen in full. A client that first attaches while ALT is active sees ALT; when the program returns to the primary screen, the client receives it from the Host.

**Presentation encoding.** The Host encodes presentation state as a **generated VT stream** limited to a closed set of sequences: cursor positioning, SGR, erase in line/display, carriage return and line feed, DECSET/DECRST for mirrored modes and the alternate screen, DECKPAM/DECKPNM, DECSCUSR, the Kitty keyboard flag set, XTSHIFTESCAPE (`CSI > 0 s` / `CSI > 1 s`; a setter without a reply in pinned SwiftTerm, added 2026-10-20), and OSC 4/10/11/12 color *sets*. The encoder never emits queries (DSR, DA, DECRQM, OSC `?`), and it always resets focus reporting (DECRST 1004) because pinned SwiftTerm answers DECSET 1004 with an immediate focus report, so a client cannot generate device replies. Raw PTY bytes are never forwarded to clients — this rule is what removes the need for both-buffer export.

- *Why VT and not structured cells:* the Mac client can use SwiftTerm's `TerminalView` as a display-only emulator and keep its IME (`NSTextInputClient`), selection, find, accessibility and Metal rendering. Future iOS (SwiftTerm) and web (xterm.js) clients can consume the same stream. tmux uses this model for every attached terminal.
- *Correctness oracle:* feeding the generated stream into a fresh emulator must reproduce the Host's active screen, cursor and modes, and the scrollback lines delivered so far.
- *Resynchronization:* attach, resize, scrollback clear, a history jump larger than the scrollback cap, or a dropped update triggers a full resync: clear the client screen and scrollback, replay bounded history, draw the active screen, then set modes, colors and cursor.

**Input.** The client's display emulator encodes keyboard, paste and mouse events using the Host-mirrored modes; the Host forwards the controller's bytes to the PTY unchanged. A keystroke that races a mode change may be encoded under the old mode; this is accepted (tmux has the same property).

**Focus (decided 2026-10-20).** The Host, not the client, reports focus. Each client tells the Host whether the view showing an attachment has keyboard focus (`TerminalHost.setFocus`); a terminal is focused while any of its attachments is, and a new terminal starts unfocused. The Host passes the terminal's focus state to its canonical emulator, which sends `CSI I` / `CSI O` to the PTY only while the program has enabled DECSET 1004 — including pinned SwiftTerm's immediate report when the program enables it. Detaching a focused attachment counts as losing focus. This keeps G1-R #4 (no client replies) and gives programs correct focus events.

**Appearance (decided 2026-10-20, after the first human acceptance run).** The Host owns each terminal's default colors — foreground, background, cursor and ANSI colors 0–15 — because programs read them back (OSC 4, 10, 11 and 12 queries) and the presentation stream sets them in clients. Clients own the font, the background opacity and the selection color. The Mac client follows the system Terminal app's default profile and passes its colors to the Host with `TerminalHost.setAppearance`; SwiftTerm keeps the client's background opacity when the stream sets an opaque default background. The Host applies the appearance by setting the canonical terminal's properties under its lock between feeds, never by feeding bytes: at creation it installs the 16 ANSI colors as the palette defaults (so OSC 104 resets return to them) and sets the default foreground, background and cursor before the program runs; a later change (rare: the user edits their Terminal profile) keeps a default foreground, background or cursor the program set itself, but reinstalls the palette, which resets ANSI colors a program set with OSC 4 — pinned SwiftTerm exposes no way to change single palette entries without feeding bytes. OSC 112 resets the cursor to the appearance's cursor through an OSC override. Pinned SwiftTerm does not implement OSC 110 and 111, so programs cannot reset the default foreground and background; this is recorded, not worked around.

**Ending a terminal (decided 2026-10-20, mechanism revised 2026-10-21).** `terminate` does what closing a terminal window does, through the PTY rather than through process IDs: the Host keeps its own duplicate of the PTY master (close-on-exec, closed only after the child is reaped) and calls `ioctl(TIOCSIG)` on it, so the kernel signals the PTY's current foreground process group and no stale PID or process-group snapshot is ever used. It sends SIGHUP at once (plus `LocalProcess.terminate`'s SIGTERM) and again every 250 ms; after 3 seconds it sends SIGKILL the same way every 250 ms until the child exits. Interactive shells ignore SIGTERM, and a shell with a foreground job needs one signal for the job and one for the shell; both were checked on this Mac with zsh. If the child is still alive 3.5 seconds after the request — it ignores SIGHUP and has closed every terminal descriptor, so the PTY has no foreground process group to signal — the Host releases its `LocalProcess`, whose deinitializer signals the child through its own reaper (SIGTERM, then SIGKILL after 250 ms) and reaps it in the background, and the record ends at once as exited with an unknown status. Descendants that ignore SIGHUP and have left the terminal (as with `nohup`) keep running, as they do when any terminal window closes (decided 2026-10-21).

**Launch failures (decided 2026-10-20).** Failures the Host can detect before the child runs (invalid spec or size, missing or non-executable program, unusable working directory, PTY or spawn failure, the live-terminal limit) throw and leave no record. Pinned `LocalProcess` forks and then calls `chdir`/`execve` in the child without an error channel, so a child that starts but cannot exec (for example a script whose interpreter is missing) is an ordinary record that ends with the child's exit status; the Host never reclassifies exit codes. Revisit when the Phase 3 Host owns process spawning and can report exec errors.

A display-only client emulator is permitted only when it consumes nothing but Host-generated presentation data and is disposable — rebuilt by a full resync whenever in doubt.

**Fallback renderer.** If the display-only `TerminalView` fails G1-R presentation or human acceptance (for example IME or persistent divergence), build a custom renderer from `makeRenderSnapshot`-derived frames. The contract above stays; only the wire encoding changes.

## 5. Resource policy (amends the lifecycle §8 budget wording)

| Limit | Value | Enforcement |
| --- | --- | --- |
| Grid | 2–512 columns, 2–256 rows | The Host rejects other sizes before resizing. The 2 × 2 minimum (decided 2026-10-20) matches pinned SwiftTerm, which never goes below 2 columns, and the client's resize guard. The Mac client never grows its display grid past the maximum: extra space becomes a margin (decided 2026-10-20). |
| Scrollback | 2,000 lines | `TerminalOptions.scrollback`. |
| OSC payload | 4 MiB per sequence | `TerminalOptions.maximumOscBytes`; the parser drops larger payloads. |
| Graphics | Kitty graphics disabled; Sixel not advertised (`enableSixelReported = false`) | `TerminalOptions`. Pinned SwiftTerm has no switch that stops Sixel decoding; see accepted risk (c). |
| Live terminals | 32 | Host catalogue. |
| Retained ended records | 100 | Host catalogue; the record that ended longest ago goes first (decided 2026-10-20). |
| Final output drain | 2 s after the child exits | `LocalProcess.drainTimeout` (pinned default 0.5 s); see accepted risk (d). |
| Per-terminal design budget | 64 MiB | Measured worst case (below), not per-allocation admission. |

- **Measured worst case.** A test fills a 512 × 256 grid plus 2,000 lines of 512-column scrollback with styled, wide and combining characters, then sends a maximum-size OSC payload, and records the process footprint delta. Pass: at most 64 MiB. Otherwise stop and propose tighter caps to the user.
- **Accepted risks (to be acknowledged):** (a) no per-allocation admission — a pathological stream can briefly exceed the budget before caps apply; (b) SwiftTerm's APC accumulator keeps a fixed 65 MiB limit that is not configurable at the pinned revision and is reachable only by a program emitting oversized APC strings; (c) SwiftTerm decodes Sixel images it receives even though MuxHaven does not advertise Sixel, holding up to 64 MiB of input and 64 MiB of pixels per terminal while decoding — reachable only by a program that sends Sixel without asking whether the terminal supports it (decided 2026-10-20); (d) after a child exits, output still in flight is delivered for at most the final drain time; a slow parser callback (for example a large full resynchronization encoded on the same queue) or a grandchild that keeps the PTY open can cut the end of the final screen (decided 2026-10-20). Revisit on an observed incident, or when Phase 3 adopts per-terminal processes that allow OS-level limits.
- A Host-wide memory watchdog is deferred to Phase 3, where per-terminal attribution becomes possible.

## 6. Gate outcomes (all future gates)

- **PASS** — every mandatory case observed passing.
- **PASS WITH ACCEPTED RISK** — mandatory cases pass except listed limitations, each recorded with impact, mitigation and revisit trigger, and acknowledged by the user in writing.
- **FAIL** — a mandatory case is disproven.
- **BLOCKED** — a mandatory case cannot be observed.

## 7. Revised G1 (G1-R)

| # | Case | Required result |
| --- | --- | --- |
| 1 | Canonical model | The original G1 fixtures (split UTF-8, MAIN/ALT/return, modes and encodings, one DSR reply, resize/style, scrollback, limits) pass as product unit tests of the Host terminal core. |
| 2 | Presentation convergence | After scripted sequences (shell output, a 3,000-line scroll, ALT enter/exit, wide and combining characters at the margin, colors, resize, scrollback clear, synchronized output), a fresh emulator fed only the generated stream matches the canonical active screen, cursor and modes, and the scrollback lines delivered so far. |
| 3 | First attach during ALT | Attaching while ALT is active shows ALT; after the program leaves ALT, the client shows the primary content written before ALT, with styles and widths. |
| 4 | No client replies | The generated stream makes the client emulator emit no bytes; DSR is answered exactly once, by the Host. |
| 5 | Budget | Caps from §5 enforced; measured worst case at most 64 MiB; accepted risks acknowledged. |
| 6 | Human acceptance | On macOS with the real client, a person checks: zsh with their normal configuration (including Oh My Zsh if used), vim, htop or top, OpenCode, Claude Code, Codex, CJK text, Chinese IME input, emoji and combining marks, window resize, mouse in a TUI, bracketed paste, selection and copy, and switching between sessions without process loss. Results are recorded per item. |

Removed from G1: both-buffer export, per-allocation admission, and the separate-process passive renderer (process separation moves to Phase 3).

## 8. Delivery phases

| Phase | Scope | Exit criteria |
| --- | --- | --- |
| **0. Reconcile** | Approve this revision; add amendment notes to the October 16 lifecycle design, validation plan and recovery proposal; align README/AGENTS roadmap and prerequisites (Swift 6.2); the user decides how to retain the probe worktree and whether to commit documents. | Operational documents consistent with approved decisions. |
| **1A. Status adapters** | Verify harness surfaces on the installed versions; extend the Core status model; local status ingress; Claude Code, Codex and OpenCode adapters with fixture-driven tests. | Each harness: verified launch mechanism, scenario mapping (§9), declared capabilities, passing tests. |
| **1B. Terminal core** | SwiftTerm-backed canonical screen; VT presentation encoder; in-process `LocalTerminalHost`; Mac client using a display-only `TerminalView`. | G1-R: PASS or PASS WITH ACCEPTED RISK. |
| **2. V0.1 preview** | Join 1A and 1B per the [UI design](2026-10-20-ui-information-architecture-design.md) §11: per-session status and attention, Needs you and ⌘J, the launch panel, workspaces, macOS notifications and Dock badge, a minimal `.app` bundle (notifications require a bundle identifier). | The user works in it daily for a week; issues triaged. |
| **3. Out-of-process Host** | A decision record choosing a single LaunchAgent Host, per-terminal session daemons, or another shape, using dogfood evidence; then lifecycle, stream and IPC validation (former G2–G4) against the product Host; attach/snapshot/sequence, control grants and the termination policy of lifecycle §5–§9. | Lifecycle §12 acceptance table, using the §6 outcomes. |
| **4. V1.0 hardening** | Full termination safety, accessibility, Developer ID signing and notarization (non-sandboxed), settings, crash reporting, fuzzing of the presentation encoder and adapters. | Release checklist. |
| **5. V1.x / V2** | SSH attachment, then additional clients, per the approved roadmap. | Separate designs. |

V0.x previews run the Host in process: quitting or crashing the app ends its terminals. The lifecycle design rejected "Host library inside the GUI process" *as the V1.0 deployment*; here it is only an interim stage behind `TerminalHost`, so Phase 3 replaces the implementation without changing clients. The quit confirmation must make the limitation visible.

Phases 1A and 1B are independent and may run in parallel.

## 9. Harness status integration (Phase 1A constraints)

**Launch, don't adopt.** MuxHaven launches each harness in a MuxHaven-created PTY and injects `MUXHAVEN_TERMINAL_ID` (terminal UUID) and `MUXHAVEN_STATUS_SOCKET` (ingress socket path) into its environment.

**Never edit global configuration.** No writes to `~/.claude`, `~/.codex`, OpenCode's configuration or shell files. Integration uses per-launch mechanisms only — candidates: a Claude Code per-launch settings file carrying MuxHaven hooks, `codex -c notify=[…]`, and `opencode --port <p> --hostname 127.0.0.1`. Phase 1A verifies each, including whether per-launch settings *merge with* or *replace* the user's own configuration. If a mechanism would silently disable the user's own hooks or notify program, it is recorded as a visible limitation or the adapter is reduced to attention hints.

Decided 2026-10-20 after the first captures:

- **Codex notify is chained, not replaced.** `-c notify=[…]` replaces the user's `notify`, so MuxHaven's entry runs `muxhaven-hook`, which forwards the payload and then starts the user's own notify command with the same arguments, without waiting for it. The user's command is read at launch from the top-level `notify` key of the Codex configuration (read-only). If it is present but cannot be read, MuxHaven does not inject `notify` and the session shows **Not monitored**.
- **Codex directory trust is per launch.** Accepting Codex's startup trust prompt writes the user's configuration, so MuxHaven never accepts it. When a launch needs it, MuxHaven passes the trust level for that one directory with `-c`, which changes nothing on disk.
- **Real-session evidence comes from the user.** Interactive scenarios (permission prompts, Esc, errors, session switches) are captured by the user running each harness with a capture kit; agents turn the captures into fixtures that hold structure and synthetic values only. Whether Claude Code merges per-launch hooks with other hook sources is checked with a hook in the capture directory's project settings, since the user has none in `~/.claude`.

**Status ingress.** Hook-based harnesses invoke a small `muxhaven-hook` executable that forwards one message (at most 64 KiB) to a Unix domain socket in a private per-user runtime directory (directory 0700, socket 0600, peer UID checked with `getpeereid`). The hook never blocks or fails the harness: it uses a 250 ms timeout and always exits 0. Messages for unknown terminal IDs are dropped. It runs on every hook event, so it links only Foundation and the shared ingress code, never the terminal emulator or AppKit (decided 2026-10-20).

**Scenario mapping** (field names come from the Phase 1A captures):

| Scenario | Signal |
| --- | --- |
| User submitted work | `executionStarted` |
| Permission or question pending | `inputRequested` |
| Permission answered or input provided | `inputProvided` |
| Turn finished normally | `executionSucceeded` |
| Turn ended with an error | `executionFailed` |
| Turn interrupted by the user | `executionCancelled` |
| Retry scheduled | `retryScheduled` |
| Session started, resumed or switched | bind `HarnessSessionID` |
| Idle reminder, generic notification, terminal notification (OSC 777), bell | attention hint — never a status |
| Monitoring stream lost | monitoring `lost`; status `disconnected` until an authoritative event or snapshot |

**Capabilities.** Each adapter declares the scenarios it can observe. An unobservable status is never displayed as if observed — for example, if a harness reports only turn completion, its session never shows `working`.

**Session binding.** The first event carrying a harness session ID binds it; later status events for a different harness session are not applied to that terminal. An explicit session switch rebinds and resets the status to `idle`.

**Staleness.** User input to a terminal whose status is `waitingForInput`, `completed`, `failed` or `cancelled` marks that status stale (shown dimmed). It does not change the status; only a harness signal does.

**Order.** Signals from one source are applied in arrival order at the Host. Hook processes can race; this is a recorded limitation.

**Untrusted text.** Attention text and titles come from programs; they are stripped of control and format characters and capped at 200 characters before display.

## 10. Invariants

| Invariant | Status |
| --- | --- |
| `TerminalSessionID` and `HarnessSessionID` are distinct | Kept. `TerminalSessionID` now means one Host-created terminal lifetime; what a client shows and how it groups it are app-side presentation state (lifecycle §4; UI design §10). |
| The Host owns PTYs and canonical screen state; views attach and detach | Kept. The in-process Host is a Host object, never a SwiftUI view. `MuxHavenHost` uses only SwiftTerm's headless API (`Terminal`, `LocalProcess`), never its view types. |
| Status only from structured harness signals; silence or disconnection never means success | Kept and extended (§9). |
| Only MuxHaven-created PTYs; no network exposure by default; no credential or transcript persistence | Kept. |
| Single controller, termination safety, IPC trust boundary, retention | Kept; implemented in Phase 3. V0.x has one in-process client and terminates by sending SIGTERM to its own unreaped child (no PID-reuse risk); a child that ignores it stays visibly `terminating`. |
| Snapshots contain both buffers | **Changed** (§4). |
| 64 MiB enforced per allocation | **Changed** to a measured design budget (§5). |
| Feasibility gates precede product code | **Changed:** G1-R is validated with product code in Phase 1B; G2–G4 run against the product Host in Phase 3. |
| Swift 6.0+ | **Changed** to Swift 6.2+ because SwiftTerm's manifest requires tools 6.2; the Linux CI image moves to `swift:6.2`. macOS is the only target platform; Linux is a compile-and-test check only: run it locally in Docker when Docker is available, and the CI Linux job runs it on pull requests (decided 2026-10-20). |

## 11. Risks and open questions

- **Presentation encoder complexity.** Lines scrolling into client history, wide characters at the right margin and resize reflow are where divergence will appear; the convergence oracle (§7 #2) targets them. Client scrollback loses soft-wrap markers, so copying a wrapped history line inserts a newline; accepted for V0.x. Fallback: custom renderer (§4).
- **SwiftTerm dependency.** A pinned MIT revision with a small maintainer base; upstream fixes (for example a configurable APC limit) are optional contributions, not prerequisites.
- **Harness surfaces change.** OpenCode TUI v1/v2, Claude Code hook schemas and Codex notify payloads evolve. Adapters are fixture-tested, and an unrecognized payload yields no signal rather than a wrong one.
- **In-process previews.** Quitting V0.x ends running work; mitigated by the quit confirmation and by keeping Phase 2 short.
- **Differentiation.** cmux already covers tabs and attention notifications. MuxHaven's case rests on structured per-session status, GUI-independent sessions (Phase 3) and multi-Mac access (V1.x); Phase 2 dogfooding should test whether structured status is noticeably better than attention hints.
- **Open:** how OpenCode exposes the session shown in its TUI; whether Claude Code reports turn failures through a hook; the Codex payload shape; choosing an OpenCode port without a race.

## 12. Decisions requested

1. Approve the G1-R criteria (§4, §5, §7) and the accepted-risk outcome (§6).
2. Approve the phase order (§8), including in-process V0.x previews.
3. Approve SwiftTerm `37cc25eeb8f3a06a86b2f13179d3c570d61cf478` as the Phase 1 canonical emulator dependency and the Swift 6.2 floor.
4. Approve the harness integration constraints (§9), including running real harness sessions with the user's own accounts during Phase 1A.
5. Decide Phase 0 housekeeping: committing the October 16 documents and how to retain the probe worktree.
