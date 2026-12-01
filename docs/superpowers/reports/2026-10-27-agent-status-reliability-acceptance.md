# Agent status reliability acceptance

Date: 2026-10-27 (Australia/Sydney). Base: `a0981b0b7e98418cf90c4654cb487fbcf93bc875`.

## Delivered behavior

Both requested batches are implemented together. Runtime identity comes from the
executing bundle and is captured eagerly for both the GUI and Host lifetimes; unknown identity stays
unknown. Settings distinguishes unknown/older status implementations. Status
details explain source, observation time, selected/root session, request count,
active descendants and the independent previous turn result.

OpenCode reports current activity separately from results. Busy observations no
longer restart turn timing or leave a completed badge sticky. The TUI bridge tracks
the actual selected route, aggregates only the owned root subtree and retains
multiple independent blockers. Root completion while descendants remain active is
history, while the current badge still reports working or waiting.

Each launch has fresh attribution and private module/configuration files. The Host
checks schema, launch ID, sequence, selection generation and a bounded acyclic
session graph before applying a report. Attributed invalid data, incomplete
snapshots, disposal and heartbeat expiry fail closed. A fresh complete snapshot can
restore activity; it cannot reconstruct a conclusion missed during a monitoring gap.

## Comparison applied to MuxHaven

[herdr's TUI bridge](https://github.com/herdrdev/herdr/blob/master/src/integration/assets/opencode/herdr-tui-session.js)
provides the relevant model for route selection, ancestry, independent blockers,
snapshot/delta reconciliation and cancelled-tool cleanup. Its separate v1/v2
entrypoints informed our version boundary. MuxHaven keeps normalization in its
existing Host, adds per-invocation sequence/generation validation and keeps turn
results separate from current activity.

[cmux's OpenCode integration](https://github.com/manaflow-ai/cmux/blob/main/Resources/opencode-plugin.js)
tracks lifecycle and prompt/execution boundaries, including resumable shutdown
interruptions. MuxHaven adopts that lifecycle distinction while retaining its
stricter rule: idle or disappearance from a busy map cannot prove success. Neither
reference's UI or runtime architecture was transplanted into the native Host.

## Verification

- Baseline before this branch: 658 Swift tests / 78 suites passed.
- RED/GREEN regressions cover independent result history, legacy Codable input,
  immutable build identity, scoped launch configuration, child/request ownership,
  stale launches/selections, hydration races, lease loss and recovery.
- Executable production JavaScript: 16 tests passed with `node --test
  --test-isolation=none scripts/opencode-bridge/bridge.test.mjs`. Tests use actual
  Unix sockets and SDK-shaped fixtures; they execute the script embedded in the
  production launch generator.
- Runtime receipt writer, native source inventory and running-executable packaging
  refusal tests passed (one Python test each; the refusal test covers four cases).
- Final native suite after all review fixes: **682 tests / 83 suites passed**,
  276.706 seconds.
- `swift build` and `swift build --product MuxHavenMac` passed. A separate scratch
  build directory isolated this final run from release packaging.
- `bash scripts/app/test-build-app.sh` passed: release assembly, helper/framework
  isolation, metadata/icon, signing, relocation, the actual Strings resolver in
  English/Chinese, short PATH and running-executable/safe-path refusals.
- The standalone localization probe's compile command now includes its existing
  Foundation-only StatusIndicatorSpec dependency; the first packaging run exposed
  that missing test dependency after signing/relocation had already passed.

The first full branch run exposed five legacy monitor tests still expecting busy
observations to reset a turn. Their exact event-order expectations now distinguish
actual prompts from activity observations; the 150-event slow-consumer test still
checks every event. A separate regression verifies immediate monitoring loss for
an unsupported report from the current launch.

## Real OpenCode smoke test

`scripts/opencode-bridge/real-smoke.py` launches a disposable production Host with
its own namespace, catalogue, HOME, XDG directories and project. It uses canonical
built-product paths so normal hook verification is exercised. Two native OpenCode
sessions are seeded using a loopback-only temporary server; no prompt is submitted
and no provider/model request is made.

Observed with installed OpenCode **1.19.3**, status implementation revision **2**:

- The generated plugin loaded in the real TUI and reported the resumed selection.
- API-driven TUI selection A → B → A updated the Host's bound root each time.
- Idle after selection never created a completed result.
- Recovery targets were attributed as explicit TUI selection.
- Both generated artifacts had mode 0600.
- Every owned terminal was ended and forgotten; the isolated Host was stopped.
- Repeated with `--host build/MuxHaven.app/Contents/MacOS/muxhaven-host`: the actual
  packaged Host hello matched its bundled source receipt and Info.plist version/
  build, and all selection, artifact and cleanup checks passed again.

The disposable HOME needs an Application Support parent, and development products
must use their canonical build path. Initial probe attempts lacked those fixture
conditions; no existing user session or installed Host was operated on.

## Independent review

A fresh-context reviewer inspected the complete implementation range. No Critical
or Minor findings were reported, and the declined-to-judge list was empty. All four
Important findings were reproduced by failing tests and fixed in one pass:

| Finding | Correction and regression |
| --- | --- |
| Missing or newly visible v2 child could yield authoritative idle | Require every family identity and hydrate each new member's status; a late cached running value cannot override an observed execution conclusion. |
| Failed v1 ancestry lookup was cached forever | Retain only in-flight promises, evict on settlement and permit bounded retry. |
| Unrelated session traffic exhausted the current scope | Filter and prune foreign metadata/activity/requests; a bounded fresh generation recovers owned-scope overflow. |
| GUI identity was lazy until Settings | Capture when AppModel starts, and use that immutable value for both display and Host comparison. |

The five added socket regressions failed against the reviewed source and passed
after the fixes. The GUI startup-capture regression also failed before the fix;
focused Swift status/runtime/model tests then passed 19/19. JavaScript passed 16/16.
Signed-bundle packaging and the packaged Host's real OpenCode smoke passed again
after the fixes. The complete Swift suite passed 682/682 after this pass; both required builds
passed. There are no deferred review findings. Exact results are in Verification.

## PR integration verification

Before squash-merging PR #36, integrated current main
`c2782462b71ae3a52c346c265ad8ab38c06a101d`, including retained elapsed time,
native harness marks, shared loading-ring animation and OpenCode background fixes.
Git merged the changes without conflicts. Verification of combined code head
`478deaab78ae407e2d8ae3027a9ef7a53e43d046` passed:

- 708 Swift tests / 85 suites, 276.290 seconds.
- All 16 executable JavaScript bridge tests.
- `swift build` and `swift build --product MuxHavenMac`.
- Runtime provenance and native project source inventory tests.
- Full signed-bundle packaging, relocation and English/Chinese resource checks.
- Real OpenCode 1.19.3 smoke against the packaged Host: source identity, initial
  selection, A -> B -> A, idle without completion, explicit recovery, private files
  and owned-process/session cleanup all passed.

GitHub reported no PR check runs or commit statuses; the repository's release
workflow is manual. The local results above are the merge verification record.
This documentation-only update does not change the verified product code.

## Acceptance limits

This branch is not installed or released, and the user's running Host has not been
replaced. Existing OpenCode invocations do not retroactively load the new plugin.
The source receipt identifies a running build, not an arbitrary current checkout.

Live acceptance establishes plugin loading, private artifact delivery, selected
session attribution and selection-only idle behavior for OpenCode 1.19.3. The
reported 1.19.4 screenshot version was not installed here. v2, permission/form/tool
races, busy-after-result and completion recovery have executable fixture/reducer
coverage; they are not claimed as live v2 or provider acceptance. UI changes compile
and pass model/localization tests; no visual UI acceptance or real reboot was run.

## Engineering decisions

- Preserve the existing generic execution-start timing contract. Adapter busy
  observations use activity resynchronization, so only captured prompts start a
  measured turn. Cost if wrong: an adapter could misclassify a start; regression
  tests cover this boundary.
- Send the existing bounded ingress envelope directly over the same-user Unix
  socket instead of spawning a hook for every heartbeat. Cost if wrong: transport
  drift; executable socket and Swift ingress tests pin the shared format.
- Opt in to a versioned hook launch query so old wrappers keep their argument
  protocol. Cost if wrong: enhanced launch falls back to SSE rather than passing
  bridge metadata to OpenCode as command arguments.
- Embed the dependency-free plugin in Ingress so SwiftPM and native packaging use
  the same bytes. Cost if wrong: maintainability of a raw string; executable tests
  extract and run the production source.
- Move to an isolated Git worktree after another chat changed elapsed-display files
  in the original checkout. Only verified task-owned files were transferred and
  restored there. Cost if wrong: later integration needs a conflict review; other
  chat changes and live terminal processes were preserved.
