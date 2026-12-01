# OpenCode v2 first-turn status repair

Date: 2026-10-28 (Australia/Sydney).

Status: implemented and verified with native OpenCode **2.1.4** and an isolated
candidate Host. This does not install the candidate, replace the personal Host,
or establish full provider/GUI acceptance.

## Failure and cause

The installed MuxHaven **0.1.8 (32)** / `bf336ff9` opens the real 2.1.4 TUI and
can record subsequent turns. A new conversation's first prompt, however, can
briefly display lost monitoring and finish as idle without a recorded result.

The TUI route can identify a new session before the bridge's asynchronous fresh
ancestry lookup finishes. `receive` rejected the observed execution start while
the graph was unresolved. Separately, publishing the provisional incomplete
snapshot made the Host treat ordinary selection initialization as a monitoring
gap and discard its result candidates. An idle snapshot could not repair this:
inactivity is not evidence of successful execution.

The previous smoke covered prompts sent only after an established binding. Its
v2 seed health URL was also incorrect: native 2.1.4 exposes `/api/info`, not
`/api/server/info`.

## Comparison with related implementations

- [cmux TUI integration](https://github.com/manaflow-ai/cmux/blob/b7be2944506244052af5170d944cdfd01e9850c3/Resources/opencode-tui-plugin.js)
  retains early lifecycle events until its UI ownership checks can admit them.
  Its pending-start queue and event-boundary ownership refresh informed the
  repair. MuxHaven retains explicit selected-session attribution and fresh
  ancestry verification; persisted/background tabs are not treated as ownership.
- [ccmux OpenCode TUI integration](https://github.com/epilande/ccmux/blob/7debfa271194be4bf89499c909fdb5c307c215f8/src/plugins/opencode/tui.js)
  checks the current route and family, hydrates request state, and refreshes after
  the native store has processed an event. This reinforces the distinction
  between an early lifecycle observation and an already-ready UI projection.
- The pinned upstream [2.1.4 prompt implementation](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/tui/src/component/prompt/index.tsx)
  admits a new conversation and prompt optimistically before route navigation;
  its [server protocol](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/protocol/src/groups/server.ts)
  supplies the corrected seed health path.

No external plugin was installed or vendored. The references inform the timing
and attribution approach; their idle/result rules and broader tab ownership were
not adopted.

## Repair

- Retain only bounded structural observations for the explicitly selected session
  while its first fresh ancestry lookup is pending. Text/reasoning/usage deltas
  do not consume the queue. The existing 512-event limit and two-second lookup
  deadline remain; there is no persistent history cache or new worker.
- Replay those observations in arrival order only after current ancestry is
  verified. Execution IDs enter the invocation's deduplication ledger at receipt,
  including observations later discarded by a route change or real gap. Only the
  private verified replay path bypasses re-admission of those same IDs.
- Hold the provisional report during healthy selection initialization. A failed
  lookup, unsupported shape, actual upstream loss or freshness expiry still
  publishes incomplete monitoring. Heartbeats cannot renew upstream freshness.
- Preserve explicit start/conclusion pairs, durable sequence validation, selection
  generations, request tombstones, PID/launch attribution and bounded cleanup.
  No Host wire or report schema change was needed; v1 behavior is unchanged.
- Correct the seed health path and add `--scenario first-turn`. Each disposable
  TUI starts at a healthy unbound home screen, creates a native conversation,
  navigates and submits through the SDK without waiting for Host binding first.
  Observation begins immediately after that TUI's private gate, before launching
  the next TUI. A seen monitoring loss fails the run even if it later recovers.

## Verification

The new first-turn and false-gap tests failed before the fix. The corrected
health-path assertion also failed before its implementation change. Additional
red/green checks cover replay of a deferred turn after reconnect and a burst of
2,400 ephemeral deltas during ancestry lookup. Independent source review identified
the ephemeral-queue and late-native-observation issues; both were corrected and
received regressions.

| Automated check on final source | Result |
| --- | --- |
| `node --test scripts/opencode-bridge/bridge.test.mjs` | PASS: 42/42 |
| `python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v` | PASS: 14/14 |
| `swift test --no-parallel` | PASS: 790 tests across five runs; one existing dedicated native-fixture case skipped |
| `swift build` | PASS |
| `swift build --product MuxHavenMac` | PASS |
| `bash scripts/app/test-build-app.sh` | PASS: assembly, relocated signatures/resources, both localizations and running-bundle safeguards |
| `git diff --check` | PASS |

The full Swift runs contain 131, 31, 1, 509 and 118 tests. The skipped
`nativeResumeAndConfigSurviveHostLoss` requires a separate native retention
fixture; the tests below do not substitute for that lifecycle acceptance.

| Native 2.1.4 check | Product/result | Private run ID |
| --- | --- | --- |
| Fresh first turn, final observer | Installed 0.1.8 Host: FAIL, provider replied but no result recorded | `mh-live-yxxlonkf` |
| Fresh first turns in two independent TUIs | Final debug Host: PASS | `mh-live-2grnuplp` |
| Initial bindings, idle without an invented result, private artifact modes | Final debug Host: PASS | `mh-live-lo5uzulb` |
| Already-bound SDK turns and explicit completion, two fixture requests | Final debug Host: PASS | `mh-live-3kcz_cm8` |
| Fresh first turns in two independent TUIs | Packaged candidate Host: PASS | `mh-live-egmqd2ds` |
| Already-bound SDK turns and explicit completion, two fixture requests | Packaged candidate Host: PASS | `mh-live-a4zw3f8g` |

All native runs use disposable HOME/XDG/project directories, their own Host
namespace, native standalone services and loopback-only model fixtures. They do
not inherit provider credentials, read real repositories, discover personal
service credentials, type through dialogs or answer permission requests. Every
listed run confirmed cleanup of its owned processes and terminal records,
including the intentionally failing old-Host comparison. Native monitoring is
sampled at 100 ms; the production-script tests additionally inspect emitted
reports, rather than claiming polling proves the absence of every transient.

| Executable | SHA-256 |
| --- | --- |
| Native OpenCode 2.1.4 | `d8a65dd253dbea759ae0dd829792ff219b40178c7decffea822430a4d1ccadb3` |
| Installed 0.1.8 Host used for failure comparison | `4160661964cdedda3d44fdf28c7d7100595576de0e43ce6e7dfc93733aa1f2c9` |
| Final debug candidate Host | `bc136dd7335933d124e7887284e035548a6ef6447010e55dcb8202be7a02ca71` |
| Packaged candidate Host | `2798fb3e94719ebbdb8bfa224f48f3f3958212f26e8fc8f448d83cc4bae9b02d` |

The local package was assembled from clean implementation commit
`f7c26d6ed2ce750ea28205151b61fa382045c3ea`. Both its runtime receipt and the native
Host hello report that source, `sourceDirty: false`, status revision 3 and launch
capability 2. Its development package identity is 0.1.0 (1). Later evidence-only
documentation changes do not change the tested product source. The package uses
local ad-hoc signing; Developer ID distribution and notarization were not tested.

## Remaining acceptance and delivery boundary

This is evidence for native loader, attribution and fixture-model turn behavior.
It does not establish real-provider permission/forms/retry behavior, actual TUI
conversation A/B/A selection, GUI quit/reopen, Host-loss recovery, physical
keyboard/Chinese IME, resize/scrollback, notifications or other v2 releases.

The personal installed App and Host were preserved. Their active terminals were
not ended or migrated by this repair. A replacement Host must use the existing
explicit update flow; rebuilding a candidate does not update a running process.
Raw logs, samples and machine-specific paths remain private.
