# Worktree launch acceptance

Execution checkpoint: 2026-10-30, Australia/Sydney.

**Implementation and automated integration are complete. Full phase acceptance is PARTIAL:** native window interaction, physical IMEs, verified providers, phase-4 native-Host pairing and matched visible-latency acceptance remain OPEN. This report does not qualify installation, a release or the running user Host.

## Source and scope

Branch `feat/workspace-worktree-launch`, based on reviewed Git review tip `9d3e7d8e040518687185b80b207680f6b62d956e`. Pre-review code `d53124f` includes W1–W4 and baseline repairs. Final corrective code is `f5c25deab49373f9b39275234b98c6988fff3d9d`; documentation commits after it do not change that source. The original untracked 2026-10-29 handoff remains untouched. Ignored diagnostics stay in the selected worktree; they are not portable committed evidence.

Commits: `e8474c4` complete argument-record fixture readiness; `c80deb6` listing/capability; `0fe8fa5` bounded creation/RPC ownership; `d17c7ce` accepted-write exit handling; `9e39fd5` launch UI; `efe9a06` destination reservation, explicit busy retry and complete-write channel-error handling; `d53124f` integrated idle-stop ownership, Git pointer parsing and native inventory; `f5c25de` final review fixes and LF/CRLF pointer correctness.

## Implemented behavior

- Current directory remains available for plain folders and older Hosts. Existing/New worktree modes use independent optional `worktreeRevision=1`; phase-4 `repositoryRevision=1` alone enables neither. Unknown operations are rejected before transmission.
- Strict NUL enumeration preserves valid UTF-8 spaces, embedded newlines and Chinese paths, with explicit bare/detached/locked/prunable states and bounded entry/output/body sizes. No repair/prune is performed. Git pointer resolution preserves embedded newlines and spaces while removing native terminal CR/LF bytes.
- The Host verifies a normal repository, explicit new branch, local base pinned to a commit OID, unused destination and unchanged canonical source/parent. It uses literal argv and child-local Git override scrubbing. No force, fetch, dirty-file copy, setup script or conversation fork is added. Native Git hooks/filters retain their normal behavior.
- At most two Git children and sixteen queued reads; 60-second mutation / 90-second mutation RPC budgets; 128 cached operations, 120-second completed retention, no active eviction. Same generation/ID/payload joins or replays; changed payload fails before client coalescing and again at the Host. Host changes never silently replay mutation.
- Cancellation stops preflight. Once checkout starts, the Host owns its bounded result across caller loss. Same canonical destinations are reserved within this Host; external Git races remain native Git's authority. Partial/successful directories and branches survive later errors. No rollback/deletion is attempted. Idle stop refuses active preparation/mutation and pending terminal startup/recovery.
- Current/Existing/New controls reuse the existing launch flow. Branch/base/destination are explicit; existing session count and local-file-only isolation are shown. Harness/config/workspace validation precedes mutation. Successful and replayed preparations require a fresh canonical re-list before terminal creation and after every asynchronous boundary retain panel/generation authority.
- A replaced/cancelled panel cannot launch late work or end an existing terminal. Terminal failure keeps the prepared location with explicit re-list/reuse. A cached pre-mutation busy refusal allows a new explicit operation identity; uncertain results require reconciliation. First prompts remain disabled.
- Return/Escape respect marked text. Cancel is disabled throughout the creation request because the wire has no mutation-start progress event. Both localizations and generated Xcode inventory are updated.

## Test-first evidence and final checks

| Check | Executed result |
| --- | --- |
| W1 parser/real Git/RPC compatibility | Focused 19 tests / 2 suites GREEN after RED. |
| W2 creation/cache/RPC/runner | Focused 48 / 5 GREEN, including actual 60-second timeout, pinned moving ref, lost reply, cancellation, replaced source/parent, conflicting Git environment and Host replacement. |
| W3 UI/model/launch/localization/grouping | Focused 98 / 12 GREEN; later explicit-busy-retry and write/destination regressions RED→GREEN. W3 full default run GREEN 986 / 121. |
| W4 complete service/RPC/PTY/persistence chain | Focused 37 / 5 GREEN. Original idle-stop and literal pointer cases each observed RED before repair. |
| Final fix-pass `swift test` (default scheduling) | **990 tests / 122 suites, exit 0**, 128.042 seconds. Mac 212/27; Ingress 31/6; Host 609/67; Core 138/22. Nested memory child is not an extra test. |
| Pre-review `swift test --no-parallel` at `d53124f` | 989 / 122, exit 0, 427.908 seconds; preserved alongside the earlier default failure. |
| `swift build`; `swift build --product MuxHavenMac` | Both exit 0. |
| Native inventory / release-tool tests | XcodeGen regenerated; all 109 Python tests passed again after final fixes. |
| `bash scripts/app/test-build-app.sh` | Final rerun exit 0, 69.306 seconds; guarded non-installed assembly, signatures/resources/relocation, both owner Strings, icon/metadata/helper isolation and refusal fixtures PASS. Ad-hoc local assembly only. |

The real integration test creates source plus two linked worktrees, including spaces/Chinese and an embedded newline. Controlled Python PTYs edit independent files; one local commit changes only its worktree HEAD. Repository identities share commonDirectory and retain three gitDirectory/branch identities. Actual persistent RPC disconnect/reconnect preserves terminal/record IDs, timestamps, working directories, configured synthetic harness metadata and live PTYs, with a fresh ping response. Python is the actual executable: the OpenCode label/configuration in this test is metadata only, not provider acceptance.

One inherited isolated native-OpenCode fixture remains skipped; a skip is not provider evidence. Existing compiler diagnostics include the locator fixture's Sendable capture and packaging's deprecated spawn-chdir/weak-capture warnings.

## Baseline failures and diagnosis limits

- A preexisting test read argv as soon as its file existed. A controlled partial-record regression proved that assumption invalid; it now waits for complete NUL records and checks the count before indexing.
- Actual diagnostics captured child exit before the successful accepted-input callback, and separately a DispatchIO cancellation reporting all requested bytes written. The queue settles that active input from its complete byte count, rejects queued/partial/unknown writes and stops unhealthy channels without replay. Deterministic queue regressions pass; earlier direct-startup fixtures also passed repeated diagnostics. These fixes do not explain every historical timing failure.
- A minimal owned Darwin listener probe proved shutdown(listening) returns ENOTCONN while accept stays blocked. An owned wake pipe now releases the listener worker; accepted sockets restore blocking mode. Generation/RPC and full-suite checks pass.
- A zombie-only owned Git process group returned EPERM to KILL. Acceptance of that case requires successful owned waitpid and subsequent ESRCH; other cleanup failures remain errors. The rare external-reaper/SIGCHLD case remains unqualified.
- W4's first default full run failed one existing `PTYReadEOFTerminationTests.readEOFDoesNotPreventSafeTERMOrOwnerRelease(false)` at its EOF readiness deadline. The exact case passed a bounded 50-repeat diagnostic, and the complete serial run passed. **No reliable root cause or concurrent-suite fix is claimed.** Failed logs remain alongside passing windows; no assertion, deadline or signal policy was relaxed.

## Native attempt and open gates

A uniquely named disposable fixture compiled 54 unchanged production source bodies, replacing only the delegate with private preferences/HOME, namespace and owned persistent Host/RPC entry points. App and Host receipts identify `d53124f`, clean source, status revision 4, repository/worktree revision 1 and OpenCode launch revision 2. This establishes bootstrap/runtime identity only.

The native UI tool's app lookup failed with `timeoutReached` after 534.2 seconds. No accessibility/window state or interaction was obtained. The bootstrap driver also reached stdin EOF rather than retaining its children; the exact disposable App/Host processes were subsequently absent in a bounded PID/UID/executable check. No signal was issued. **No graceful GUI quit/reopen, joined cleanup or native-window acceptance is claimed.** The attempt never registered launchd, installed the app, launched a provider or attached to the user's Host.

Still OPEN: actual Current/Existing/New window interaction, GUI quit/reopen, native phase-4 Host pairing, physical Apple Pinyin/Sogou, audible VoiceOver, verified Claude/Codex/OpenCode launches and notification display/click/mute. AppKit composition/keyboard tests and RPC persistence are narrower evidence. Worktree preparation beside busy PTY output has no matched attributable visible-latency measurement. Prepared ignored benchmark sources were not compiled or executed and provide no measurements.

## Review

A fresh `gpt-6-astra` reviewer read `9d3e7d8..3b32f7c`, surrounding production code, tests, ledger and retained validation outputs, read-only. It returned **0 Critical, 2 Important, 0 Minor**, with a “With fixes” verdict. Both Important findings were accepted by user effect and resolved in one authorized TDD fix pass; no second review was dispatched.

1. **Preserve successful preparation through failed verification.** The original handler covered creation only. Source re-list timeout, target disconnect and either membership failure could lose the prepared-location/reconciliation UI. `failedPostCreationVerificationRetainsLocationAndRequiresExplicitReconciliation` observed RED in four scenarios, then GREEN: the location remains visible, no terminal/new mutation starts before reconciliation, and fresh re-list/reuse succeeds without another creation.
2. **Retry confirmed unmutated refusals.** Only busy had retired its cached failure ID. `explicitRetryAfterUnmutatedRefusalUsesAFreshOperation` observed RED for repaired invalidRequest/notRepository/gitFailed/cancelled conditions, then GREEN alongside busy. New IDs are used only for later explicit attempts after those domain refusals; successful/replayed/uncertain results retain ownership and reconciliation.

The author additionally reproduced a CRLF regression: Swift treats CRLF as one grapheme, so comparing the final Character with CR or LF did not remove it. The existing literal-pointer test was parameterized over LF/CRLF (RED1 issue → GREEN); terminal CR/LF Unicode scalars are now removed. A disposable system-Git probe independently confirmed both terminators preserve the embedded newline/trailing space path.

The fix-pass behavioral RED comprised 36 Mac issues and one Core issue; an earlier test-declaration compiler typo is retained separately. Focused launch/cache/RPC/creation checks passed, including the actual 60-second timeout. Final default full suite **990/122**, both builds, 109 release-tool tests and guarded packaging all passed on unchanged fix-pass source. Corrective code commit: `f5c25deab49373f9b39275234b98c6988fff3d9d`.

Packaging ran before that commit, with receipt `3b32f7c` plus the verified dirty delta (SHA-256 `5bab783e4043cc2dc5a266647fa5df5e38221da5498fcfc9f3e9d93a0fc82251`). It is not a final-SHA release artifact. The earlier native bootstrap at `d53124f` did not exercise this corrective source; native acceptance stays OPEN. The earlier default EOF failure is preserved, with no root-cause claim. No deferred minors.

The reviewer declined seven evidence classes: native window/older-Host pairing; real providers/correlation; physical input/accessibility/notifications; visible performance/cadence; the EOF cause; external reapers; installation/Host replacement/release. Every disposition and its cost is recorded below.


## Execution decisions and costs

- Ruling: reuse selected linked checkout on focused successor branch; keep phase-4 branch at reviewed tip — preserves ignored diagnostic custody and review range — cost if wrong: later integration must account for sequential branches.
- Ruling: preserve this phase ignored evidence rather than delete it on completion — user specifically relies on same-workspace evidence — cost if wrong: local disk usage.
- Ruling: fix the independently observed partial-argv test reader before declaring full validation; existence is not complete publication — concrete baseline crash proves the fixture assumption is invalid — cost if wrong: additional test-only readiness complexity. Other notRunning/timing failures remain separate, unproven causes.
- Ruling: repair existing HostRPCServer stop ownership after generation regression failed socketExists — a minimal owned socket probe confirmed macOS shutdown(listening) returns ENOTCONN and leaves accept blocked. Dedicated wake pipe plus nonblocking accept releases the owned worker without timer polling or cross-thread descriptor close — cost if wrong: listener lifecycle regression; generation/RPC/full suite gates apply.
- Ruling: task-done runs full swift test as broader coverage than the named W2 filter (which already passed in full) — closes integrated baseline without repeating the isolated 60-second case twice — cost if wrong: failure attribution requires named logs retained. W4 must cover stopIfIdle during pending mutation; current LocalTerminalHost checks terminals only.
- Ruling: locked worktrees are displayed but not selectable alongside bare/prunable/missing entries — conservative interpretation of listed unavailable states and no repair — cost if wrong: user must manually unlock an otherwise usable worktree.
- Ruling: Cancel is conservatively disabled from submitting createWorktree through its result because the wire has no mutation-start progress event; window loss still cancels preflight and never rolls back started checkout — cost if wrong: Cancel unavailable during that request preflight.
- Ruling: task-done runs the broader full suite after the named focused filters passed — integrated baseline plus W2 timeout/ownership are checked once — cost if wrong: additional attribution uses retained full logs. Native Xcode inventory is updated in W4 as the plan specifies. W4 must cover literal newline worktree paths against existing Core RepositoryResolver gitfile parsing; static inspection indicates its first-line split cannot resolve such paths.
- Ruling: preserve default full RED and qualify the controlled full scheduling window separately — no supported EOF root cause and no assertion/deadline suppression — cost if wrong: concurrent-suite flakiness can recur. Initial unsupported --repetitions CLI invocation failed before running tests and is retained; supported --maximum-repetitions 50 --repeat-until fail used next.
- Ruling: retain native window, provider and physical input acceptance as OPEN after the UI tool timeout — bootstrap receipts and AppKit unit tests cannot substitute for those observations — cost if wrong: separate window/operator acceptance remains required.
- Ruling: retain production presentation cadence 120 with matched comparison UNEXECUTED — no attributable renderer completion and this native UI access attempt failed, so no data can meet the selection gate — cost if wrong: potential CPU improvement remains unevaluated. Prepared ignored benchmark sources are uncompiled/unexecuted and provide no measurement evidence.
- Ruling: W4 completion records the implemented/automated integration contract and explicit acceptance disposition, not full five-phase acceptance — master spec permits specific open gates and forbids fabricated runtime/provider/hardware results — cost if wrong: users must read the report before treating the bundle as accepted.
- Ruling: native Current/Existing/New interaction, GUI reopen and native phase-4 Host pairing remain OPEN — no window observation after tool timeout, while RPC/model tests establish narrower behavior — cost if wrong: later native pairing/interaction qualification remains required.
- Ruling: real providers/correlation remain OPEN — synthetic Python metadata cannot prove provider identities and operator capture rules still apply — cost if wrong: attention capabilities cannot be widened yet.
- Ruling: physical Apple Pinyin/Sogou, audible VoiceOver and notification display/click/mute remain OPEN — require actual physical/interactive evidence — cost if wrong: those accessibility/notification flows remain unqualified.
- Ruling: visible-latency/CPU/cadence improvement remains OPEN — no matched measurements and no attributed frame callback; retain120 — cost if wrong: potential CPU benefit remains unevaluated.
- Ruling: retain default EOF failure without root-cause attribution — repeats/serial green do not identify cause — cost if wrong: concurrency-sensitive EOF readiness may recur.
- Ruling: external-reaper/SIGCHLD behavior remains unqualified — tested runner owns sole reaping and no supported external-reaper trigger established — cost if wrong: no safety qualification for that uncommon process environment.
- Ruling: installation, user Host replacement and distribution remain separate — this scope implements/tests/reviews and does not authorize those delivery effects — cost if wrong: no installed/release readiness claim.

Deferred minors: none.
