# Background Host harness discovery investigation

Status: v0.1.1 published; affected-Mac discovery and automatic startup accepted (6/6 real executions). TUI/hook/service-lifetime observations remain separate follow-ups.

## Observed failure

v0.1.0, Cloud build 12, reports `opencode not found in the login shell` during
automatic startup on another Mac. Its actual running Host reports parent bundle
version 12. OpenCode 1.18.35 runs from an ordinary MuxHaven Shell session.
The account login shell can resolve OpenCode, Claude Code and Codex.

## Evidence and limits

| Context | Result |
| --- | --- |
| Interactive login shell from the system terminal | All three paths resolved; 1.231 seconds |
| Minimal HOME/USER/LOGNAME/SHELL environment and system-only initial PATH | All three paths resolved |
| Null stdin/stderr and stdout pipe | Expected OpenCode marker |
| Same probe from `/` | Expected marker; 1.287 seconds |
| New session without a controlling terminal | gitstatus initialization warning, then correct marker and exit 0 |
| New session, `/`, null stderr, minimal environment | Correct marker and exit 0; 1.333 seconds |
| Fresh real OpenCode request through the running Host | Failed after 5.078 seconds with generic not-found |
| Controlled OpenCode through that same Host | Created in 0.126 seconds; lookup and PTY profile ran; fake executable actually invoked |
| Controlled Claude Code through that same Host | Created in 0.126 seconds; lookup and PTY profile ran; fake executable actually invoked |
| Controlled Codex through that same Host | Created in 0.124 seconds; lookup and PTY profile ran; fake executable actually invoked |

The diagnostic confirmed cleanup of its private-directory sessions. It did not
print terminal transcripts, credentials or dotfile contents. Real `created`
would prove discovery and PTY allocation only; the private fake-executable
markers establish actual controlled execution.

The target Host's HOME, USER, LOGNAME and SHELL match the account; its initial
PATH contains system directories only, with no ZDOTDIR, TERM or PWD override.
These observations do not support a missing-installation or simple PATH fix.
The detached-shell gitstatus warning alone does not establish the cause: that
probe still completed within the existing five-second budget.

## Confirmed failure mechanism

The affected Mac's onsite Codex report (2026-10-25, final check 16:27:09 AEDT)
confirmed that real profile initialization remains pending at the five-second
deadline. The resolver folds that timeout into nil and caches it for 60 seconds;
the Host then reports the installed tool as not found. This is not evidence for
changing signal masks or EOF handling.

Two nvm.sh sources with default auto-use are the main measured startup cost.
Changing only those sources to --no-use in private configuration copies reduced
real Host creation to 1.783–2.086 seconds. All three real harness executables were
observed in both rounds (6/6); removing the temporary override restored roughly
five-second calls and intermittent failures. User dotfiles remained unchanged.
Actual executable observation does not establish OpenCode TUI readiness: its
brand text was not seen during the observation window.

Independent detached-shell Background-clamp controls averaged 4.613 seconds,
against 1.233 seconds without the clamp (three alternating pairs). The installed
agent and live launchd job both use Background. Two taskpolicy -B operations
returned zero but the readable Darwin background priority stayed 0→0; they did
not establish removal of launchd's QoS clamp. A direct live Background/Interactive
Host comparison remains unverified. Interactive is the appropriate policy for
user-requested terminals; it is not presented as the sole proven cause.

The second diagnostic version sources normal zsh startup files at top level,
records only stage/timestamp/PID in a private directory, and samples only the
recorded shell's process state. It perturbs startup by routing ZDOTDIR through
shims and loading zsh/datetime, so a traced pass cannot establish an
uninstrumented pass.

## Repair and upgrade contract

- Allow a bounded 15 seconds for login initialization; retain cancellation,
  16 KiB output limit, executable validation and owned-child kill/reap.
- Separate definitive absence from initialization timeout, exit failure,
  invalid response and process errors. Cache only success and proven absence.
- Keep transient GUI availability failures selectable and retryable.
- Package an Interactive LaunchAgent and inspect that actual archived plist.
- Preserve old Host sessions until an explicit maintenance action. Replacing
  files or logging out alone does not establish SMAppService re-registration.
  Never use a cached idle list or the old stopIfIdle implementation as an
  automatic permission to unregister a running service.

## Validation contract

- Preserve the original checkout and immutable published v0.1.0.
- Reproduce the identified failure in a regression before changing production.
- Native build/test and distribution run in Xcode Cloud; GitHub orchestration
  remains on the existing tokyo-s2 runner.
- Exercise automatic startup of all three harnesses through an independent
  Host, including the actual fake-executable invocation rather than allocation.
- Preserve cancellation, output bounds, executable validation and owned-process
  cleanup. Distinguish a discovery failure from actual executable absence.
- Reserve and publish v0.1.1 only after the fix has been verified and reviewed.

## Executed validation

- Python archive guard: the real archive inspector initially accepted all three
  invalid packaged policy fixtures (Background, Standard and unspecified). After
  the guard was implemented, the full Python release suite passed 108 tests in
  6.509 seconds. A sandboxed attempt could not inspect watchdog-owned child
  processes and had three cleanup errors; the process-metadata-enabled run is
  the reported full-suite pass.
- Cloud build 13, `dc6feae7-d4b6-4e37-b2f1-013c1bf28ebc`, source
  `8179218f40d25bdabc48eed65aa52952f45c463e`: regression baseline failed as
  expected. Six-second initialization failed at 5.022 seconds; transient exit
  failure was cached; Host failure text incorrectly reported absence. The full
  run had 570 tests/67 suites and eight issues in 401.667 seconds.
- Three additional baseline issues came from the new independent-Host fixture:
  `.build/debug` is a symlink alias intentionally rejected by the Hook locator.
  The fixture now launches the canonical build path. Production Hook validation
  remains intact. These fixture issues are distinct from the five causal
  discovery assertions above.
- Cloud build 14, `4f0a4820-e316-4f6c-b715-e472bdf7cd66`, source
  `e747e4d3f62bc1ea63da8c545ace20065e0be516`: the three causal regressions,
  all three independent automatic invocation cases, legacy hello compatibility
  and refresh sequencing/error handling passed. The full suite failed with
  18 issues because an old shared PanelLaunch shell fixture matched the old
  private command source literally. The fixture was changed to execute the
  real probe under its synthetic login PATH; no production fix was added.
- Cloud build 15, `09902e6e-a655-4b67-bb22-973ee9b748ae`, source
  `b517bb4f7efbd8adadc28e4550bc50ac79fc17e7`: **SUCCEEDED**. The full native
  suite passed **576 tests in 69 suites, 390.117 seconds**, followed by
  `BUILD SUCCEEDED` from the Xcode workspace. Slow initialization passed in
  6.206 seconds; all three independent automatic invocation cases passed in
  2.823 seconds. This diagnostic BUILD action performed no distribution
  packaging, signing, notarization, upload or release reservation.

Independent whole-branch review found no Critical or Important issue. One minor
test-only cleanup item is deferred: the independent Host test leaves its unique
temporary socket/lock directory after its owned child exits. This does not
change distributed Host behavior.

The subsequent [field acceptance](2026-10-25-v0.1.1-field-acceptance.md) verified
live Interactive scheduling, user-confirmed maintenance and six actual harness
executions on the affected Mac. OpenCode TUI readiness, Codex hook metadata and
detached backend lifetime remain separate observations. No local native build,
app launch/install, signing or service registration was performed by the central
development agent; installation and maintenance were performed onsite.

## Distribution gate follow-up

PR #21 merged as `ae50e354e38733fdae8c8795a0181c8056190384` after Cloud
validation. Release run #17 (`40168172980`) then failed before version reservation:
108 Python policy tests ran in 42.412 seconds on the one-CPU Tokyo runner, with
three watchdog fixture timing failures. No v0.1.1 tag, draft, Archive or signing
operation was created by that failed run.

The affected tests used 0.2-second diagnostic budgets and a 0.16-second partial
output silence budget, which did not reliably accommodate interpreter startup
and scheduling on that runner. Test-only budgets now have sufficient margins.
The one-sample case waits for a real diagnostic receipt before its second silent
period; the stderr case emits for longer than its silence limit, preserving the
assertion that stderr resets the timer. A fork receipt proves that the inherited
pipe case actually created its descendant. No assertions or cases were removed.
Production watchdog limits, native tests, signing and release policy are unchanged.

The revised full Python suite passed 108 tests in 19.320 seconds locally with
owned-process inspection allowed. The final release run repeated this gate on
Tokyo before reserving v0.1.1, as recorded below. The distributed application
source is unchanged from the successful Cloud candidate.

## Published v0.1.1

- Release: https://github.com/bigtomcat6/muxhaven/releases/tag/v0.1.1
- Immutable source/tag: `7e95ff5fa6adf88ec37b3e27dea239e50fd76205` (PR #22).
- Tokyo release run #18: `40169100483`, **success**. Actual runner:
  `muxhaven-release-20261025-063542`, with the required Tokyo/self-hosted labels.
  The full Python policy gate passed **108 tests in 51.781 seconds** on the
  authorized one-CPU runner. Both earlier queue waits respected unrelated jobs.
- Formal Cloud build **16**, `c05b62d9-32b7-4457-8f3a-a759bd57df28`, **SUCCEEDED**.
  Required Archive action: `6ed32db4-c071-4c4b-8d3c-c69c021a92b5`.
  Native validation passed **576 tests / 69 suites in 393.812 seconds**, including
  all three independent automatic invocation cases (2.749 seconds), followed by
  `ARCHIVE SUCCEEDED`.
- App notarization: `7524f3de-e469-4c3c-a96a-463231146f9c`, **Accepted**.
- DMG notarization: `7863ff30-d864-479c-a883-cb65f81fae30`, **Accepted**.
  Both tickets were stapled and validated; Cloud uploaded exactly three assets.
- GitHub release ID `423192618`, published `2026-10-25T06:50:54Z`.
- `MuxHaven-0.1.1-macOS-arm64.dmg`: **5,817,130 bytes**.
- SHA-256: `7327dc967c0e3b61365318b7e8f4ece18db324bcf81e2ae0966480bebee0a054`.

The final published files were downloaded to `~/Downloads/MuxHaven-v0.1.1/`.
An independent read-only audit passed 24 command checks and additional metadata
assertions: checksum/size, exact source/Cloud receipt, version 0.1.1/build 16,
Developer ID Application Hao Zhang (`XD63JV858G`), signed app/Host/Hook with
hardened runtime and timestamps, arm64 only, minimum macOS 26.0, valid app/DMG
staples, and the actual packaged Interactive LaunchAgent. The DMG was mounted
read-only and detached; the application was not installed or launched locally.

Local `spctl` returned zero but reported `override=security disabled`. Therefore
this local audit does not prove enforcement by a clean Mac's Gatekeeper. Cloud
assessment passed. The later onsite report verified installed build 16, explicit
Host maintenance, live job/version/capability and two rounds of actual execution
under the original nvm configuration. It does not establish clean-device
Gatekeeper enforcement or acceptance of all interactive tool features.

Temporary validation workflow `0ca9e55e-1492-4c97-8b3b-a6f29bfa108e` was disabled
after all diagnostic builds completed; its history/artifacts were retained.
Only this task's verified unpublished diagnostic tags were removed. The existing
production workflow, the original dirty checkout and published v0.1.0 were preserved.

## Implementation decisions and remaining limits

- The measured initialization/deadline/cache failure justified the bounded
  15-second repair. Interactive is an appropriate terminal policy; direct live
  Background/Interactive target causality remains unverified, so it is not
  presented as the sole cause. Cost if this inference is wrong: policy benefit
  may be smaller, while the corrected deadline and failure semantics still apply.
- Explicit destructive maintenance was selected instead of automatic idle
  migration. User confirmation permits ending all background terminals; cancel
  preserves them. The old stopIfIdle race is not used as a safety guarantee.
  Cost: users need a maintenance window before using the updated Host.
- Authorized publication through the main-only CI required reviewed PR merges;
  no separate integration confirmation was requested. No failed gate was bypassed.
  The additional test-only PR fixed a newly observed release gate; native source
  identity was checked and the final CI revalidated the exact reserved commit.
- Cloud/packaging evidence is distinct from field acceptance. The onsite handoff
  has now confirmed the targeted startup repair; TUI, hook and detached-backend
  observations remain unresolved, so they are not presented as fully accepted.
- Deferred minor: the independent test's owned temporary socket/lock directory
  cleanup can be improved separately. No production resource cleanup was changed.
