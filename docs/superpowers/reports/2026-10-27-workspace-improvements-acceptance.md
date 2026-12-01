# Workspace improvements integrated acceptance

Execution checkpoint: 2026-10-30, Australia/Sydney. **PARTIAL — local implementation/automated checks are distinct from full provider, performance and physical acceptance.**

The pre-main-integration feature checkpoint was on `feat/workspace-performance-acceptance`, with runtime tooling frozen at `38ac42a` from integrated phase-5 base `82b0458`. Production App/Host source is unchanged by this performance phase. Final phase-5 corrective code remains `f5c25deab49373f9b39275234b98c6988fff3d9d`. Existing Quick switch and Git review reports retain their own reviewed source/native evidence; those historical checks were not retroactively rerun on their original snapshots.

Current delivery candidate: `hao/cwt/workspace-improvements-integration` integrates
remote main `000e026` (#55). Final complete serial validation reports **1,171 tests /
152 suites**, both builds, strict-worker 2, Node bridge 112, Python performance 23,
OpenCode tooling 30, release/native inventory 115 and guarded app assembly pass.
The [main integration report](2026-10-30-workspace-main-integration.md) records the
25-file conflict resolution, review fixes, corrected test fixtures, preserved
default-parallel failures and interrupted test-helper diagnosis. Frozen benchmark
results remain scoped to 38ac42a and do not measure this merged production tree.

| Phase | Current disposition | Evidence / remaining gate |
| --- | --- | --- |
| Status and attention S1–S4 | Automated implementation present; live acceptance PARTIAL | Strict captured Claude file-request support and truthful capabilities remain. Stable late-turn correlation and enhanced Codex hooks lack owning-provider identity/trust/configuration evidence. Real providers and notifications remain OPEN. [Report](2026-10-27-workspace-01-agent-status-acceptance.md). |
| Responsiveness P1–P4 | P3 evaluated; P4 controlled runtime complete; physical/visible gates OPEN | 180 matched 120/60/30 windows and three five-minute foreground returns completed. Retain 120: both lower rates reduce CPU but exceed the 10% relative echo p95 regression limit in all conditions. Feed proxies do not close coherent displayed-frame or physical gates. [Runtime report](2026-10-30-workspace-responsiveness-runtime.md). |
| Quick switch Q1–Q3 | Implementation, automated and scoped native-fixture review complete | Physical IMEs, audible VoiceOver and matched visible latency remain OPEN. [Report](2026-10-27-workspace-03-quick-switch-acceptance.md). |
| Git review G1–G4 | Implementation, automated and scoped native-fixture review complete | Standard packaged-app/third-party editor, physical input and performance gates remain OPEN. [Report](2026-10-27-workspace-04-git-review-acceptance.md). |
| Worktree launch W1–W4 | Implementation and automated integration complete; acceptance PARTIAL | Real Git/RPC/controlled PTY isolation, operation ownership, cancellation, persistence and older-Host codec/gating tests pass. Native UI access timed out; actual window/provider/IME/performance gates remain OPEN. [Report](2026-10-27-workspace-05-worktree-launch-acceptance.md). |

## Feature-phase checks retained before main integration

On final corrective phase-5 code: complete default `swift test` **990 tests / 122 suites passed**, both Swift builds passed, Xcode source inventory regenerated, **109 release-tool tests passed again**, guarded local app assembly passed again. The first default full W4 window recorded one existing EOF-readiness failure; a 50-repeat focused diagnostic and a pre-review full serial run (989/122) passed without establishing its cause. W3's preceding default full window passed 986/121. Preserve all those observations rather than calling the failure solved.

Actual service/RPC integration proves separate files, HEADs and worktree metadata, shared repository grouping and continued controlled PTYs after attachment disconnect/reconnect. It does not exercise a provider or a user quitting/reopening the standard GUI.

## Why the remaining gates stay open

The capture kit is explicitly user-operated, with per-run trust/login/configuration and permission rules; no new operator capture was supplied. No provider, version/help execution, trust response or global configuration edit was performed. Missing stable provider correlation cannot be manufactured from internal generations or synthetic fixtures. Physical keyboard/IME, notification interaction and audible VoiceOver likewise require their actual observations.

The renderer's process-wide frame callback has no view/content/generation identity. It cannot pair a synthetic input with a coherent displayed frame. Structural application-to-feed timing is a proxy; it cannot close the 50/150/250 ms visible budgets or select a new cadence. The later isolated native fixture completed the full runtime matrix without depending on the earlier timed-out UI tool. Synthetic native CPU reductions and feed timings are now measured, with all repeats and outliers retained; the [runtime report](2026-10-30-workspace-responsiveness-runtime.md) records scope, identities and cleanup. P3 selects retain 120. This does not establish a resolved foreground stall or close P4 physical/visible-frame acceptance.

The automated checks and controlled responsiveness runtime acquisition have completed; the overall five-phase acceptance remains open for those concrete provider/hardware/runtime gates. At that feature-phase checkpoint, no installation, user Host replacement, main integration, push or publication had occurred. Local feature branches/worktree, original untracked handoff and ignored diagnostics remain preserved.

A fresh independent `gpt-6-astra` review found 0 Critical, 2 Important and 0 Minor issues in phase 5. Both Important failure paths were reproduced and fixed in one TDD pass, with final default full990/122 and required build/package checks GREEN. An author-found CRLF pointer regression was reproduced and fixed in that same pass. No re-review or additional acceptance is implied. The [phase-5 report](2026-10-27-workspace-05-worktree-launch-acceptance.md#review) records findings, evidence, all declined judgments and every execution decision/cost. No deferred minors.


Performance continuation: the fresh whole-phase review found 0 Critical, 2 Important
and 0 Minor issues in acquisition provenance and failure cleanup. Both were
reproduced and fixed in one TDD pass. Final default Swift 990/122, performance-tool
23, release/native-inventory 109 and both builds passed; numeric re-export is
byte-identical to the frozen cohort. There was no re-review. The [runtime report](2026-10-30-workspace-responsiveness-runtime.md#review)
records all findings, declined judgments, decisions/costs and remaining physical
acceptance. No deferred minors.
