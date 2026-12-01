# OpenCode active monitoring acceptance

Date: 2026-11-02
Status: Implementation and automated/disposable native validation complete. No personal live adoption.

## Scope and behavior

The approved [design](../specs/2026-11-02-opencode-active-monitoring-design.md) and
[plan](../plans/2026-11-02-opencode-active-monitoring.md) replace historical-family
traversal with a bounded live observation graph. It includes selected/native
roots, running sessions, pending permission/form owners, and the ancestors needed
to prove ownership. Historical idle children no longer occupy the live graph.
The existing event subscription remains; there is no connection per child.

Both selected status and native-tab attention use fresh active and location-scoped
request snapshots. Returning children require exact ancestry. Observations that
arrive during discovery invalidate the earlier read until their ownership can be
resolved. Confirmed deletion retires pending discovery instead of poisoning future
reads. Actual live-scope overflow is recoverable after the live set shrinks.

Retired child event replay cannot resurrect activity. The bounded retirement
observation fence applies only to child deltas from the same-machine upstream;
fresh snapshots still supply activity if the wall clock moves backward. Root
results retain durable-sequence and execution-identity protection. Disappearance,
retirement, and an idle snapshot never establish a successful turn.

The bridge reports upstream connectivity separately from completeness. Accepted,
attributed, increasing-sequence reports renew receipt liveness even when their
state is incomplete. Replays and malformed reports do not renew it. Ingress loss
overrides earlier incomplete-state evidence. The GUI distinguishes **Snapshot
incomplete / 快照不完整** from **Monitoring disconnected / 监控连接已断开**, with
different static indicators. Existing unconfirmed-attention precedence remains.

The status implementation revision is 5. The existing wire monitoring enum and
legacy optional decoding remain compatible; an older Host does not advertise the
new health semantics. Existing attachments remain usable.

## Automated evidence

| Check | Result |
| --- | --- |
| Complete Node bridge suite | 126 passed, 0 failed |
| Focused Swift bridge and presentation suites | 69 passed, including ingress loss, transport lease, legacy decoding, AppKit glyph resolution, and both status presentations |
| Import-safe native smoke-tool tests | 30 passed |
| `swift build` | Passed with current debug helpers rebuilt |
| `swift build --product MuxHavenMac` | Passed |
| Complete `swift test -c release --no-parallel` | 1,187 passed across all five test targets; exit 0 |
| Generated plugin source-budget regression | Passed with the actual bridge launch options substituted |
| `git diff --check` | Passed |

The Node regressions include 200 and 1,000 historical children, inactive pending
requests, nested/foreign ownership, child turnover beyond 128 identities,
readmission, real live-set overflow/recovery, races in both selected and
unselected scope discovery, deletion, replay across a later execution epoch, and
upstream freshness independent of local heartbeat. The generated production
plugin, including its launch options, remains below the unchanged 65,536-byte
source limit. No launch/payload bound was raised.

## Independent review

One independent whole-branch review found four important issues: racing new-owner
discovery, replay after retirement, deleted-owner discovery poisoning, and stale
incomplete evidence after ingress failure. Each received a failing regression
before its fix. The deletion and replay coverage was also extended to native
attention and the next active epoch. There were no critical or minor findings.
The reviewer did not claim real-provider, physical-interaction, or full-suite
acceptance. The coordinator subsequently completed the full release suite;
provider and physical-interaction boundaries remain explicit here.

## Disposable native OpenCode evidence

The native selection harness used the installed exact OpenCode 2.2.0 executable,
the candidate debug Host, a fresh private HOME/XDG/project, a random Host namespace,
and no inherited provider credentials. It seeded 200 empty historical children
under one root before starting two managed TUIs. Both roots bound to live
monitoring and reported idle without creating a turn result. Private loader modes
were verified. No model prompt or permission/trust/login answer was submitted.

The final private run reported: `passed=true`, `historical_children_seeded=200`,
`independent_initial_bindings=true`, `idle_without_completion=true`,
`owned_terminals_cleaned=true`, `owned_processes_cleaned=true`, and
`official_binary_unchanged=true`.

This run used a private copy of the existing smoke script. It added only the empty
historical children and ended the complete throwaway terminal cohort in one
cleanup request. The original per-terminal cleanup first encountered the
conservative shared-service cleanup refusal while another fixture client
survived. That original attempt failed overall despite successful binding; it is
not recorded as a passing stock smoke invocation. The cohort variant used only
IDs returned by its random disposable Host and verified that all its records and
owned processes were gone. Production cleanup authorization was not weakened.

This establishes native loader/selection behavior with historical children, not
real-provider permission delivery or physical terminal/window acceptance.

## Verification qualifications

- The initial full debug baseline already had timing failures in
  `OpenCodeMonitorTests`, `PTYReadEOFTerminationTests`, `BudgetIsolationTests`, and
  `LocalTerminalHostTests`, followed by a non-progressing worktree fixture. Only
  that task-owned runner and its controlled child were ended.
- Explicit serial debug execution avoided that concurrency pattern but spent a
  long time in the unchanged measurement-only `EncodeCostTests` workload. A stack
  sample identified that workload; only the disposable test runner was bounded.
  The complete release rerun passed, including the measurement tests and all
  worktree tests. This is full-suite release-configuration evidence, not a claim
  that the default debug run passed.
- An intermediate release run found an outdated revision-4 assertion and tests
  invoking stale debug helper binaries. The assertion now covers revision 5,
  and all debug helpers were rebuilt before the final complete rerun.
- One existing native-strip ScrollBox test failed once during a complete Node run,
  then passed in isolation and in a complete 126-test rerun without a code change.
- A separate simulated GUI fixture was staged with service registration disabled.
  The UI observation tool returned only after a long delay, when its synthetic
  peer was unavailable. This attempt is inconclusive; it does not establish
  window-level label acceptance. The fixture app/peer were stopped. Automated
  Core/AppKit presentation checks passed.
- Physical keyboard, Chinese IME, scrollback, and real-provider permission/form
  delivery were not rerun. No new claim is made for them.

The validation decisions were to use the complete serial release suite after the
debug timing/measurement limitations, use cohort cleanup for the disposable native
fixture, and leave physical/provider acceptance explicit. The remaining costs are
unverified default-debug timing, the original fixture's per-terminal cleanup
limitation, and human/provider acceptance still to perform. None permits changing
personal runtime ownership or weakening production cleanup authorization.

## Personal runtime and delivery

The original personal App and Host remained running with their original process
identities and start times throughout the checks. No personal terminal was
terminated, no running Host was restarted, no generated personal bridge script or
global harness configuration was edited, and no candidate was installed.

The current windows therefore still use the old executing Host/bridge. Source
implementation and candidate verification do not constitute live adoption.
No supported, independently verified non-disruptive reload path was established;
this task does not claim an immediate repair of already loaded personal bridges.
The local candidate is for later controlled adoption while preserving the user's
explicit no-restart constraint. Its generated `runtime-build.json` receipt records
the source commit and dirty state. The focused branch and worktree are retained;
no merge or installation is part of this delivery.
