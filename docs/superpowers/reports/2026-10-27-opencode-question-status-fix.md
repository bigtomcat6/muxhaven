# OpenCode question status repair

Date: 2026-10-27 (Australia/Sydney).

## Cause and scope

The v0.1.4 SSE adapter recognizes permission requests but ignores
`question.asked`, `question.replied` and `question.rejected`. If the previous turn
is completed, opening a question cannot replace that result with waiting activity.
An uncommitted assistant success candidate can also survive the ignored request.

The current checkout already includes a newer TUI bridge that aggregates questions
and permissions. This repair covers the remaining SSE fallback in the existing
Host adapter and turn reducer; it does not change the bridge, UI or wire schema.

The protocol was checked against OpenCode 1.19.4's
[question schema](https://github.com/anomalyco/opencode/blob/v1.19.4/packages/schema/src/v1/question.ts)
and [question service](https://github.com/anomalyco/opencode/blob/v1.19.4/packages/opencode/src/question/index.ts).
All test prompts, answers and provider responses are synthetic.

## Behavior

- Parse complete question lifecycle events, including optional tool and question
  flags. Unsupported attributable question shapes invalidate monitoring authority.
- Track pending question and permission identities independently inside the Host.
  Matching replies and question rejection remove only their own request; unrelated
  or duplicate resolutions cannot resume work.
- Pending requests override busy, retry and idle observations. Assistant stop
  messages cannot authorize success while input is pending. Asking or resolving
  a question invalidates the earlier success candidate.
- Preserve the previous result as history while current activity waits. Dismissing
  a question does not establish cancellation, failure or success of the whole turn.
- Clear request tracking on transport loss, session changes and terminal outcomes.
  A new prompt in the same session does not silently dismiss an unanswered request.

## Test-first and review evidence

The new parser/reducer/tracker and production-monitor regressions first failed
with **15 issues across six tests in two suites**. The HTTP integration test only
replaces transport; production parsing, identity checks and ordered reduction run.

After correction, **51 OpenCode tests in six suites passed**, including the new
regressions, existing adapter validation, monitor lifecycle, turn attribution and
activity/history tests. All **16 executable TUI bridge tests passed** as well.

An independent read-only review found no actionable defects. Its non-blocking
recommendation was additional explicit lifecycle tests for pending requests across
new prompts, cancellation and transport loss; these paths were reviewed in source.

## Complete-suite and build verification

- `swift test --no-parallel`: passed **720 tests / 88 suites** across all five
  reported runs (95, 21, 1, 485 and 118 tests). The Host's 485-test run completed
  in 411.166 seconds; no failure diagnostics were reported.
- `swift build`: passed.
- `swift build --product MuxHavenMac`: passed.
- `git diff --check`: passed.

The serialized full-suite mode follows the repository's existing verification
record; this does not claim a new default-concurrency acceptance run. SwiftPM first
required compiler-cache access outside the workspace sandbox; the initial sandbox
failure was environmental and preceded the successful RED run.

## Real OpenCode acceptance

A disposable production Host launched real OpenCode **1.19.4** using a private
HOME, XDG roots, project and loopback-only synthetic model provider. This exercised
the existing TUI bridge, complementing the new SSE monitor regressions:

- Complete a baseline turn, then ask a real question in the same root.
- Observe Waiting for input with exactly one pending request and the previous
  completion retained only as history. Waiting remains stable before answering.
- Reply through OpenCode's question API and observe the next explicit completion.
- Ask another question, reject it, and observe Idle with zero pending requests and
  no invented new result.
- Verify selected-session attribution, private generated files and cleanup of all
  owned terminals. The disposable Host and owned OpenCode processes were stopped.

Probe failures were retained: the first assumed every API response contained JSON,
but prompt submission returns HTTP 204; two later attempts incorrectly required
a new completion after rejection. The observed rejection protocol ends idle with
no new result. The final probe checks that contract explicitly and passed.

Private evidence, including these failed attempts and the final live probe, is
under the ignored `.superpowers/validation/opencode-question-status/` directory.
The installed application, running personal Host and existing user conversations
were not replaced or operated on. This is source-level verification, not release
or visual GUI acceptance.

## PR integration verification

The repair was moved to `hao/cwt/fix-opencode-question-status`, based on current
`main` commit `a234e7c64e479170544ce875b39284f8fcc6cdbb`. Only the two Host source
files, new regression test file, plan and this report are included in the PR.
Unrelated local diagnostic reports were preserved.

The combined tree passed `swift test --no-parallel`: **720 tests / 88 suites**
(95, 21, 1, 485 and 118 tests), with the Host run completing in 331.856 seconds.
All **16 executable bridge tests**, `swift build`,
`swift build --product MuxHavenMac` and `git diff --check` passed again.
The repository's release workflow is manually dispatched; these are local
integration results, not a claim of PR-triggered CI or a new release.
