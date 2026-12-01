# OpenCode root binding and turn completion repair

Date: 2026-10-26, Australia/Sydney.

## Result and scope

The repair prevents child/subagent completion from replacing a root conversation's
status, and prevents an older result from completing an already queued prompt in
the same root. It implements the decisions supported by the
[isolated protocol experiment](2026-10-26-opencode-status-binding-experiment.md).

Work is isolated on `hao/cwt/fix-opencode-status-binding`, based on
`78429d83fe293c07020f45bf777a9d3438d640a8`. The installed application, formal Host,
user configuration and existing user terminals were not replaced or operated on.
The verification below precedes PR integration and does not establish installation
or release acceptance.

## Behavior changes

- Prompt observations are binding candidates. The monitor queries identity-only
  v1 session metadata on its own loopback server and verifies the requested ID,
  root/child relation and launch directory before publishing status or binding.
  Missing scope and unavailable, oversized or malformed metadata fail closed.
- Metadata reads have a two-second total budget, a 256 KiB body limit and no
  redirects. The ordered event consumer awaits each lookup; later events cannot
  overtake its result. The identity cache is bounded and eviction requires another
  lookup rather than promoting unknown sessions.
- OpenCode message identities remain inside the Host adapter. Repeated prompt
  updates are not new submissions. Assistant results must name the latest user
  message in the verified root; results for an earlier queued prompt cannot
  conclude current work.
- A matching completed `stop` is a candidate. Explicit idle commits that result.
  Later assistant activity invalidates the candidate. Busy housekeeping preserves
  a committed result, while new identified work can restart processing.
- Unsupported attributable message/status/error/permission shapes invalidate
  completion authority without inventing a failure outcome. Unrelated event kinds
  remain ignorable. A stream gap clears pending authority, and reconnect headers
  or idle alone cannot complete work missed during the gap.
- Raw `.openCode` push ingress cannot bypass identity and ordered-turn checks.
  Validated monitor observations remain the only live OpenCode status source.
- Scoped launch context is installed only after launch validation. An invalid
  port cannot overwrite the earlier recovery context. The existing native
  recovery validator rejects saved child IDs; it does not guess their parent.

Core wire types, UI presentation, terminal lifetime ownership and dependency
versions are unchanged.

## Test-first evidence and review

The initial new regression suite failed with **27 issues in 11 tests** against
unchanged production code. The primary scenarios cover root/child attribution,
queued work, explicit idle, duplicates, scope and malformed identity responses.

Independent read-only review then identified missing-scope authorization,
unsupported later messages and pending authority surviving reconnect. Their
three regression tests reproduced **five issues** before correction. An invalid
scoped-start regression failed separately. The final review found unsupported
known error/retry events could also preserve a candidate; its parameterized test
reproduced **two issues** before the final correction.

The final focused `OpenCodeTurnMonitoringTests` run passed **19 tests** in
2.019 seconds, including delayed/hung lookups, cancellation, old generations,
unknown errors, invalid metadata and raw-ingress rejection. Saved-child recovery
rejection has a separate native-CLI fixture test. Final source review reported no
remaining actionable findings; that review did not run tests or establish build
success.

## Native build and complete-suite verification

- `swift build`: passed after the final production changes.
- `swift build --product MuxHavenMac`: passed after the final production changes.
- `git diff --check`: passed before final evidence collection.
- Final `swift test --no-parallel`: passed. All five reported runs passed
  (40, 18, 1, 462 and 113 tests; **634 tests** in total). The Host's 462-test run
  completed in **285.303 seconds**. This includes the final unsupported-error
  regression and all pre-existing test cases; no test filter was supplied.

Failures were retained rather than relabeled as passes:

- The unchanged baseline's default `swift test` run failed with 28 Host issues,
  mainly router, handoff and PTY wait assertions. An isolated baseline router run
  passed all 20 tests.
- An intermediate default full run failed with 19 issues. A one-worker parallel
  attempt failed with four issues: two existing handoff assertions and two new
  checks that inspected Foundation's asynchronous transport-cancellation callback
  too early. The new checks now wait for the actual callback; no product timeout
  or old assertion was widened.
- An earlier explicit `swift test --no-parallel` run passed all reported runs
  (40, 18, 1, 461 and 113 tests) before the last known-error regression was added.

The final run uses explicit serialization. Swift Testing's default parallel
execution differs from the displayed SwiftPM default; its supported serialization
option is described in the [Apple Testing documentation](https://developer.apple.com/documentation/testing/parallelization).
The default-concurrency failures remain a verification limitation even if the
serialized run passes.

## Real OpenCode / Host acceptance

An isolated helper linked against the final built Host launched real OpenCode
**1.18.35** through production `LocalTerminalHost`, PTY ownership, zsh integration
and the built `muxhaven-hook`. HOME, XDG roots, configuration, project and model
provider were disposable. The model and small model both used the local synthetic
provider; no real-provider prompt or paid request was needed.

Three rounds passed **40 checks**, including **12 explicit Host catalogue and
recovery-identity checks**:

| Checkpoint, repeated in each round | Agent status | Bound and recovery identity |
| --- | --- | --- |
| Two real task subagents finished, root response still held | Working | Root |
| Root then finishes and explicitly reports idle | Completed | Root |
| First queued result finished, second response still held | Working | Root |
| Second response finishes and explicitly reports idle | Completed | Root |

Monitoring remained Live at each checkpoint. Alternate roots and another prompt
in the same root also completed through the real OpenCode protocol. The helper
exited with status 0 after `host.shutdown()`, and the owned local provider listener
closed. Synthetic data and metadata evidence remain for review.

Initial acceptance-probe attempts passed their status checks but were retained
as failed probe runs because the stdout observer treated SwiftTerm informational
`Unknown OSC code` lines as malformed catalogue JSON. The final observer records
only those exact numeric informational lines separately; any other non-JSON output
still fails acceptance. Nine renderer information lines are retained in the final
summary. This does not establish complete renderer compatibility.

## Evidence and remaining limits

Private evidence is in the ignored directory
`.superpowers/validation/opencode-status-binding/`, including RED logs, focused and
full-suite logs, build logs, the disposable helper, `final-manifest.json`, and
`live-host-final/` metadata/catalogue traces. No transcripts, credentials or
machine-specific paths are added to committed source.

Native GUI badge rendering was not visually reaccepted. Selection of an older TUI
conversation without a prompt remains unobservable; status and recovery metadata
describe the last verified submitted conversation. General permission/question
flows, real providers, future OpenCode versions and the separate v2 protocol are
outside this acceptance. Reconnect remains Monitoring lost until authoritative
recovery; this change does not add a guessed resynchronization path.

## PR integration verification

For [PR #29](https://github.com/bigtomcat6/muxhaven/pull/29), current main
`39c049d71962eeb79e6df33447491e8ce881a416` (UI PR #28) was integrated without
conflicts. The complete `swift test --no-parallel` run passed **659 tests**
(reported runs: 65, 18, 1, 462 and 113); the Host run took 279.833 seconds.
`swift build` and `swift build --product MuxHavenMac` passed on this combined tree.
The reviewed Host source hashes remained unchanged, and the PR diff remains
scoped to the status repair, tests and its documentation.
