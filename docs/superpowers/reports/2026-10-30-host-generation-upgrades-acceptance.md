# Host generation upgrades — Task 1 acceptance

> **Current status (2026-10-31; implementation through `64b8b17`): Task 1 is NOT
> CLOSED and Task 2 is NOT STARTED.**
>
> - **Native fixture gate: PASS at `cec649c`.** The legacy negative control and
>   versioned layout both exited 0, including their scoped service cleanup and
>   disabled-history checks; see
>   [Native gate continuation](#native-gate-continuation-2026-10-31-head-cec649c).
> - **Actual Login Items UI: observed, but the row-to-bundle identity is
>   unresolved.** Existing identically named rows made the mapping ambiguous; the
>   observation is recorded, not accepted as identity proof.
> - **Follow-up UI mode: implemented through `64b8b17`; actual new-mode UI run NOT
>   RUN.** The `--inspect-login-items` work passed its 69-test offline suite and a
>   final clean review, but no real handoff has been exercised.
>
> Earlier **NOT PASSED** verdicts, item statuses and blocked decisions below
> describe attempts at the time, before the `cec649c` fixture PASS; they are
> historical records, not the current fixture-gate summary. This does not establish
> full product acceptance. Merging the latest `main` inherits that branch's
> changes but does not waive any remaining native, UI or human acceptance.

Date: 2026-10-30. Branch: `feat/host-generation-upgrades`. Base for this branch:
`972fa44` (`feat(workspace): improve status, navigation and Git workflows (#56)`);
docs plan/design commit `0c44fd7` is the parent of this work.

**Historical gate verdict at `2682d94` (not the current summary; superseded in
part by the current status above): NOT PASSED. Native acceptance for service
registration, relocation, selective unregister, approval handling, full cleanup
and Login Items presentation remains notRun / INCOMPLETE. Offline harness logic
is corrected and covered by offline regression tests only. The latest bounded
attempt (HEAD `2682d94`, documentation-only over `02590de`, 2026-10-31) was
explicitly authorized by the user while present: one legacy run exited 1 at the **preflight** `sfltool dumpbtm` 30 s
bound with 0 bytes on both streams, before fixture build, signing, registration or
cleanup. Versioned did not run and no retry was made. No fixture was created, the
preserved root is empty, and the earlier `179cc58` attempt's post-cleanup BTM state
remains unknown. A separate bounded read-only log correlation recovered child PID
70910 and its `system.privilege.admin` rights request, but no correlated authorization
completion or BTM XPC in the tight filtered window. The user reported seeing and
approving a prompt; that is **user-reported manual approval**, not authd completion
proof, and why it did not produce an observed completion remains unknown. Earlier
attempts on 2026-10-31 remain failed (preflight refusal, cleanup assertion or preflight
timeout; see below). Production-layout tasks (Task 2 and later) remain blocked.**

Authority limits for the initial offline rounds: all unattended signing, keychain,
sudo, service registration, launchd/`sfltool` mutation, GUI automation and live
fixture execution were withdrawn after the user reported repeated password prompts.
Nothing in those rounds was produced by running those operations; the later bounded
automatic attempt is recorded separately below.

## Scope of what changed

| File | Nature |
| --- | --- |
| `scripts/app/host-runtime-fixture.swift` | New disposable GUI-less fixture main (`register`/`status`/`unregister`/`serve`), test namespace only |
| `scripts/app/check-host-runtime-layout.sh` | New disposable layout harness; sourced by the offline test, driven only by an explicit `main` invocation |
| `scripts/app/test-host-runtime-layout.py` | New offline regression suite for the harness control/inventory/cleanup/assertion helpers and the real driver's lifecycle phases |
| this report | Task 1 status |

No production source, package manifest, test target or configuration was modified.
`git diff --stat 972fa44..HEAD` remains the two docs files from the plan/design
commit (810 insertions, no Swift/scripts change) before this commit.

## Baseline evidence (inherited, not re-run here)

From `.superpowers/sdd/2026-10-30-host-generation-upgrades/` baseline artifacts on
this branch:

- **Serial** full `swift test --no-parallel` (the required serial gate) on the
  branch recorded **1 issue** (`explicitStandaloneRemainsUnmanaged`) under the
  ambient session environment. That RED is preserved and unexplained by branch
  content: the branch is docs-only relative to `972fa44`.
- With exactly the enumerated 10 OpenCode/MuxHaven variables removed from the test
  subprocess, the same serial suite was GREEN: **1,171 tests / 152 suites, 0
  issues**, exit 0; `swift build` and `swift build --product MuxHavenMac` exited 0.
  Those runs are recorded in the isolated baseline report; they are not
  re-observed here.

Default-parallel `swift test` reliability is a separate inherited limitation and
was **not** the command run for the ambient RED; it is not measured in this task.

This task's post-change checks repeat the same scrubbed subprocess condition (see
the offline report) and do not redefine the ambient RED.

## Task 1 native gate — historical item status (as of `2682d94`)

This table records the item status at `2682d94`; it predates the `cec649c` fixture
PASS and the later UI-mode implementation. Brief items 1, 4, 5 and the native half
of 3 were **NOT PASSED** at that time:

| Brief item | Status | Evidence |
| --- | --- | --- |
| 1 native A/B assertions | PARTIAL | The five expected singleton-collapse assertions were observed in an earlier 2026-10-31 legacy attempt; `179cc58` stopped before the negative-control phase and `2682d94` stopped at preflight; versioned distinct labels/Host IDs and a formal pass remain unobserved |
| 2 legacy negative control | NOT PASSED | Isolation failures were observed in an earlier attempt; neither `179cc58` nor `2682d94` reached the expected-negative-control assertions, and no formal control PASS exists |
| 3 smallest signed GUI-less bundles | PARTIAL | Two signed Developer ID fixture bundles were verified in `179cc58`; the latest `2682d94` user-present run stopped at preflight before signing or registration; versioned bundles and relocation remain unobserved |
| 4 versioned run on macOS 26 arm64 | notRun | Versioned has not run |
| 5 gate result/cleanup | NOT PASSED | `179cc58` exited 1 when the post-registration BTM inventory hit its 30 s bound, so post-cleanup BTM state is unknown; `2682d94` exited 1 at the preflight inventory 30 s bound before registration or cleanup; no gate cleanup PASS |
| 6 commit fixture source/report | DONE (code only) | Commit is bookkeeping, not gate acceptance |

Two legacy fixture signatures were observed as Developer ID Application with
secure timestamps. Login Items UI presentation, versioned relocation/per-user
storage and cross-login persistence remain **unobserved**. Ad-hoc or offline
evidence is not accepted as distribution-signing acceptance.

## Original interrupted attempt (prior implementer, reported)

The first attempt stopped when the user revoked unattended signing authority. That
implementer reported: only disposable `org.muxhaven.test.hostlayout.*` namespaces
were registered; the last commands were its own cleanup/state inspection; a final
check found no launchd service, no `sfltool` record, no fixture process and no
`~/Library/LaunchAgents` file in the test namespace, with inert launchd
"disabled services" override bookkeeping remaining. **Those cleanup results are
prior-implementer-reported and were not re-verified by this run.** No production
identifier, installed app, personal Host or global configuration was reported
touched. Some earlier attempts never started their service because the generated
launchd argv omitted `--plist-name`.

## Offline corrections and validation (this run)

Seven Important review findings from the first round were corrected in `7170e99`;
a second offline review then raised five more Important findings plus one evidence
label. Both rounds are corrected offline and summed up here. Exact commands, counts
and red/green evidence are in
`.superpowers/sdd/2026-10-30-host-generation-upgrades/task-1-offline-report.md`.
Summary — first round:

- Namespace relation now evaluates both bundles; reuse passes `--marker` and checks
  the observed marker generation/PID.
- Cleanup tracks registration *attempts*, so a pending-approval or failed-start
  registration is unregistered even without a launchd job; unresolved cleanup is
  reported as unknown, artifacts are preserved, and an incoming nonzero status is
  kept while 70 is substituted only when the incoming status was 0.
- Relocation resolves each executable from both known locations.
- Every external direct child runs under a bounded deadline with process-group
  kill; timeouts are reported, never retried, and prompts are never answered.
- Inventory commands must succeed before parsing; failure blocks mutation/success
  and is reported as unknown rather than absence.
- The legacy negative control requires the exact expected singleton-isolation
  failures with no unrelated failure.
- B's post-relocation functionality requires marker identity, stable generation,
  stable PID and independently advancing heartbeat, not status alone.
- Fixture mutation errors return a non-zero exit (4) instead of success.

Second round (offline review of `7170e99`):

- `run_bounded` now also handles operator SIGINT/SIGTERM: it forwards cancellation
  to the helper, which kills and reaps the owned process group and returns 128+signal.
  Previously an interrupted signing/control child could outlive its caller.
- Sourcing the harness no longer rewrites `PATH`/`umask`; the driver does that in
  `main`. Every sensitive tool variable is an overridable default, and the offline
  test replaces all of them with fail-fast fakes before any body runs, with a
  fake-only `PATH` and an explicit harmless-utility whitelist.
- Inventory parsing requires recognised launchd/BTM structure (headers, closed
  sections, at least one record) and compares identifiers literally; empty or
  malformed successful output is `unknown`, and wildcard look-alikes no longer match.
- Fixture process detection parses the exact run-specific service argv (executable,
  `serve`, `--plist-name` and `--marker` for this run's marker files) instead of a
  regex that expected the root before the basename. Unrelated or other-run
  processes are never adopted or signalled.
- Marker publication creates a fresh `0600` file (`O_EXCL`) and renames it into
  place, and service logs are pre-created `0600` before the bundle is published, so
  neither depends on launchd inheriting the shell umask or on a later chmod.

Third round (offline re-review of `ed8b207`, `task-1-fix1-rereview.md`), still
offline only:

- Driver output capture for `control`/`run_bounded` now runs the bounded command as
  an owned background job and waits where the driver's cancellation trap can run.
  A plain `out=$(control …)` deferred SIGTERM until the substitution returned, so
  the detached child could run to its deadline. The forwarded signal still reaches
  `run_bounded`, which kills and reaps only its own process group.
- BTM inventory validation now requires exactly one valid `Identifier:` in every
  count-matching `Record #n:` block. Malformed dumps are `unknown` (distinct from a
  valid no-match), including at preflight, and `service_record_count` reports
  unknown rather than zero.
- `btm_agent_block` no longer uses awk's reserved `index` name and extracts exactly
  one record block; it also validates the inventory before extraction.
- A failed `ps` inspection after successful `pgrep` candidate enumeration is now
  `unknown`, not apparent absence. No candidate is signalled or adopted.

Fourth round (bounded signing-surface reduction after `task-1-fix2-rereview.md`),
offline only:

- `make_bundle` now performs **one** `--sign` per fixture bundle, targeting the app.
  It previously also signed `Contents/MacOS/hostlayout-fixture` standalone, which
  the app signature already seals. Both harness bundles therefore need two signing
  operations per layout run instead of four. This reduces signing operations; it is
  **not** a guarantee about any authentication-prompt count.
- App `--sign` identity/identifier, `--verify --deep --strict`, and the Developer ID
  Application class plus secure-timestamp inspection are retained unchanged. No
  nested helper exists. A failed bundle signing still exits 20, prints
  `SIGNING FAIL`/`artifacts-preserved`, preserves the partial bundle and never
  reaches registration.

Validation actually executed offline for the first two rounds: 19 focused regression
tests (10 red against the actual `7170e99` sources, green after), `bash -n`, fixture
compile with `swiftc` (no service commands), `git diff --check`, full
`swift test --no-parallel` under the enumerated scrub, `swift build`,
`swift build --product MuxHavenMac`.

For the third round: 23 focused regression tests (4 red against the actual
`ed8b207` harness, green after), `bash -n`, `git diff --check`, and the fixture
marker-only test already in the suite. The fourth round adds 2 signing-boundary
tests (red against the actual `9474638` helper, green after) for 25 tests total.
No Swift/package files changed in those rounds, so the full Swift suite was **not**
repeated here; a separate final validator can record fresh exact full-command
evidence. Packaging
(`scripts/app/test-build-app.sh`), signing, registration and any live fixture run
were **not run** and remain blocked by the authority limit, not by a product
defect.

Fifth round (sensitive-inventory reduction, offline only; source base `de92310`):

- The driver previously read the full Login Items inventory repeatedly at the same
  logical observation phase: versioned success made **11** `sfltool dumpbtm`
  invocations and legacy **5**, with `wait_record_absent` polling `sfltool` in a
  15-second loop and up to **48** calls when a record lingered.
- A service-record observation is now **one** validated snapshot per phase. That
  same text answers every label count and the Login Items record extraction in
  that phase. It is never reused across a registration, unregister, reuse or
  cleanup effect, and no snapshot is written by a command substitution, so the
  sticky failure flag reaches the `EXIT` trap.
- `sfltool` is no longer in any wait/poll loop. Cheap `launchctl`/process
  observations remain; a record that is still present after the launchd wait is
  reported as residue instead of being polled.
- A refused or malformed inventory is `unknown`, fails closed and is **not**
  retried by the `EXIT` cleanup; that path reports incomplete, preserves
  artifacts and exits non-zero. A cleanup that follows a verified real unregister
  takes at most **one** new observation; it never reuses a pre-cleanup snapshot.
- Complete-success invocation counts, independent of per-label assertions:
  versioned **5** (preflight, post-A/B registration shared by both counts and the
  Login Items record, post-B unregister, post-A reuse, final cleanup covering both
  owners) and legacy **3** (preflight, shared A/B registration, final cleanup).
  Failure limits measured offline: lingering record **5** (final snapshot reused),
  refused cleanup inventory **2** (no retry), error path needing a post-cleanup
  observation **4**, malformed post-registration observation **2**.
- These are invocation counts, not a password-prompt guarantee. No sensitive call
  is retried after a failure or refusal.

Validation for this round: the suite grew from 25 to **33** focused tests
(`python3 -B scripts/app/test-host-runtime-layout.py -v`, exit 0). Seven new
lifecycle tests were red against the actual `de92310` harness (observed call
counts 11, 5, 48, 5, 8, 4 and 3 versus the asserted limits) and green after. They
run the real `main`
driver against filesystem/process-boundary fakes inside `sandbox-exec`, with the
real `sfltool`, `launchctl`, `codesign`, `security`, `pgrep`, `ps`, `xcrun` and
`plutil` binaries denied by path (because `main` narrows `PATH`); fake calls are
counted in a file outside the disposable root. `bash -n` and `git diff --check`
pass. No Swift/package file changed, so the full Swift suite was **not** repeated;
the earlier isolated serial evidence above is retained. No real `sfltool`,
signing, service, packaging or native-gate step was run, so the gate remains
**NOT PASSED** and Task 2+ remains blocked.

## Final verified source candidate (`09b7b5b`)

Source candidate: `09b7b5b` ("test(host): sign each service-layout fixture bundle
once"), committed with a clean working tree and unchanged since. An independent scoped
review of `9474638..09b7b5b` approved the redundant-signing removal and all material
offline findings are resolved. Final offline round
(`.superpowers/…/task-1-final-offline-validation.md`), foreground, sequential, one run
each: 25/25 focused tests exit 0; `bash -n` and `git diff --check` exit 0; full
isolated serial `swift test --no-parallel` exit 0 with 1,171 product tests / 152
suites (budget-isolation child re-reported, not double-counted; the same 3 pre-existing
skips); `swift build` and `swift build --product MuxHavenMac` exit 0.

GREEN is qualified by exactly the ten documented subprocess-only variable removals and
is **not** an ambient pass: the ambient serial RED
(`explicitStandaloneRemainsUnmanaged`) remains open and default-parallel behaviour is
still unmeasured. Exact argv and `EXIT=` receipts are retained in the git-ignored
`.superpowers/` workspace (`final-offline-*`); missing receipts for earlier rounds were
not retroactively invented. The 26 inherited warm-build warnings in unmodified sources
were not re-emitted (0 `warning:` lines here, a warm-build artifact). One extra cleanup
diagnostic appeared under the passing `releasingHostFinishesAttachments` (4 vs 3
earlier) in unmodified product code; it is recorded without claiming cause or fix.

No auth, signing, native gate or packaging run was performed, so the gate stays
**NOT PASSED** and Task 2+ stays blocked. The candidate cuts signing operations per
layout run from four to two without duplicating the existing production
signing/verification, relaxing any check, or promising any password-prompt count.

## Test-safety re-review follow-up (offline only, base `58a1186`)

Two Important findings from the offline safety re-review of `56e91f1..58a1186`
were corrected without changing Swift, package, product, plan or design content:

- Fake marker-writer ownership now survives lease revocation. `start_writer`
  creates a per-side ownership token before starting the writer; only the writer
  removes that token, after it has removed its own pid/cmd bookkeeping. Revoking
  the lease no longer erases accounting for a slow writer. The Python finalizer
  scans every ownership token, revokes any remaining lease, and waits (bounded to
  5 s) for all owned writers, including revoked ones, to self-exit. A timeout is an
  explicit failure naming the remaining sides. No saved PID is read or signalled;
  only the ownership token is observed.
- The production fixture harness default is now `/bin/launchctl` instead of the
  nonexistent `/usr/bin/launchctl`. A source/default regression prints the sourced
  default and checks actual filesystem metadata (plus the existing filesystem-only
  sensitive-path resolver); it never executes `launchctl`. Driver tests keep every
  sensitive tool overridden by their existing fakes.

A deliberately delayed-writer regression makes the revoking `unregister` return
while the writer is still sleeping, then requires the finalizer to return only
after that writer's ownership token disappears (its pid bookkeeping is removed
first, at self-exit). Against actual `58a1186` it failed with "the finalizer
returned while a revoked writer was still alive". A second regression requires the
bounded timeout to report the remaining side.

Validation: focused run `python3 -B scripts/app/test-host-runtime-layout.py -v
HarnessOfflineTests.test_default_launchctl_resolves_to_the_existing_executable
HarnessOfflineTests.test_driver_finalizer_waits_for_a_revoked_writer
HarnessOfflineTests.test_finalizer_reports_an_owned_writer_timeout` was RED at
`58a1186` (2 failures, 1 error, exit 1) and GREEN after the fix (3 tests, exit 0).
The full offline suite then ran once: **39 tests in 114.118 s, OK, exit 0**.
`bash -n scripts/app/check-host-runtime-layout.sh` and `git diff --check` exited 0;
source hashes were identical before and after the suite, and the Swift fixture
source hash is unchanged. No Swift bytes changed, so the 9-minute Swift suite was
not repeated. No real `sfltool`/`codesign`/`security`/keychain/`sudo`/`launchctl`/
`SMAppService`/native `main`/packaging/GUI/auth surface was executed. The native
gate remains **NOT PASSED**, Task 2+ remains blocked, and no password-prompt count
is promised.

## Automatic native attempt (2026-10-31) — blocked at preflight

A fresh user authorization allowed this validation-only attempt to run the native
fixture sequence automatically: legacy once, then versioned only if legacy passed.
It superseded the earlier manual-only choice for this run only; it did not authorize
deleting, adopting or mutating unknown services. Candidate `c9fce87` was used from a
clean `feat/host-generation-upgrades` tree.

The single legacy invocation exited **1** during preflight, before run-id generation,
fixture compilation, signing, registration, BTM snapshots or installation of the
cleanup trap. The harness refused because a pre-existing launchd service used the
fixed test namespace. The service label and owner were not captured and no further
inventory query was made, so its origin and ownership remain unknown; this report
does not attribute it to earlier work. The service was not modified.

| Native observation | Result |
| --- | --- |
| Legacy layout | 1 attempt, exit 1 at preflight |
| Versioned layout | 0 attempts, notRun |
| Negative-control assertions | not reached |
| `sfltool` invocations / BTM snapshots | 0 / 0 |
| Signing operations | 0 |
| Registration attempts | 0 |
| Cleanup | trap not installed; no owned artifacts |

- The personal Host and installed application were not touched. No password,
  keychain or OS approval prompt was answered or automated, and no automatic retry
  was attempted.
- Test-namespace cleanliness is **unknown** and was not re-queried; the unowned
  pre-existing service was left unmodified.
- The native gate is **NOT PASSED**: no native assertion was exercised and the
  versioned layout did not run. Task 2+ remains blocked.
- Private run logs and receipts remain outside the repository and are not committed.
  The earlier offline passing results remain as recorded; this attempt neither
  reruns nor reclaims them as native evidence.

## Native-format parser correction (2026-10-31, offline only; base `c1116b0`)

The diagnostic capture above exposed a parser bug introduced by this branch, not an
environmental limit. The first BTM parser (`ed8b207`) expected one
`Records for 501: 2` header followed by `Record #n:` blocks. Actual macOS 26.7.1
`dumpbtm` output has three per-UID sections (including negative UID `-2`), a header
` Records for UID <uid> : <UUID>` (leading space, spaces around the colon, UUID
instead of a count), and ` #n:` item blocks; 181 items were observed, 113 in the
current user's section. Many real identifier values are opaque (`Unknown
Developer`, embedded spaces, no numeric prefix). Against that captured output the
old parser exited unknown: `btm_dump` 1, raw `btm_identifiers` 3,
`service_record_count` 1/`unknown`, `btm_in_namespace` 2.

The parser now recognises the observed native structure and reads only the current
user's (`EUID`) section for ownership evidence. Other UID sections are structurally
checked but their identifiers are ignored, so a fixture-shaped record belonging to
another UID can never be counted, matched or cleaned up by this run. Opaque
unrelated identifier values are accepted. Within the current user's section every
item must have exactly one non-empty `Identifier:` and at most one non-empty
`Parent Identifier:`; missing, empty or duplicate relevant fields, duplicate
records, duplicate UID sections, missing `Items:` markers, non-sequential item
numbers, a missing current-UID section and a current-UID `Items:` section with zero
item blocks remain `unknown` and fail closed. An empty current-UID section is not an
observed native representation, so it is rejected instead of read as a count of
zero. Label and namespace matching stay literal and exact. Phase freshness, the `5`
versioned / `3` legacy success observation budgets, sticky failure and no-retry
cleanup are unchanged.

Shape validation does not prove completeness. The native header declares no total,
so a capture cut exactly at a complete item boundary is accepted as a shorter
valid section and can omit later records that the full output would contain.
Independent command and lifecycle evidence is still required; the parser does not
claim that failure to find a record proves absence.

Replaying the previously captured private snapshot through an offline `cat` reader
(no new `sfltool` call) now gives `btm_dump` exit 0, `btm_identifiers` exit 0 with
**113** current-UID identifiers, exact fixture-label count `0`, test-namespace
membership exit 1 and an empty agent-block result with exit 0. The raw capture is
98,240 bytes / 98,030 UTF-8 characters. The earlier shell capture reported 98,026
because `${#…}` counted characters after command substitution removed four trailing
newline characters; 210 of the 214 difference from raw bytes is UTF-8 multibyte
overhead (105 three-byte characters), not trailing newlines. That diagnostic
snapshot contains no fixture record, so it did not observe a native fixture-record
shape. The later legacy attempt did observe one real fixture agent record and a
disabled post-cleanup record; its versioned/relocation shape remains unobserved,
and compatibility with that shape is still established only by synthetic
native-shape fixtures.

Validation for this correction: five focused regressions were RED against actual
`c1116b0` sources (5 failures, exit 1) and GREEN after the fix; the complete offline
suite then ran once as **41 tests in 115.875 s, OK, exit 0**. `bash -n
scripts/app/check-host-runtime-layout.sh` and `git diff --check` exited 0. No
Swift/package/product/plan/design file changed, so the 9-minute Swift suite was not
repeated. No native `sfltool`, `launchctl`, signing, service, packaging, GUI or gate
command was executed for this correction. Exact commands and receipts are in
`.superpowers/…/task-1-native-format-fix-report.md` (ignored workspace).

Review follow-up against unmodified `542b835`: the focused cross-UID, malformed-
structure and item-boundary tests ran as 3 tests with 1 failure (RED, exit 1); the
empty current-UID section still produced count `0` with exit 0 and namespace exit
1. After rejecting a zero-item current-UID section, the same 3 tests were GREEN
(exit 0). The added item-boundary regression records that a structurally valid
prefix cut after a complete item is accepted and a later record reads as zero. The
full offline suite then ran once on the final tree: **42 tests in 134.302 s, OK,
exit 0**. `bash -n scripts/app/check-host-runtime-layout.sh` and `git diff --check`
exited 0, and no fixture/writer/test process remained. The private snapshot was
replayed only through the same offline `/bin/cat` reader, with no fresh `sfltool`
query.

Limits: one native observation only; an empty current-UID section and any future
`dumpbtm` shape are unverified and therefore `unknown`. A capture cut exactly at a
complete item boundary can be accepted and omit later records because the native
header declares no total, so the parser cannot prove absence from shape alone.
The ghost launchd job from the earlier attempt is separate residue and was not
touched. The native gate remains **NOT PASSED**, the full gate has not been rerun
after this fix, and no Developer ID signing, Login Items UI or distribution
acceptance is claimed.


## Launchd preflight SIGPIPE correction (2026-10-31, offline only; base `35b708a`)

The offline diagnosis also reproduced a second harness bug introduced by this
branch, in early-exiting inventory consumers under the production
`set -euo pipefail`. Replaying a pre-existing 125,800-byte `launchctl print
gui/<uid>` capture through the full `launchd_services` helper with an offline
`cat` reader (no real `launchctl`) returned **141** in 161 of 162 runs, while the
same `awk` parser alone returned 0 with 488 labels. The table footer ends at
byte 24,217; 101,583 bytes and 2,390 lines follow it. The parser exited at the
footer, the upstream Bash `printf` builtin received `SIGPIPE`, and `pipefail`
turned that into the helper failure. This is a harness bug, not an unrecognised
inventory shape and not the latest BTM format correction (which is not reached).
The earlier native attempt's exact branch, raw inventory and `PIPESTATUS` were
not recorded, so this replay does not attribute that attempt's preflight failure
to this path or replace its recorded refusal reason.

The same early-exit shape affected four consumers:

| Helper | Early consumer | Extra input after early exit | Observed |
| --- | --- | --- | --- |
| `launchd_services` | `awk` exits at the services footer | 101,583 bytes | 161/162 full-helper runs rc 141 |
| `stream_in_namespace` | `while read` returns at first match | > pipe capacity | first/middle member pipeline 141 (false negative) |
| `btm_in_namespace` | `awk` exits at first namespace match | > pipe capacity | helper exit 2 (fail closed) |
| `btm_agent_block_in_snapshot` | `awk emit()` exits at the next record | > pipe capacity | helper exit 141 (spurious inventory failure) |

Each now consumes the already-captured remainder before returning the same first
logical result: `launchd_services` ignores text after the first closed table;
`stream_in_namespace` reports membership after reading the full stream;
`btm_in_namespace` reports its first namespace match after draining; and
`btm_agent_block_in_snapshot` emits only the first matching block and continues
to EOF. `pipefail`, retries, bounded query size, phase freshness and every parser
validation rule are unchanged.

Validation (offline only): three focused regressions use synthetic data above the
65,536-byte pipe capacity measured on this host and exercise the actual production
pipelines under `pipefail`. Against actual `35b708a` they were RED (observed
`launchd_services` 141; namespace pipeline 141 for both first and middle members;
BTM membership 2 and block extraction 141) and GREEN after the fix. They cover:

- a valid launchd table followed by a >1 MiB body: exit 0, the correct 100 labels
  and no post-footer label;
- the same large tail after a malformed table: exit 1 (unknown), not success;
- a >1 MiB pre-existing service list with the member first and middle: pipeline 0
  and present; no member still exits 1;
- a >1 MiB current-UID BTM dump with the wanted record first: membership 0 and
  only that first record block.

The complete offline suite then ran once: **45 tests in 137.160 s, OK, exit 0**.
The same private capture replayed again through the fixed full helper with the
offline `cat` reader: **125,800 bytes, exit 0, 488 labels** (no labels reproduced
in reports or commits). `bash -n`, Python compilation, `git diff --check` and the
recorded source hashes were clean. No Swift, package, product, plan or design file
changed, so the 9-minute Swift suite was not repeated. No real `launchctl`,
`sfltool`, `codesign`, `security`, keychain, `sudo`, `SMAppService`, native gate,
packaging, GUI or authentication command was run.

Limits: this removes the reproduced harness failure for the known capture and for
larger synthetic inputs. It does not prove the unrecorded native inventory had the
same shape, does not rerun the native gate, and is not native acceptance. The
earlier test-namespace fixture was later separately authorized, freshly
revalidated and booted out by a distinct exact-label cleanup (one `launchctl
bootout`, exit 0; targeted post-check `launchctl print` exit 113; no `sfltool`
or signing was used). That cleanup proves only exact-job absence at that
observation, not full BTM/ServiceManagement cleanup, reboot safety or a native
gate pass. This code fix worker performed no native cleanup itself. The native
gate remains **NOT PASSED** and Task 2+ remains blocked.

## Historical residual risks (at `2682d94`, before the `cec649c` fixture PASS)

This list is historical; unresolved items below still require native or human
acceptance, and the current status above remains authoritative.

- The corrected harness has **not completed a full gate run**. An earlier legacy
  attempt exercised two real Developer ID signatures, registration, singleton
  reuse, unregister and a real fixture `sfltool` record, but it stopped at the old
  zero-record cleanup assertion. The `179cc58` renewed legacy attempt again exercised
  two signatures, registration, singleton reuse and the cleanup owner path, but the
  post-registration BTM inventory timed out and no post-cleanup BTM state was
  obtained. The latest `2682d94` user-present attempt stopped at preflight before
  fixture build, signing or registration. Native approval timing, the exact
  disabled-history classifier, versioned relocation/selective unregister/reuse and
  the formal legacy control remain unobserved.
- The legacy negative control's expected isolation keys were observed in an earlier
  2026-10-31 legacy attempt; the `179cc58` renewed run did not reach those
  expected-negative-control assertions, and `2682d94` stopped at preflight. No formal
  control PASS has been observed. The new cleanup policy was partially exercised
  (owner unregister/status and job/process/file absence in `179cc58`), but its BTM
  history classifier was not confirmed natively.
- The initial native `dumpbtm` snapshot established the current
  section/item/header shape and contains no fixture record. An earlier legacy
  attempt did observe one real fixture agent record and its post-cleanup
  `disabled` disposition; the `179cc58` renewed run obtained a structurally valid
  first snapshot but its post-registration snapshot and post-cleanup state are
  unknown, and the `2682d94` user-present run obtained no snapshot. No versioned
  fixture record, empty current-UID section,
  or future format is observed. An empty current-UID section and a future format
  remain `unknown` rather than absence. A capture cut exactly at a complete item
  boundary can be accepted and omit later records because the native header has
  no declared total; independent command and lifecycle evidence remains required.
- Creation-time `0600` for the marker and service logs is covered offline only for
  the fixture's `serve` branch and the harness's own precreation; a real launchd
  launch (including inherited umask) remains unobserved.
- Cross-login persistence, reboot behavior and Login Items UI presentation are
  unobserved.
- Recorded responsiveness limitation: read-only nested inventory and signature/
  CDHash captures defer operator cancellation until their bounded deadlines
  (15–30 seconds). They are not mutation or signing children and own no
  unreleased process, but cancellation is not universally immediate.
- The ambient serial RED (`explicitStandaloneRemainsUnmanaged`) remains open under
  this session's environment; the scrubbed serial condition is GREEN. Default-parallel
  reliability is a separate inherited limitation and was not measured here.

## Historical gate decision (at `2682d94`, before the continuation)

The feasibility gate for the versioned Host service layout was **NOT PASSED** at
that time.
Production-layout implementation tasks stay blocked until a user-authorized native
run (supervised, or explicitly automated within a bounded scope) passes preflight
and supplies real structural evidence.

## Native pipefail-fix revalidation attempt (2026-10-31) — cleanup assertion

A separately authorized automatic native attempt used candidate `56a3cce`
(`db2fcad` code): legacy once, then versioned only if legacy passed. This section
supplements the gate decision above; it does not revise the earlier failed attempts,
the gate criteria or the plan.

Legacy preflight and fixture compilation succeeded. Two Developer ID Application
signatures with secure timestamps verified; A registered and B reused the same
singleton key. The run observed exactly the five expected isolation failures
(`labels`, `host-ids`, `registrations`, `b-instance`, `b-heartbeat`) and no unrelated
assertion failure. The formal legacy-control PASS was **not** reached: after the
singleton unregister, the post-cleanup BTM snapshot still counted one matching
record, so `verify_cleanup` failed and the driver exited **1**. Versioned was not
started.

| Native observation | Result |
| --- | --- |
| Legacy | 1 attempt, exit 1 at cleanup assertion |
| Versioned | notRun |
| `sfltool dumpbtm` | 3 invocations |
| Signing operations (`codesign --sign`) | 2 |
| `launchctl` invocations | 8 |
| Authentication or approval prompts observed | none |

The explicit unregister returned without error, every post-unregister
`launchctl print` exited 113 (job absent), and the run's own fixture process was
gone. The preserved fixture's own status capture recorded status-before
`not-registered`, result `observed`, status-after `not-registered`; the final
unregistered state is direct fixture API evidence, not merely an inference from the
record's disabled disposition. The post-cleanup matching record was
`disabled, allowed, notified`, compared with `enabled, allowed, not notified` after
registration; only the harness's zero-record cleanup assertion failed.

This section does not claim that the retained disabled record, if it is a
ServiceManagement tombstone, is definitively permanent or harmless, and does not
claim full cleanup. The approved 2026-10-31 clarification now accepts such an
exact, identity-matching, explicitly disabled record as retained history when
every correlated lifecycle check passes; it does not claim the tombstone is
permanent, harmless or globally absent, and its expected lifetime remains
unknown. The run's own fixture root and private evidence were preserved. The
personal Host was untouched, no global BTM reset was performed, and no cleanup or
retry was forced. Original failed results remain failed. The native gate remains
**NOT PASSED** and Task 2+ remains blocked. The detailed run report remains in the
ignored `.superpowers/sdd/2026-10-30-host-generation-upgrades/native-pipefix-run-report.md`.

## Approved inactive-history cleanup clarification (2026-10-31, offline only; base `ad037ac`)

The user approved a bounded refinement of the disposable Task 1 fixture gate
(reply: “同意”). It does not change production Host ownership, migration,
registration layout, Task 2+ scope or the gate verdict. Earlier failed native
attempts remain failed; this section does not retroactively pass them.

### Approved criteria now implemented

- A fresh random logical namespace is generated **before** preflight. Collision
  checks cover only that namespace: any launchd service, current-UID BTM record or
  `~/Library/LaunchAgents` file in it refuses the run regardless of disposition.
  The harness never regenerates a second namespace, and services/records/files in
  other namespaces are not treated as this run's cleanliness evidence or cleaned
  up.
- Cleanup accepts either zero matching service records, or exactly one current-UID
  record whose Identifier, owning Parent Identifier, declared plist URL and agent
  Type match this run and whose Disposition is exactly
  `[disabled, allowed, notified] (0xa)` or
  `[disabled, allowed, not notified] (0x2)`. Other flags, unknown values or
  textual/hex mismatches block. Both cases
  additionally require an acknowledged unregister through the known signed owner,
  explicit `status-after=not-registered`, a fresh owner `status` invocation with
  `result=observed` and `status-after=not-registered`, exact launchd job absence,
  this-owner process absence and no current-namespace LaunchAgents file.
- `not-found`, `requires-approval`, `enabled`, unknown or malformed API states block success. So do
  missing/duplicate/foreign identity fields, foreign URLs/parents, duplicate
  records and malformed/refused inventories. A disabled disposition
  or an absent PID alone never suffices.
- The legacy singleton's shared key is assessed once through its actual
  registering owner. Selective B unregister uses the same policy while every A
  survival, identity, generation, heartbeat and reuse assertion remains unchanged.
  The exact normal observation counts remain 5 for versioned and 3 for legacy.
- Owner/URL checks use only the known disposable desktop and preserved bundle
  locations plus the bundle-relative declared plist URL; record paths are never
  followed and no historical executable is launched.
- A successful run with retained disabled history preserves and reports its root
  and evidence, and its EXIT path does not repeat cleanup or sensitive inventory.
  Conservative failure exits and the incoming nonzero status are retained.
- The fixture's unregister mode acknowledges success only after an explicit final
  `not-registered`; `not-found` is not an acknowledgment. The one-sign-per-bundle,
  large-inventory `pipefail`, sticky inventory refusal/no-retry and owned-writer
  containment behaviors are unchanged.

### Observed offline checks

- Seven focused regressions for the approved branches were RED against actual
  `ad037ac` (7 failures, exit 1) and GREEN after the fix (7 tests, exit 0). They
  exercise the actual namespace-collision helper, record-history classifier,
  owner-evidence reducer, unregister acknowledgment helper and real `main` driver
  with filesystem/process fakes. An eighth guard added during self-review proves a
  failure before any registration attempt issues no sensitive inventory.
- The complete offline suite then ran once: **53 tests in 175.701 s, OK, exit 0**.
  It covers zero-record and exact disabled-history success; unavailable,
  not-found, requires-approval, enabled and unknown API states; malformed,
  missing, duplicate and foreign identity/parent/URL/disposition evidence;
  unrelated namespace history; current-namespace collision; retained-root
  preservation; and the 5/3 snapshot counts with no duplicate success cleanup.
- Review correction, still offline and with no Swift bytes changed: the classifier
  had accepted any well-formed hex flags after the disabled text. Four
  mismatch/unknown subcases (`0xb`, `0xff`, text `notified` with `0x2`, text
  `not notified` with `0xa`) were RED against actual `2be96f1` (1 failure, exit 1)
  and GREEN after the exact-pair fix (1 test, exit 0). The final complete suite
  re-ran once: **53 tests in 220.135 s, OK, exit 0**; `bash -n` and
  `git diff --check` exited 0. The earlier native failures remain failed.
- `bash -n`, a standalone Swift fixture compile (no ServiceManagement call) and
  `git diff --check` exited 0.
- With exactly the ten documented subprocess-only environment removals, full root
  `swift test --no-parallel` exited 0 with **1,171 product tests / 152 suites**,
  0 issues (plus the existing 1 test/1 suite budget-isolation child report);
  `swift build` and `swift build --product MuxHavenMac` exited 0.
- No real `sfltool`, `launchctl`, `codesign`, keychain, `security`, `sudo`,
  ServiceManagement register/status/unregister, packaging, GUI, native gate or
  authentication command was run for this clarification.

### Limits

The new cleanup policy's exact retained-history classifier, native versioned record
shape, relocation URLs and the formal legacy/versioned gate have **not** been
verified natively. An earlier legacy attempt observed real
signing/registration/reuse/unregister and one real disabled record, but it stopped
at the old zero-record assertion. The `179cc58` renewed legacy attempt partially
exercised the new cleanup path—acknowledged unregister, fresh `observed` /
`not-registered` owner status, and job/process/LaunchAgents absence—but its
post-registration inventory timed out and no post-cleanup BTM state was obtained.
The latest `2682d94` user-present attempt stopped at preflight before cleanup.
An empty current-UID BTM section and future `dumpbtm` shapes remain `unknown`. The
native gate is **NOT PASSED**; Task 2+ remains blocked. Login Items UI,
notarization, reboot/cross-login behavior and real-provider evidence remain
separate and unobserved.

## Native history-gate attempt (2026-10-31) — preflight timeout, cause unknown

A separately authorized, bounded automatic validation ran candidate HEAD `02590de`
once: legacy first, then versioned only if legacy passed. It did not pass.

| Native observation | Result |
| --- | --- |
| Legacy | 1 attempt, exit 1 at preflight in 30.309799 s |
| Failed step | first `sfltool dumpbtm`; 0 bytes on stdout and stderr, owned group killed at the existing 30 s bound |
| Versioned | notRun |
| `sfltool` / `launchctl` / `codesign` | 1 / 0 / 0 |
| Signing / registration / fixture build / owned service | 0 / 0 / 0 / 0 |
| Fixture root and receipts | preserved |
| Personal Host | untouched |

The current history and flag-classification logic was not reached natively. The
owned evidence establishes only that the first inventory call hit its deadline with
no output. The run report's classification as environmental or not introduced is not
adopted here as fact: the root cause is **unknown**, and no fresh inventory query or
permission automation was used to investigate it. Earlier native failures on older
source remain failed and are not retroactively passed.

The approved policy is implemented in source (`2be96f1`, plus the `02590de` exact
disabled flag-pair correction) and validated offline only. The complete 53-test
offline suite passes. The existing full Swift receipts for the unchanged Swift bytes
were independently audited:
`swift test --no-parallel` reports 1,171 product tests / 152 suites, 0 issues (plus
the existing budget-isolation child), and `swift build` plus
`swift build --product MuxHavenMac` exited 0. The Swift results are qualified by
exactly the ten documented subprocess-only environment removals. The original
ambient serial RED (`explicitStandaloneRemainsUnmanaged`) remains open, and
default-parallel behavior remains unmeasured. None of this is native evidence.

Limits: the native gate remains **NOT PASSED**, and Task 2+ remains blocked. Nothing
here authorizes relaxing the 30 s bound, resetting BTM/launchd or other system
state, or treating cached or synthetic inventory as live proof. The reduced query
counts, including the 5 versioned / 3 legacy success budgets, are tested invocation
limits, not a gate pass or a password-prompt guarantee. Private artifacts remain
outside the repository; details are in
`.superpowers/sdd/2026-10-30-host-generation-upgrades/native-history-gate-run-report.md`,
with the implementation record in
`.superpowers/sdd/2026-10-30-host-generation-upgrades/task-1-history-gate-implementation-report.md`.

## Native history-gate renewed attempt (2026-10-31) — post-registration inventory timeout

A separately authorized renewal ran exactly one legacy invocation on HEAD
`179cc58` (documentation-only over `02590de`) from a clean tree. No retry of any
tool or layout was authorized, and the versioned layout did not run. The run was on
macOS 26.7.1 arm64, from `2026-10-31T04:38:55Z` to `04:39:54Z` (`58.259406 s`), and
exited **1**.

| Native observation | Result |
| --- | --- |
| Legacy | 1 attempt, exit 1 in 58.259406 s |
| Versioned | notRun (0 attempts) |
| Preflight namespace | fresh; first `sfltool dumpbtm` exit 0 in 16.880246 s (99,443 stdout bytes / 0 stderr); no launchd, BTM or LaunchAgents collision; override residue 0 |
| Signing | 2 Developer ID Application bundles with secure timestamps (team `XD63JV858G`); 2 sign / 2 verify / 2 inspection calls; both verifications passed |
| Registration | A registered and enabled; B reused the singleton key and was enabled; 4 registration assertions passed; A's marker appeared |
| Negative control | expected-negative-control assertions **not reached** |
| Failed step | second `sfltool dumpbtm` (after registration); 0 bytes on stdout and stderr, owned group killed at the unchanged 30 s bound |
| Tool calls | 2 `sfltool`, 4 `launchctl`, 6 `codesign`; 0 retries |
| Cleanup | acknowledged-unregister path; fresh signed-owner status `observed` / `not-registered`; exact launchd job rc 113; scoped process absent; no current-namespace LaunchAgents file |
| Post-cleanup BTM state | **unknown**; failed query not retried |
| Driver result | `bounded-timeout=sfltool-dumpbtm` and `FAIL: the service record inventory is unknown (after registration)`; `CLEANUP INCOMPLETE`; exit 1; artifacts preserved |

The first inventory call completed and was structurally accepted, and the fresh
namespace preflight found no collision. The two fixture bundles were signed with
Developer ID Application identities and secure timestamps, then A registered and B
reused the singleton key; four registration assertions passed and A's heartbeat
marker appeared. The expected negative-control assertions were not reached in this
run; the five negative assertions from an earlier legacy attempt remain historical
evidence only.

The second inventory call, after registration, produced no bytes on either stream
and reached the existing 30 s deadline. The owned process group was cancelled and
reaped. The driver reported the inventory as unknown and exited 1. The cause of that
call's latency is **unknown**; source and fixture bytes were unchanged before and
after, but that fact does not establish why the call hung, and this report makes no
definitive environmental or not-introduced claim.

EXIT cleanup took the acknowledged-unregister branch (no unregister failure line was
printed; the raw unregister capture was overwritten by the later fresh status). A
fresh signed-owner status capture explicitly reported `result=observed` /
`status-after=not-registered`; the exact launchd job returned rc 113 (not found), the
scoped fixture process was absent, and no current-namespace LaunchAgents file was
observed. Post-cleanup BTM state is nevertheless **unknown**: the sticky failed query
was not retried, so neither a zero-record state nor the exact disabled-history
classifier was proven. The driver reported `CLEANUP INCOMPLETE` and preserved the
root and evidence. This is not proof of full cleanliness, orphan-free state or safe
retained history.

The new correlated owner lifecycle path was therefore partially exercised, but its
exact history classifier remains unproven natively. Versioned coexistence,
relocation, selective unregister, reuse, Login Items UI, notarization,
reboot/cross-login, real-provider and physical-input acceptance remain unrun. The
native gate remains **NOT PASSED** and Task 2+ remains blocked. The reduced query
budget is not a password-prompt guarantee, and earlier failed attempts remain failed.

The preserved root was left untouched, as were the earlier roots, the personal Host
and unrelated namespaces. No authentication, ServiceManagement, inventory, signing,
keychain, GUI, packaging or build command was run for this documentation update.
Private evidence and details are in the ignored report
`.superpowers/sdd/2026-10-30-host-generation-upgrades/native-history-gate-renewed-run-report.md`.

## sfltool stall diagnosis (2026-10-31, bounded; failure diagnosis only)

A bounded diagnostic follow-up after the renewed authorization was not a gate run and
did not retry the layout. It used only the renewed run's retained private receipts and one
standalone tool invocation. Fixture, driver and test hashes were unchanged, and the tree
was clean before and after.

- The historical unified-log read exited 0 with 153 records / 159,655 bytes and recovered
  the real post-registration tool PID 71303, not observer 71299. authd recorded a
  `system.privilege.admin` rights evaluation for 71303; no matching authorization
  completion, SecurityAgent record or BTM XPC connection for 71303 appeared in the
  retained window. The predicate restricted authd/securityd/tccd/SecurityAgent messages
  to those naming `sfltool`; no UI/session state was retained, so this is missing
  evidence, not absolute proof that no other OS authorization activity occurred.
- One standalone `/usr/bin/sfltool dumpbtm` ran as the normal user with no observer, no
  ServiceManagement or codesign call and the existing 30 s bound. It exited 0 with
  100,650 stdout bytes and 0 stderr bytes. Correlated logs for its PID 40769 recorded the
  normal path: `system.privilege.admin` request, SecurityAgent launch, authorization
  success, BTM XPC and exit. Its actual lifetime was about 7.76 s; the wrapper's
  20.014544 s was a deliberate observation window, not the child's runtime. No input,
  credential or approval was automated, no retry was made, the owned child was reaped
  and no process remained. The one post-run log read exited 0.
- The controller independently parsed the retained logs and reproduced the counts,
  including 21 records / 21,062 bytes for the diagnostic window with PID-correlated
  authorization success and BTM XPC.

At high confidence, the strongest supported localization is that the failed call waited
at the `system.privilege.admin` authorization gate before BTM XPC or database I/O; this
was not an observer or watchdog delay. Why authorization did not complete remains
unknown (for example an invisible or unanswered prompt, a queue, or an authd-side
issue). The evidence does not establish a definitive environmental root cause, BTM
corruption or I/O failure, or a policy fix. Each dump may request system authorization,
and no one-prompt guarantee is made. No reuse of elevated rights, ACL change, `sudo`,
global reset or deadline relaxation is proposed.

The standalone dump is not a fresh gate snapshot, cleanup authority, verified disabled
history or an orphan-free claim, and it does not upgrade any earlier failure. All prior
versioned, GUI, reboot, notarization, real-provider and physical-input limitations remain.
The native gate remains **NOT PASSED** and Task 2+ remains blocked. During the diagnosis
no full gate rerun, signing, registration, status, unregister, `launchctl`, `security`,
old-bundle executable or system-state change was performed. Raw logs and BTM payloads
remain private; details are in the relative ignored report
`.superpowers/sdd/2026-10-30-host-generation-upgrades/sfltool-stall-diagnosis-report.md`.

## User-present native attempt and authorization correlation (2026-10-31; HEAD `2682d94`)

The user explicitly selected "我在场，重测一次" after the warning that a query may prompt. Exactly
one legacy invocation ran on HEAD `2682d94` (documentation-only over `02590de`) from
`05:07:18Z` to `05:07:48Z` (`30.437884 s`) and exited **1**. The fixed 30 s preflight
`sfltool dumpbtm` produced 0 stdout / 0 stderr bytes; the owned process group was killed and
reaped. It made 1 `sfltool`, 0 `launchctl`, 0 `codesign`, 0 signing, 0 build and 0 registration
calls; no fixture was created, the preserved root is empty, no cleanup was needed and versioned
did not run. No retry was authorized.

Afterward the user selected "看到并已批准" when asked whether the prompt appeared. That is
**user-reported manual approval**, not proof that `authd` completed the authorization; it is
not grounds to deny the report or infer wrong credentials or a late action.

One bounded read-only historical unified-log query covered `05:07:17Z..05:07:55Z`: rc 0,
`5.120136 s`, 74,553 bytes, 0 stderr, 77 event records plus 1 summary. It recovered child PID
70910 (observer 70897) and engine 192860: `authd` recorded a `system.privilege.admin` rights
request and credential/session validation, but no PID/engine-correlated completion or BTM XPC in
the tight filtered window. No UI state was captured, and filtered missing events are not
absolute absence. The user report and log gap are both recorded; why approval did not produce
an observed completion is **unknown**. This does not prove the current authorization wait was
the root cause, an OS fault, or rule out the wrapper parent context. The earlier standalone
query success is diagnostic comparison only, not a gate run or cleanup authority. Source hashes
were unchanged and no full Swift/offline suite was rerun. The earlier BTM-unknown /
`CLEANUP INCOMPLETE` result and prior failures remain unchanged, with no fresh absence or
history acceptance. No privileges, timeout or global settings were changed, and no further
retry is authorized by this failed sequence. The native gate remains **NOT PASSED**; Task 2+
remains blocked, and all versioned, Login Items, reboot, notarization, real-provider and
physical-input limits stand. Private details: [native user-present run report](../../../.superpowers/sdd/2026-10-30-host-generation-upgrades/native-user-present-gate-run-report.md)
and [authorization correlation report](../../../.superpowers/sdd/2026-10-30-host-generation-upgrades/user-present-authorization-correlation-report.md).

## Native gate continuation (2026-10-31; HEAD `cec649c`)

At the user's request, the existing native fixture gate was continued on macOS
26.7.1 arm64, using the unchanged reviewed fixture and driver. An initial launch
exited 1 immediately because the temporary root used a noncanonical `/var` path;
no native tool, signing, build or registration was reached. The canonical path
was then used. The normal 30-second `sfltool` bound remained unchanged.

- **Legacy control: PASS**, exit 0. Both Developer ID timestamped fixtures were
  signed. The five expected singleton isolation failures were observed; the
  control accepted exactly those failures. Unregister was acknowledged, status
  was not-registered, and cleanup reported retained disabled history. Three
  `sfltool`, five `launchctl` and six `codesign` calls were observed.
- **Versioned fixture gate: PASS**, exit 0, `GATE PASS: versioned layout, 0
  failed assertions`. A and B had distinct labels, Host identities, registrations
  and independently advancing heartbeats. The checks covered signed-bundle
  relocation, removal of the desktop wrapper, continued identities and
  generations, B's selective unregister while A continued, and identical-key
  reuse. Five `sfltool`, thirteen `launchctl` and twelve `codesign` calls were
  observed. Both services were unregistered and their retained histories
  classified disabled by the gate.
- The fixture/driver/test SHA-256 hashes matched those recorded for the earlier
  reviewed implementation. The working tree was clean and no source was
  changed for the run. Private receipts and preserved fixture roots are under
  the `hostlayout-continue` temporary run root; the local pointer is
  `$TMPDIR/opencode/hostlayout-continue.path`. Raw BTM data remains private.

This passing run does not retroactively change earlier failed runs or resolve why
previous authorization requests stalled. The script's Login Items assertion is
background-record evidence, not a manual UI inspection. Notarization, reboot or
cross-login behavior, real-provider use and physical-input acceptance remain
unverified. The fixture gate is not full feature or production-layout acceptance.

## Login Items UI inspection (2026-10-31)

After the passing fixture gate, the preserved versioned A and B support bundles
were each registered again solely for a UI inspection. Each reported
`status-before=not-registered`, `result=registered`, `status-after=enabled`.
In System Settings > General > Login Items & Extensions > App Background
Activity, the visible list contained three `A.app` rows and two `B.app` rows,
each labelled one item with its switch on. Identically named rows were already
present before this inspection's registration; the displayed names and
accessibility identifiers did not distinguish the current fixture bundle IDs.
A click on the row label and a secondary click did not expose identifying details.
Consequently this is a record of the actual UI presentation, **not proof that a
particular row corresponds to either newly registered fixture**. No switches
were changed. The user-facing ambiguity remains open for Task 1 presentation
acceptance; it does not invalidate the earlier fixture-gate PASS.

Both exact fixture owners were then unregistered successfully; fresh owner status
reported `not-registered` for each, and targeted `launchctl print` returned 113
for each test label. No fresh BTM inventory was taken in this inspection, so its
post-inspection history is not asserted. The scoped register, unregister and
status receipts are in the private `hostlayout-continue` run root identified by
`$TMPDIR/opencode/hostlayout-continue.path`. No production Host was touched.

## Current UI-mode implementation and usage (2026-10-31; through `64b8b17`)

The follow-up `--inspect-login-items` mode is implemented in `cd03dfb..64b8b17`,
in the shell driver and its offline test only. Its 69-test offline suite passed and
the final independent review was clean. Those checks used fake external boundaries;
the actual new-mode UI handoff is **NOT RUN**. The earlier ambiguous `A.app` /
`B.app` observation above remains the only real UI observation and does not
identify newly registered bundles, so Task 1 is not closed by these offline checks.

Run the mode from the operator's own foreground terminal:

```bash
scripts/app/check-host-runtime-layout.sh \
  --root <canonical empty private run root> \
  --signing-identity <existing signing identity> \
  --layout versioned --inspect-login-items
```

- A real interactive foreground controlling terminal is required. Non-TTY,
  background or detached invocation is refused before sensitive work; the mode
  never automates credentials, approval dialogs or settings toggles.
- `--root` must be an existing, canonical, empty, user-owned private directory
  beneath the user's temporary directory and outside the checkout. Use a fresh
  root for each attempt.
- The mode is versioned-only and retains the existing two-signature /
  three-inventory budget; the normal 30-second `sfltool` bound is unchanged.
- The observation window is at most 60 seconds and is shortened by the fixture
  lifetime margin. Enter the complete name of both rows, each exactly
  `MH-<run-id>-A` / `MH-<run-id>-B` or exactly `MH-<run-id>-A.app` /
  `MH-<run-id>-B.app`, then the exact attestation printed by the driver. Missing,
  truncated, extra-suffix, duplicate or ambiguous rows fail.
- Cleanup unregisters only the two current owners and requires exact status,
  job/process/file absence and a fresh inventory. Exact approved disabled history
  may be retained; the run root and evidence are preserved on uncertainty or
  history. Other namespaces, old roots, the personal Host and global settings are
  untouched; no `sudo`, BTM reset or forced cleanup is used.
## Task 12 packaging continuation and candidate-validation limit (2026-11-07)

The release packaging integration recorded in the implementation report adds a
nested, signed-by-packaging `Contents/Helpers/MuxHavenHostRuntime.app` with its
own Host manifest, production deployment namespace and build-qualified agent to
the distribution archive. The archive validator now expects exactly five
Mach-O files and rejects extra or replaced code; signing is inside-out with a
standalone support-app verification. The local ad-hoc desktop, its legacy agent
and its nested support runtime share `org.muxhaven.local.app.development`, while
the distribution desktop, its legacy agent and the nested support runtime use
the production `org.muxhaven.local.app` namespace.

This report preserves the original Task 1/3 layout evidence unchanged. The
layout harness now has a static `--layout production-candidate` mode that
validates a signed support app's manifest, namespace, build-qualified identity,
agent and signature and prints `registration=NOT RUN status=NOT RUN
unregister=NOT RUN`. It has been exercised only with fake signing in its offline
suite. Actual relocation/reuse of a Developer ID production candidate, real
registration/approval, Login Items presentation, notarization and Task 12 step 4
native A/B remain **NOT RUN** and must not be inferred from the packaging change.
The deferred Task 11 step 6 manual checklist merges into that one combined Task
12 step 4 execution only after explicit approval; final automated gates and the
whole-branch review also remain pending.

## Task 12 final command receipt pointer (2026-11-08)

The final automated receipts are appended to the implementation report as
"Task 12 final command results and protocol deviations, 2026-11-08" and are not
repeated here. All eight declared main commands on staged Task 12 tree
`78c8eceaf3bcec202ae1136b23e5ce055921be7b`` exited 0, but compliance is pending:
the pre-Gate 7 quiet check was not validly performed, Gate 8 ran one
nonconforming variant before the exact check, Gate 1's first archive transfer
was zero-byte before any test, and an auxiliary root metadata read failed after
all gates. These are workflow deviations, not changes to this report's earlier
Task 1/3 native evidence, which stays unchanged.

No Task 12 native A/B, real Developer ID/notarization/registration, whole-branch
review, commit or push occurred. The desktop/runtime namespace mismatch and
absent embedded signed support app are fixed in source but have no native
qualification; its merged manual checklist remains unexecuted, and step 4 still
requires explicit user approval. The global `codex` PATH dependency fix also remains a
whole-branch-review obligation after native acceptance. This pointer is factual
status only and claims no full protocol compliance.

## Task 12 deviation acceptance decision (2026-11-08)

On 2026-11-08 the user selected "accept existing results and commit". This
records user acceptance of the existing Task 12 evidence for the planned
exact-subject feature commit and ordinary push; the procedural deviations stay
disclosed. It is not retroactive exact-process compliance and does not erase the
historical **COMPLIANCE PENDING** status above. The invalid pre-Gate 7 quiet
check, double Gate 8 run with omitted `-c` metadata, manifest 1 skip, Swift 18
skips and native limits all remain unchanged, and no replacement check is
authorized or was run for this decision.

Historical Task 11 step 6 remains combined into one future Task 12 step 4 native
A/B run. Any merged native A/B proposal is unexecuted, and no Task 12 native
acceptance or whole-branch review has occurred. The real `codex` dependency
MUSTFIX at Task 12 step 7 remains after approved native acceptance and is not
touched now. No install, service action, Developer ID/notarization/Archive/
release, PR, `main` change, personal Host or global configuration effect is
authorized by this decision. This appendix is acceptance evidence only, not
full protocol compliance.
