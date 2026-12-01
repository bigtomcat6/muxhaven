# Bounded native checks (TRIAL)

From the actual worktree root, with the existing installed `tart-macos-ci`
client configured:

```sh
python3 -B scripts/ci/tart_native_ci.py --budget-seconds 1200
```

This submits **one disposable job**: `swift test` (full default-mode suite),
then `swift build`, then `swift build --product MuxHavenMac`, sequentially in
the same guest source directory and `.build`. A failed check stops the group.
There is no clean/rebuild between checks, cross-job product cache, shared warm
VM, retry or additional VM. This is a local trial, **not a replacement for any
merge/acceptance gate or Xcode Cloud release preflight**. In particular the
existing serial acceptance policy, Cloud Debug/Release builds, pinned-plugin
validation, watchdog, native performance tests, provider/security/physical
acceptance and publication gates are unchanged. Default-mode failures remain
failures; this tool does not repair the existing Host failures.

Supply the **exact complete command set required for your change** after `--`.
For example, when bridge/Python/assembly checks also apply:

```sh
python3 -B scripts/ci/tart_native_ci.py --budget-seconds 1200 \
  --output tart-ci-results/full-native-trial -- /bin/bash -c '
    set -euo pipefail
    swift test
    swift build
    swift build --product MuxHavenMac
    node --test scripts/opencode-bridge/bridge.test.mjs
    python3 -B -m unittest discover -s scripts/release/tests -v
    bash scripts/app/test-build-app.sh
  '
```

That example is not an exhaustive Host acceptance recipe. Preserve all applicable
original flags (including `--no-parallel` for an existing serial gate), fixture,
provider, private-root, Node/public-cache setup and source-validation commands
from the owning instructions. The guest image must provide the required tools.
This wrapper does not provision Node, mirror dependencies, copy credentials,
change permissions, bypass assembly safeguards or grant provider permissions.
Use the existing disposable-HOME procedure for private-capture synthetic tests.

`--source PATH` defaults to this script's worktree root, **not HEAD/main**.
The official client snapshots current dirty files and deletions, keeps sanitized
Git metadata by default (needed by assembly), and retains its source/credential,
symlink, archive and private-root checks. `--include RELATIVE_PATH` forwards an
explicit fixture/public-cache include to that client; its existing limitations
and security implications still apply. Never include HOME, credentials, private
captures or broad `build` trees. There are no automatic includes or global edits.
`--client PATH` selects the existing Python client script if installed elsewhere.
Python 3.9+ and the standard library suffice for this wrapper.

## Deadline, cancellation and receipt

The required finite positive budget starts before local preparation, covering
doctor/snapshot, upload/submit, queue, boot, execution, fetch, provenance reads/
JSON parsing, receipt persistence and stdout delivery. A POSIX signal timer stays
active through finalization, including blocked I/O; expiry returns 124, not a
late success. The guest timeout is at most the remaining whole-second budget and
the existing client's 3,600-second default ceiling. Less than one second left
means no submission. The wrapper does not add a second status-polling loop.

On deadline (124), Ctrl-C (130), or uncertain transport/result (75), cleanup
has a **separate fixed maximum five-second allowance in total**, including local
client release, control calls and failure reporting (not five seconds per step).
It first gives the
official client's Ctrl-C handler a bounded opportunity, then stops only its own
local process group. Killing that client **does not prove the VM stopped**.
Only the returned job ID is cancelled; if the submit response was lost, one
official `list` lookup may recover a unique exact printed request ID. No
latest-job guess, resubmit or global cancel is allowed. Each cleanup control
call is bounded to one second, without retries. Missing metadata, a blocked
transport, upload races, or a request outside `list`'s last-ten window remain
`CANCEL_REQUESTED_UNCONFIRMED`; `cancellation_acknowledged` says whether the
host actually acknowledged cancellation: only a successful official `cancel`
call returning JSON with the exact own `job` and `cancellation_requested: true`
counts. The run client's "Cancellation requested" phrase is diagnostic only;
it never acknowledges cancellation or suppresses the bounded own-job fallback.
Even an acknowledgement is not proof of termination. `TERMINAL_OBSERVED`
requires exact request/job terminal metadata, finite positive numeric epoch
timestamps ordered `created_at <= finished_at <= updated_at`, and no cleanup
warning, not an independent VM inventory.
Retain the receipt IDs for manual official `status`/`fetch` recovery. No remote
job cleanup/deletion or user Host/app termination is performed.

The final stdout line and adjacent `OUTPUT.receipt.json` contain the same concise
JSON receipt; default artifacts use a unique `tart-ci-results/` directory. Use
fresh paths: existing nonempty output/receipts are never overwritten. Receipt
updates after a late failure may rewrite only the regular receipt file this
invocation created, verified by filesystem identity. Special/symlink metadata
files are rejected. If receipt/output remains blocked, the same five-second
allowance ends the attempt; stderr gets a nonblocking best-effort diagnostic
with exact IDs. No receipt is guaranteed in that case: discard partial/stale
receipts and use the process failure status, never a provisional receipt as PASS.
The wrapper does not leave a buffered stdout flush to run after its timer ends.
Receipt
fields distinguish requested budget, work, total and bounded cleanup overhead.
It records request/job IDs and timestamped **client observations**, not raw
transcripts, environment or credentials. Timings identify combined
doctor/preparation, upload/submission, queue/boot/execution/cleanup, and fetch
where observable. `submit_to_command_observed_seconds` includes polling delay;
it is not an exact queue/start time. Unobservable queue/boot/command durations
are `UNKNOWN`, never invented from a boolean `command_started`. Host epoch
timestamps are not subtracted from client monotonic time. Guest result duration
includes guest preparation; default exact per-command monotonic durations live
in `guest/native-check-stages.json`. Custom argv is passed unchanged, without
shell interpolation by the wrapper.

Exit codes preserve 0/1 (verified check result), 75 (uncertain transport/missing
or mismatched evidence), 77 (infrastructure/input unavailable), 124 (deadline)
and 130 (cancellation). Missing artifacts or submission/source/guest provenance
cannot produce success. Logs/results remain the official client's artifacts.
Success additionally requires matching host records with valid ordered completion
timestamps and no cleanup warnings, plus guest `started_at <= finished_at` in
the guest's own epoch clock domain. Booleans, missing/nonfinite timestamps,
wrong identities, warnings or contradictory terminal evidence fail closed.

Only local fake-process regression tests have validated this first version;
real queue/VM timings, native performance improvement and full acceptance are
**not measured**. Review and authorize a bounded real trial separately.

```sh
python3 -B -m unittest discover -s scripts/ci/tests -v
```
