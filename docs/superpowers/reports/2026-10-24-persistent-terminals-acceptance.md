# Persistent terminals and OpenCode recovery acceptance

Date: 2026-10-24. Status: implementation, independent review fixes, native GUI/launchd acceptance, CLI/service checks, packaging and local workspace deployment complete. After the user explicitly requested system screenshots and keyboard/mouse control, OS screenshot and CGEvent input were used on the isolated acceptance application. The current production app is open at the recovery prompt for the metadata-only imported `123` record. Physical Mac logout/reboot remains untested.

## Implemented behavior

- A per-user launchd LaunchAgent owns the private Unix socket, PTYs, screens and harness monitors independently of GUI attachments. No in-process fallback is used if registration fails.
- SQLite retains every workbench record until explicit Forget. A fresh PTY has a fresh terminal ID under the same durable record ID. Names, groups, pins, read state and selected original-file references are committed by the Host.
- Quit offers keeping tasks running, ending the reviewed tasks while retaining records, and cancellation. An idle GUI quits directly. Window closure only detaches.
- A new Host generation marks former live attempts interrupted without replaying them. The next GUI offers recovery; each record requires confirmation.
- OpenCode recovery validates native session metadata and launches `opencode -s` with the exact ID, original project/storage scope and explicitly confirmed configuration. A missing original file or missing conversation blocks recovery. Ordinary shell recovery opens its directory without replaying commands.
- The recovery form labels identity as Last confirmed conversation, with its observation time. It allows correcting ID, project, storage paths and configuration. A history selection without a new prompt is not claimed as authoritative selection evidence.
- Screens stay in bounded Host memory. A Host crash/reboot can lose screens; retained metadata and OpenCode's own conversation history are separate. No terminal transcript or arbitrary command replay journal is added.

## Evidence so far

| Gate | Result |
| --- | --- |
| Core legacy decode, durable IDs, resume argv | PASS |
| SQLite reopen/150 records, permissions, unsafe/corrupt paths, namespace binding and read-only fallback | PASS |
| Actual separate service survives client exit; duplicate owner refusal; idle stop safety | PASS |
| Owned service SIGKILL followed by restart retains interrupted record without replay | PASS |
| Real socket controller transfer, stale generation/request, duplicate create, cold concurrent handshake, bounded slow writer | PASS |
| Model projection/route replacement and existing launch cancellation | PASS |
| Focused integration and final review regressions | PASS; actor/concurrency, final quit persistence, actual startup-context overrides, blank TUI, large/overlapping catalogue, preference reload and 150-PTY eviction covered |
| Native OpenCode 1.19.3 Host recovery | PASS; exact session, original configuration path, same record/new attempts; missing file blocked |
| Native OpenCode TUI/history and configuration precedence | PASS; three real TUI launches show exact synthetic conversation; external same-file edit A to B applies on next launch; project configuration C overrides B; zero prompts sent |
| Release build, independent acceptance bundle, strict signatures and system SQLite linkage | PASS |
| Live GUI/Host publication guard | PASS for both executables, including a launchd-style short argv[0] |
| Final full suite after review fixes | 562 tests / 66 suites PASS, 110.000 seconds after native registration fix; native fixture test intentionally opt-in and separately PASS |
| Final native Host recovery rerun | 1 test PASS, 1.812 seconds |
| Final debug/Mac/release builds | PASS |
| Final packaging rerun from current source | PASS; production bundle untouched |
| Native GUI launchd registration, quit/reopen, GUI crash and Host crash | PASS using system screenshots and keyboard/mouse input in the isolated app |
| Native GUI exact OpenCode recovery and original-file reread | PASS: same synthetic ID, same record, new terminal attempts; model Synthetic to Synthetic B after editing the original file; zero messages |
| Current workspace bundle and first-upgrade metadata | PASS: no mapped old executable at publication; `123` metadata imported as interrupted, original config library/workspace preserved |
| Actual Mac logout/reboot | NOT RUN; requires separate explicit authorization |

The first full run had 545 tests with 13 issues: old OpenCode shell-start assertions and an initial control event violating the existing client update ordering. The event assertions now validate the new launch context, and initial control travels through an attachment callback; the focused 41-test rerun passed. The final 562-test run is recorded separately, not inferred from that focused result.

## Independent review and follow-up

One fresh reviewer reported nine Important findings; the fix pass addressed all nine: re-read recovery metadata and serialize Forget; preserve effective return-to-shell state; use direct managed recovery for exact launch context; flush observed end state before acknowledging quit; reattach retained ended screens; allow bounded large catalogue replies; explicitly reopen a blank OpenCode TUI; reload the correct namespace's preferences for new launches; and coalesce concurrent same-ID request waiters.

Further regressions found and fixed two related issues: coalesced catalogue updates could miss an exit before runtime-screen eviction, and shell recovery could lose its selected OpenCode configuration reference. Structured process-end observations now preserve all 150 tested records while runtime screens stay capped at 100. Overlapping catalogue snapshots share an aggregate 64 MiB queue budget; deltas have a separate 1 MiB budget. No-progress history loading aborts workspace deletion and preserves its metadata.

Two Minor follow-ups are deferred: reconnecting attachments do not replay effective focus until the next actual focus transition; and explicit validation of pre-existing SQLite WAL/SHM companions is not yet implemented, although the main file and owner-only parent are validated. These remain minor follow-ups after native GUI/registration acceptance. Native child-session prompt attribution also remains an evidence limit; the program labels recovery identity as the last confirmed conversation and requires confirmation.

Recovery confirmation is per record rather than a bulk command. Managed OpenCode recovery uses the existing direct launch path so login files cannot overwrite the confirmed context. Prior uncommitted changes and local evidence are retained. No commit, push, Home Applications installation or Mac reboot was performed. The workspace app was rebuilt after confirming the old process had already exited; its production LaunchAgent then registered successfully. Only owned acceptance processes were deliberately terminated during testing.

## Native GUI findings and evidence

First native launch exposed a ServiceManagement assumption missed by unit tests: a valid bundled agent with no BTM registration record returned `.notFound`. A separate signed probe reproduced status 3 before registration and status 1 after registration. The GUI previously refused that state. It now validates both bundled executable and agent plist, then registers either `.notRegistered` or `.notFound`. The native first-launch check observed RED before this fix and GREEN afterwards. A launchd Host also exposes short argv[0], so the publication guard now checks mapped executable files with lsof; an actual short-argv fixture observed RED then GREEN.

System screenshots confirmed: file Browse opens/responds; saved config is selectable for new OpenCode; keep-running quit/reopen and owned GUI SIGKILL preserve Host PID 42137 and shell PID 43332; end-tasks quit retains the named record and available ended screen; owned Host SIGKILL marks records interrupted and prompts on the next GUI launch without replay. The native recovery form explicitly selected the synthetic conversation once, then prefilled that same ID and original config after another Host loss. Two successful recoveries share record F436CDD1-EE27-4F34-BD41-13FE987929C0 with distinct attempt IDs. The second TUI displayed Synthetic B after the same original config file was edited. Its database contains zero messages, matching the zero-token screen.

A history-only TUI launch emitted no authoritative conversation selection; the recovery form correctly left ID empty rather than guessing. Explicit selection remains necessary for this case. The isolated HOME also initially lacked a Homebrew PATH, and preflight blocked launch without creating a PTY; adding a test-only `.zprofile` resolved the fixture environment.

Evidence: `.superpowers/sdd/2026-10-24-persistent-terminals-and-opencode-resume/native-gui-acceptance.json`, `gui-evidence/`, `native-registration-{red,green}.log`, `launchd-guard-{red,green}.log`, `registration-full-tests.log`, `registration-package-acceptance.log`, `production-build.log` and `legacy-import-{check,live}.log`. Acceptance GUI/tasks/Host are stopped; its isolated registration and catalogue remain for reproducibility. Production GUI and idle Host remain running.

## First upgrade and local deployment

An older in-process executable cannot transfer its PTYs to a separate service. The old GUI was observed to have exited during acceptance, without an agent termination command targeting it. Publication proceeded only after checking both executable mappings. Its previously observed shell `123`, directory and `验收保留` workspace assignment were imported as one interrupted metadata-only record with a fresh durable identity. No old process or transcript was migrated and no command was replayed. The typed importer was verified against a temporary catalogue, including refusing a second import; the real import required an empty catalogue and acquired Host ownership. Original preferences were backed up and the configuration library/workspaces compared unchanged. The production app now presents recovery confirmation; no shell was automatically reopened.

The current local release bundle is ad-hoc signed. This is not a notarized release, macOS 14 runtime acceptance, a real reboot test, or an assurance that interrupted model/tool operations resume automatically.
