# Shared OpenCode services — candidate acceptance

Date: 2026-10-29. Final implementation and measurement tooling: `5bffac3` (including the reviewed
cleanup/broker fixes and the v2 transport readiness fix). Baseline product: `89aca21`. This is an uninstalled
candidate on `hao/cwt/opencode-shared-services`; no personal App, background Host,
global OpenCode registration or account configuration was updated.

Design: [ownership and protocol](../specs/2026-10-29-opencode-shared-services-design.md).
Plan: [implementation and verification](../plans/2026-10-29-opencode-shared-services.md).

## Resulting behavior

Managed v2 launches use a Host-owned authenticated `serve --stdio` child and pass
`--server` to the TUI. MuxHaven no longer injects `--standalone`. An explicit user
`--standalone`, `--server` or utility invocation retains native ownership.

Compatible launches share one service. The key includes the exact executable and
version, normalized effective environment, selected configuration identity and
supported global configuration sources. Different selected paths or changed
source generations get separate services. Original files, native project
precedence and storage locations remain native. The per-window configuration
choice and bridge identity remain independent.

The Host owns private leases and watches verified process birth identities.
Detaching a view releases no healthy terminal or service. End interrupts only
work exclusively attributable to ending clients; incomplete ownership produces a
cleanup warning and preserves other clients. Ending the last lease closes and
reaps the owned service. Recovery acquires a fresh Host/service generation and
persists no endpoint, credential or lease. Older Hosts refuse new managed v2
launches before PTY allocation and use the existing explicit update flow.

## Automated verification

| Check | Evidence |
| --- | --- |
| Full `swift test --no-parallel` | Passed: 854 reported tests across all test products; one existing opt-in native fixture test was skipped. Initial directory assertions were corrected to include the new `g` broker socket. |
| `swift build` | Passed after the reviewed product fixes. |
| `swift build --product MuxHavenMac` | Passed after the reviewed product fixes. |
| Embedded bridge Node suite | 45 tests passed. |
| Offline smoke Python suite | 24 tests passed. |
| `bash scripts/app/test-build-app.sh` | Passed: release layout, relocation, signatures/resources, both languages, hook isolation and safeguards. |
| Independent immutable branch review | Four Important findings at `3d97e75`; all fixed and verified in one pass. No Critical, Minor or declined-to-judge items. |

Focused suites exercised bounded wire decoding, unsafe socket/file substitution,
source replacement and symlinks, process readiness/authentication, EOF and forced
reaping, coalesced startup, pending cancellation, wrong peers/generations, killed
helpers, receipt replay, PID-preserving exec, root ownership, shared-conversation
End and unknown cleanup. Real PTY fixtures covered direct/integrated paths with
2.1.4/2.2.0 version fakes and default/selected configurations.

The initial pre-change default-parallel full suite encountered existing timeout
and prolonged pressure-test behavior. Integration uses the supported explicit
`--no-parallel` option; this runs the entire suite, including measurement tests.
No product test is excluded to obtain a green result. The pre-existing opt-in
`nativeResumeAndConfigSurviveHostLoss` test requires an external fixture environment
and was skipped. The separate native matrix below exercised fresh retained recovery
through the final production Host and actual runtime.

The native shared-client resume case exposed a pre-existing v2 bridge race: a
fresh snapshot completed before initial SSE activity, then the freshness gap left
`ready=false` with `retryAt=Infinity`. A delayed-activity Node regression failed
before the fix. Hydration now waits for live transport evidence and remains
retryable after a freshness gap; it invents no turn result.

## Native fixture evidence

The final matched runs used the same exact OpenCode 2.2.0 binary, isolated
HOME/XDG/project directories, loopback-only synthetic providers, three native
TUIs and Debug Host products. The baseline was built privately from `89aca21`.
The unchanged baseline helper locator required its temporary executable's `/tmp`
alias on this OS; a Foundation-only probe confirmed the alias mismatch. No
baseline product source was changed.

Sanitized result run IDs: baseline `mh-share-88wt5ak8`, candidate
`mh-share-o5mat64i`. Both passed with zero cleanup failures. Raw logs and detailed
samples remain outside Git in private 0700 run directories with 0600 files.

Both runs completed three fixture-model turns, same-conversation second-client
End without ending the survivor, detach/focus/resize/reconnect, two configuration
choices in the same directory without a project override, distinct effective A/B
provider markers `[[2, 0], [0, 2]]`, a separate native project-override check with
markers `[0, 2]`,
a source edit producing another live service, controlled Host crash with an
unrelated child alive, retained conversation recovery through a new Host
generation and normal shutdown. The candidate recovered onto a fresh service;
its retained metadata contained no password, endpoint or lease ID.

| Metric — ten one-second idle samples before turns | Baseline | Candidate |
| --- | ---: | ---: |
| Native TUIs | 3 | 3 |
| Native services | 3 | 1 |
| Complete Host process family | 7 | 5 |
| Summed physical footprint median | 803.12 MiB | 476.20 MiB |
| Physical footprint range | 763.94–805.02 MiB | 473.50–481.05 MiB |
| Aggregate CPU median | 4.583% | 5.226% |
| Aggregate CPU range | 3.595–18.818% | 3.730–12.583% |

The measured footprint median decreased by 326.92 MiB, about
40.7%, in this controlled workload. The metric sums `ri_phys_footprint` over all
owned Host, TUI and service processes; it is not unique physical pages or
whole-machine memory pressure. CPU time uses native Mach ticks converted with
`mach_timebase_info`; 100% represents one fully used core. A controlled process
cross-check agreed with Python's process CPU clock (ratio 1.001). Earlier
unconverted CPU figures were discarded; footprint measurements were unaffected.
The final short sample does **not** demonstrate lower idle CPU: the candidate's
median is slightly higher and the ranges overlap. No CPU improvement is claimed.
Existing unrelated machine workload is outside the measured process family.

Native v1 1.19.4 regression run `mh-live-yz2pmafk` passed independent initial
bindings, fixture-model turns, private artifacts and owned cleanup through the
preserved v1 launch path. Native 2.1.4 was unavailable and is **notRun**; version
fakes do not replace that evidence.

The fixture gate writer also gained atomic no-clobber publication after a run
caught a TUI reading partial JSON. Its regression failed before the change and
passed afterward. Earlier diagnostic runs and this fixture failure are not
counted as final acceptance passes.


## Independent review fixes

The reviewer assessed the immutable `9afd3b9..3d97e75` range read-only and returned
**With fixes**. The implementation author accepted all four Important findings;
there were no deferred minors or declined-to-judge behaviors. Each was covered by
a regression observed failing before the fix, then by the green full suite.

| Finding | Regression/evidence | Fix |
| --- | --- | --- |
| Serial independent group stops exceed the RPC budget | `independentSlowGroupsEndConcurrentlyWithinRPCBudget`: two four-second stops were serial before the fix and finish within seven seconds afterward | `997e207` |
| Concurrent End loses `cleanupUnconfirmed` | `overlappingEndCallersBothReceiveCleanupFailure`: both callers receive the original failure and one interrupt is issued | `997e207` |
| Broker directory replaced between pin and connect | `replacedDirectoryCannotReceiveAuthorizationOrEnvironment`: replacement socket received request bytes before the fix, zero afterward | `b1adf8c` |
| Native selected configuration was masked by project override | `test_selectedConfigurationRequiresItsOwnEffectiveProvider` and final native A/B markers; project precedence is checked separately | `6d8dfb7` |

The fix pass also corrected a measurement defect discovered during calibration:
`test_cpuTimeUsesNativeMachTimebase` failed with 2.4% instead of 100% for a synthetic
one-core workload, then passed after conversion (`5bffac3`). Final native sampling
was rerun with the corrected tooling. Product code was unchanged by that unit fix.

## Execution decisions

- Ruling: proceed with focused task tests and repeat full suite serially at integration — concurrent baseline saturation prevents a useful green comparison — cost if wrong: a pre-existing failure could be attributed to candidate until isolated.
- Task 6: Ruling: put real broker/exec tests in OpenCodeSharedExecutionTests.swift rather than expanding legacy HookExecutableTests — preserve its 2-second query harness while the new phase owns a distinct process deadline — cost if wrong: missing legacy coupling; both suites remain in task verification.
- Task 7: Ruling: validated terminal reports publish into a lock-owned claim store synchronously; registry lease/process ownership remains actor-isolated — per-report Tasks could reorder route history or require a new mailbox — cost if wrong: contention on a short reducer lock; no I/O or actor awaits occur under it.
- Task 9: Ruling: the new lifecycle test is verification of Tasks 3–8 and passed on its first run; offline runner tests supply this task’s RED via missing shared-services.py — do not manufacture a product failure — cost if wrong: lifecycle coverage lacks an observed pre-implementation failure.
- Task 9: Ruling: fix the existing v2 first-activity/hydration race exposed by a resumed shared client — a fast snapshot before initial SSE activity left ready=false with retryAt=Infinity, preventing required same-conversation monitoring — cost if wrong: v2 hydration now waits for live transport evidence; v1 is unchanged. Regression observed RED in Node before the fix.
- Task 9: Ruling: execute the untouched temporary baseline through its /tmp alias — Foundation on this OS canonicalizes /private/tmp to /tmp, so the baseline no-symlink helper locator refused the opposite alias; a Foundation-only probe verified the cause — cost if wrong: comparison tooling may be OS-specific; no baseline product source was changed.

## Remaining acceptance

No real provider/account calls, permission/trust/login/upgrade decisions,
physical keyboard/Chinese IME, full App window behavior or dual-Mac acceptance was
performed. The native fixture does not establish those behaviors. Run the
[operator procedures](../../../scripts/opencode-bridge/README.md) for those cases.
No installation, Host replacement, release or deployment is implied by these
checks. The branch and worktree remain available for review.
