# Phase 2 executor status — delivered backend, blocked bundle checkpoint

Date: 2026-10-22. Branch: `feat/ui-shell`. This is an integration handoff, **not
V0.1 readiness, Task 15 completion or Phase 2 acceptance**. No new production
behavior was authored during this documentation/commit operation.

## Current gate and delivery

Phase 1B is complete: the user decided **G1-R PASS WITH ACCEPTED RISK** on
2026-10-21, accepting human run 1 plus the attributed automated reruns and R-a–R-e.
The [historical acceptance report](2026-10-20-g1r-acceptance.md#g1-r-outcome--pass-with-accepted-risk)
is unchanged. Its earlier FAIL/BLOCKED entries are history, not today's gate.
Phase 1 acceptance does not accept Phase 2.

Task 1 was the design owner's pre-existing contract commit
`581872f4aa87aa54ed32b6d8414352373ea67d63` (reported 287 tests / 34 suites).
Executor Tasks 2–9 were delivered in the following commits. Counts are the
reported bare Swift suite at each task, not tests rerun for this handoff.

| Task | Commit | Delivered scope | Swift tests / suites |
| --- | --- | --- | --- |
| 2 | `911f7fe1c4e6792b6cc814a813e782892859cc06` | Per-instance private runtime, lifetime cleanup and concrete Host shutdown | 304 / 35 |
| 3 | `d657535ded03ac29c56b27a0b880e165f4c384ea` | Shared Foundation-only launch argument/file descriptors, automatic loopback port selection | 313 / 37 |
| 4 | `809a25fa31bd93b0bcbb44972b0ca2226892bb9e` | Hook launch/startup queries and shell lifetime announcements | 325 / 37 |
| 5 | `af45fe05637c06929fc0eaac7ae415bc1dba130e` | Private foreground zsh integration, original startup/argv/environment preservation | 342 / 38 |
| 6 | `d6b34a790e91544d5b75073406ab95f7e9c937a8` | Host catalogue activity, prompt-authorized OpenCode binding, typed attention | 366 / 39 |
| 7 | `322f8101f0d8a4933355e11fabedf4399093abe7` | User-only help/approval evidence tooling; **actual evidence partial**, no prompt-form confirmation | 366 / 39 |
| 8 | `d1ee4fb65bbb8a9fbad4af36966274615c33924c` | Bounded executable lookup and prompt-free startup APIs, not launch-panel UI | 388 / 40 |
| 9 | `76c8f1c4954b6eb6fea86958793067040724fb11` | Private bounded preferences store; no persisted prompts | 403 / 41 |

The reviewed Host fixes persist in local checkpoint
`4dddb8b0c05a1733da57104beb7e00a60ec418ae`, **8 Host source/test files**, including
the zsh fixture follow-up. Publication fixes belong to the separate Task 15
**PARTIAL** checkpoint, together with bundle tooling, hook discovery, permitted
AppDelegate Host wiring and these docs: **11 source/tooling paths plus two docs
(13 files)**. Its final SHA is recorded after commit
in the ignored checkpoint report/ledger, without amending this document.

**Task 15 remains PARTIAL/BLOCKED.** Design-owned Tasks **10–14 and 16 are not
implemented**: status display, Needs you/unread/⌘J, launch panel, workspace
organization/persistence UI, notifications/Dock/settings, and Phase 2 acceptance.
The existing Phase 1 shell UI is not those features. No install or UI/provider
verification is established by a checkpoint.

## Review disposition and current runtime limits

The controller's recorded independent whole-range review covered
`581872f..76c8f1c` plus Task 15 drafts and the zsh follow-up; it requested changes.
The subsequent independent read-only re-review inspected the fixes and saved
evidence, ran no new checks, and marked owned findings **1/2/4/5/7/8 ADDRESSED**
with no new material issue in that scope. Protected findings **3/6 remain
NOT ADDRESSED**, not waived. These are attributed reviewer returns, not a new
review or runtime observation by this checkpoint author.

- **1/2, publication/backup:** native exact exclusive `renamex_np` with named
  `RENAME_EXCL | RENAME_NOFOLLOW_ANY` replaces shell `mv -n` semantics. Failed
  restoration retains stage/`previous.app`, reports the recovery path and keeps
  failure status. The old backup-deletion/container-move defects are addressed,
  not current unresolved safety claims; this does **not** pass bundle/install gates.
- **4, status handoff:** ingress retains at most **16 messages / 65,536 payload
  bytes**, including active delivery, with one weak drain and an accepted FIFO
  prefix. Overflow explicitly poisons monitoring for that terminal; later starts
  cannot repair missing lifetime authority. **A new terminal is required.** Monitor
  consumption awaits each queue application, with cancellation independent of a
  blocked terminal queue. Existing upstream bounds and generation gates remain.
- **5, lifetime overlap:** new background/subshell wrapper invocations execute the
  plain command, without injected arguments or announcements: **Not monitored**.
  Kind-only start/end cannot safely identify overlapping monitored runs; no run-ID
  protocol was invented. Foreground exact argv/status handling is retained.
- **7, lookup ownership:** Host shutdown cancels and joins all in-flight owned
  resolver children, including replaced locators; concurrent shutdown callers
  share the join. It does not search PIDs or claim descendant-tree cleanup.
- **8, fixture observation:** positive zsh assertions share the unchanged 250 ms /
  5 ms bounded wait and exact count/order/kind/port/status assertions. Delayed
  delivery passes while suppressed ends still fail; no timeout growth or retry.

Host status is now integrated with eligible terminal lifetimes. OpenCode starts
on its announced/generated IPv4 loopback port and binds/rebinds only from the
capture-derived complete user-role prompt-event shape. It is **not permanently
unbound**, but this is not proof of every live TUI selection: unsupported variants,
server-list IDs and TUI switches without prompting cannot authorize binding.
Capabilities remain the observed subsets Claude `0x08b`, Codex `0x088`, OpenCode
`0x13f`; synthetic tests do not expand them. Disconnect/EOF never means success.
**MonitoringLost remains sticky** on transport-only reconnect because no captured
authoritative resynchronization snapshot is implemented. Ingress overflow is the
stronger terminal-lifetime poison described above.

All three nonempty `firstPrompt` forms remain **unverified and rejected before
lookup/spawn/allocation**; prompt-free startup is the supported Host path. No
OpenCode permission-ask override is available without joint captured Config and
installed-compatible merge evidence. Codex notify remains read-only/preserved;
nonempty custom `CODEX_HOME` is refused rather than consulting the wrong config.

App preferences (`Preferences`) encode last launch as **harness only**, never
`firstPrompt`; recents are deduplicated/capped at ten. Tests used temporary stores,
not real Application Support. Design-owned app-preferences/settings wiring remains
pending: AppDelegate uses a valid discovered hook plus **default**
`Preferences().shellIntegration`, not a loaded saved opt-out. No actual preference
installation/restart acceptance is claimed.

Legacy prompt bytes already on disk are not rewritten by load; only an explicit
save removes them from the active file. Quarantined bytes are retained, not erased.

**API change:** the public `HarnessLaunchContext.loopbackPort` parameter was
removed in Task 3. External source callers using it must migrate to automatic
selection. Selection is not a held port reservation. Concrete
`LocalTerminalHost.shutdown()` is now explicitly async to join lookup cleanup;
external actor callers already await it. The settled `TerminalHost` contract is
unchanged by the review-fix checkpoint.

## Validation provenance

The latest author validation below belongs to the reviewed working tree based at
`76c8f1c`, before the two local checkpoints. The independent re-review inspected
saved evidence, not reruns. **This integration executed documentation/Git checks
only; none of these builds/tests is claimed fresh after either commit.** The
controller must arrange fresh final testing. Earlier failures remain recorded;
they were not erased or relabeled green.

| Recorded check | Recorded result | Evidence in retained Phase 2 workspace |
| --- | --- | --- |
| `swift build` | PASS, 1.77 s | `review-fix-build-verified.log` |
| Bare `swift test` | PASS, **416 tests / 43 suites**, 98.527 s | `review-fix-swift-test-verified.log` |
| Focused router/handoff/zsh/locator/shutdown | PASS, **52 / 5**, 5.365 s | `review-fix-focused-final.log` |
| Mac product / release hook product | PASS, 0.34 / 0.50 s; not launched | `review-fix-mac-product-verified.log`, `review-fix-hook-product.log` |
| Release hook `otool -L` | No AppKit/Metal/CoreText/SwiftTerm | `review-fix-hook-otool.log` |
| Isolated budget + isolation regressions | PASS, 4 / 2; child delta **21,757,976 / 67,108,864 bytes**, not whole-Host/peak memory | `review-fix-budget.log` |
| Native publication Python tests | PASS, **7 tests**, helper compiled in Swift 6 mode | `review-fix-publication-final.log` |
| Bash syntax | PASS for build/publication/bundle-test scripts | `review-fix-shell-syntax.log` |
| Exact Linux source-copy command below | PASS, 63.79 s build; **compile/link only, zero runtime tests** | `review-fix-linux-final.log` |
| Mandatory `/bin/bash scripts/app/test-build-app.sh` | **FAIL**, exit 1: `unsealed contents present in the bundle root` | `review-fix-bundle.log` |
| Task 7 synthetic Python / in-memory syntax | Earlier PASS, **63 tests / 14 files**; not rerun for review fixes or checkpoints | `task-7-python-verified.log`, `task-7-syntax-verified.log` |

The exact approved Linux command recorded by the executor (not rerun here):

```sh
docker run --rm -v "$PWD":/src:ro swift:6.2 sh -c 'mkdir /work && tar -C /src --exclude=./.build --exclude=./.swiftpm -cf - . | tar -C /work -xf - && cd /work && swift build --build-tests -j 2'
```

Workspace evidence lives under the repository-relative ignored directory
`.superpowers/sdd/2026-10-21-phase-2-v0-1-preview/`: `progress.md`, per-task reports,
`final-review.md`, `final-re-review.md`, `review-fix-report.md` and distinct logs.
Those local artifacts are **not portable published links**. This committed report
carries the delivery/results/limits needed by another checkout; do not infer that
the ignored logs will exist there. Fresh doc/Git results and both exact checkpoint
SHAs/file counts are in local `checkpoint-report.md` and `checkpoint-*` logs.

## Task 15 mandatory bundle blocker

Release products can build, but the actual generated SwiftPM resource accessor
searches app-root `MuxHaven_MuxHavenMac.bundle`, then an absolute checkout fallback.
The protected caller `Apps/MuxHavenMac/Strings.swift` uses `Bundle.module`, not
standard `Contents/Resources` selection. The draft root resource symlink is still
present and **actually rejected by codesign** with the error above. A separate
Contents-only diagnostic signed, but found app-root lookup missing and standard
resources present: it did not prove a relocatable working app. The checkout
fallback must not mask the defect.

**`scripts/build-app.sh` is not install-ready. Do not use `--install` as a
supported installation path.** The mandatory test has no assembly GREEN; failed
signing stops before publication. The native publication tests resolve their
scoped findings but cannot substitute for assembly/relocation/install validation.
No generated-source patch, absolute-path-dependent shipment or weaker signature
was used. No actual install (even fake-HOME `--install`), app/Dock/UI launch,
notification authorization, provider session/help/version or capture entry was
executed by this integration. No user config/startup write, private capture read,
probe worktree operation or dependency change occurred.

## Decisions taken under standing authority

Grouped exhaustively from the task/review-fix records; each row gives the problem,
conservative choice, cost and trigger to revisit. Superseded task sequencing and
self-review limitations are history, not new unresolved review findings.

| Problem / scope | Choice | Cost / risk | Revisit trigger |
| --- | --- | --- | --- |
| Execution authority / stale Draft label / checkpoint history | Use explicitly approved handoff and supplied feature checkout; preserve per-task commits, add separate Host fix and explicitly partial Task 15 commits; no protected edits | No extra checkout isolation; stale design label retained; checkpoint is not completion | Owner clarifies authority or changes approved scope |
| Runtime acquisition/lifetime | Nonthrowing initializer retains Result; fail before spawn, preallocate internal terminal ID, private per-instance zsh/socket storage; concrete shutdown and terminateLater | Recreate Host after acquisition failure; extra private descriptors/async quit turn; no universal reap/crash cleanup | Approved recovery/ownership contract |
| Canonical default socket path too long | Compact UUID hex retains full entropy while saving four separators; overlong custom bases still fail closed; short isolated filesystem fixtures plus default/overlong Host coverage | Ephemeral runtime name spelling changes; explicit fixtures no longer use the long default temp base | Verified external runtime-name consumer or approved layout change |
| Unsafe/replaced filesystem entries | Pinned descriptors/no-follow/identity checks, exclusive 0600 staging and 0700 dirs; refuse rather than chmod/adopt/repair; share Ingress writer | Refusal or private orphan on tampering/abrupt timeout; not hostile same-UID sandbox/ACL/power-loss proof | Approved recovery or wider filesystem requirements |
| Shared launch generator / test registration / port API | One Foundation-only generator, Ingress test target with existing modules; remove unused production supplied-port seam; select loopback port | Public source API change; port selection race; test-only manifest edge | Approved held-port lifecycle or external consumer need |
| Untrusted descriptors/startup/query output | Existing 65,536-byte bounds on settings/base64/JSON/NUL argv, reject unsafe URLs/shell descriptors; query-only 250 ms watchdog; query failures 1 versus status/announce 0; valid port/status ranges | Large launches refused (decoded startup effectively at most 49,152 bytes); consumers discard failed output; not transactional stdout/hard realtime | Approved budget/protocol or verified producer need |
| Codex configuration location/notify | Existing bounded read-only notify reader; reject unreadable notify or nonempty custom CODEX_HOME, preserve nonwaiting chain | Unsupported custom-home/profile mechanisms refuse integration | Verified configuration discovery/preservation contract |
| Shell forms/startup semantics | Plain fallback for invalid hook/install/unsupported flags/multiplexer; quoted expansions/static literals, no eval; source user files at top level, preserve options/typeset/PATH/original child ZDOTDIR, restore early if RCS disabled | Unusual/suppressed forms unmonitored; system-zsh Unicode scalar expansion bug not patched | Verified required form/upstream fix or approved compatibility strategy |
| Kind-only lifetime overlap | Plain background/subshell commands before hook query, no extra args/announcements | Those invocations Not monitored | Owner-approved per-run identity |
| Status authority / callback ordering | Capture-derived complete prompt schema only; weak routes installed before spawn, live/generation checks, ready-peer forward traversal; no guessed snapshot | Unknown variants and switch-without-prompt unbound; sticky lost; callback order is not total cross-source time | Verified named schemas/authoritative recovery and approved contract |
| Bounded terminal handoff/cancellation | 16 messages / 65,536 payload bytes incl. active; accepted FIFO prefix then explicit permanent loss; await one monitor application with cancellation-safe continuation | New terminal after overflow; small internal helper, no OS scheduling bound | Approved resync/lifetime/scheduler contract |
| Help/permission evidence unavailable | User-only help capture; reject every nonempty first prompt; no speculative OpenCode ask override; retain normal capture | No initial prompts; auto-allow permission gap persists | Designated installed help plus captured Config/merge proof |
| Codex approval evidence / terminal capture scope | Opt-in notification flag and bounded private PTY/OSC candidates; normal notify/trust flow preserved, owned handles and independent restoration | No capability promotion; stable terminal size, focus dependence, possible unread tail loss; descendants not all owned | Correlated user approval evidence or demonstrated capture compatibility need |
| Login lookup awaits/cancellation | Fixed-name login-shell resolution, 16 KiB stdout/4096-byte path/5 s; positive/nil 60 s cache and shared flights; reserve unchanged 32 capacity, recheck state; retain replaced owners and shared shutdown join | Noisy/function-only paths refused; environment changes replace cache; any cancelling waiter cancels shared flight and may yield Not found for 60 s; owned children only | Approved lookup/multi-environment/independent-waiter UX |
| Preferences privacy/corruption | Harness-only Codable, ten recents, 65,536-byte JSON; local Darwin descriptor helper avoids Core-to-Ingress edge; caller-supplied safe leaf, exclusive quarantine, failed quarantine blocks overwrite | No prompt round trip; large stores refused, manual recovery; nonthrowing load exposes defaults not diagnostics; non-Darwin save unsupported | Approved persistence/recovery UI or lower-layer sharing |
| Task 15 asset/trust/app wiring | Encoded real 98-byte ICNS with one 16px placeholder; explicit physical checkout/HOME trust anchors, no permission repair; accept only OS temp alias spelling; valid hook + default Preferences intent | No Dock icon acceptance/signature authenticity claim; weak ancestors assumed trusted; saved opt-out not wired | Design icon, approved filesystem trust change and saved-preference integration |
| Exact publication / failed rollback | Native named EXCL/NOFOLLOW_ANY exact rename for build/backup/restore/install; no copy/mv fallback; retain whole stage and print recovery path on failed restore; install no-clobber | Unsupported filesystem/symlink ancestors refused; manual recovery or moving old install aside required; not install acceptance | Owner recovery/approved update policy and passing bundle gate |
| Protected resources/attention contracts | Keep strict signing and fail before publication; retain attention text without fake pulses/text mutation/borrowed since | Bundle BLOCKED; repeated identical attention after read may produce no fresh catalogue event | Owner resource fix and event identity/read semantics |
| Validation fixture boundaries / no independent author assurance | Preserve failed attempts; exact async waits with missing-event mutation, fake HOME/private sink/process-lived intercepted transport, external getenv oracle, deterministic cache clock, weak stream lifetime and paced ingress receipt with queue blocked; test-only compiler/platform/oracle corrections | Synthetic boundary proof, not provider/UI/flood/foreign-UID/ACL acceptance; unchanged deadlines still scheduling-sensitive | Witnessed new failures; controller fresh final tester. Per-task self-review later supplemented by recorded independent review/re-review |

## Needs a decision

1. **Protected resources (finding 3):** design-owner `Strings.swift` resource
   selection fix, or narrow authorization to use standard bundled resources while
   retaining development fallback and strict signing. Then replace the failed
   root-link strategy and rerun mandatory assembly/relocation gates. Closest safe
   alternative now: fail before publication, Task 15 BLOCKED.
2. **Attention identity (finding 6):** protected tracker stores sanitized text only;
   identical subsequent text/bell yields equal status and no fresh catalogue event
   after read. Owner must supply attention revision/time/identity and client/read
   semantics. `since` means agent status change, not attention. Closest safe
   alternative: retain current hint but explicitly leave repeated unread/notification
   guarantees unresolved; no clearing pulses or forced equal catalogues.
3. **Help/permission evidence:** user-produced installed help for all prompt forms,
   actual Codex approval correlation, and joint OpenCode Config/merge semantics
   preserving restrictions. Snapshot recovery/additional prompt schemas also need
   verified evidence. Closest safe alternatives: prompt-free startup, normal
   OpenCode capture, sticky loss and no capability expansion.
4. **Design UI / saved preferences / acceptance:** implement Tasks 10–14/16 within
   owner boundaries, including a saved shell-integration opt-out at Host creation.
   AppPreferences integration must not persist prompts. No actual preferences or
   UI behavior is accepted here. Resolve the blockers, obtain fresh final testing,
   then perform the required **one week of human daily use with issues triaged**.

## User-only evidence commands and privacy

From the repository root, **the user only**, separately; this executor did not
run these entry points:

```sh
python3 scripts/harness-capture/help_evidence.py claude
python3 scripts/harness-capture/help_evidence.py codex
python3 scripts/harness-capture/help_evidence.py opencode
python3 scripts/harness-capture/codex_approvals.py
python3 scripts/harness-capture/opencode.py
```

Use the [full capture-kit README](../../../scripts/harness-capture/README.md#before-running)
and its complete [help](../../../scripts/harness-capture/README.md#first-prompt-help-evidence--three-separate-user-commands),
[Codex approval](../../../scripts/harness-capture/README.md#codex-approval--osc-9-evidence)
and [normal OpenCode](../../../scripts/harness-capture/README.md#opencode--one-command)
checklists and [integrity/cleanup rules](../../../scripts/harness-capture/README.md#files-integrity-and-cleanup).
Use macOS/Python 3.11+, existing login and default config, an interactive terminal
for sessions and curl for OpenCode; only trivial data in the printed throwaway
work directory, never a real repository. Stop at login/upgrade/global-config or
startup-trust gates (only the README's fresh-folder Claude trust exception exists).
Never weaken sandbox/permissions/authentication/binding or inject custom config
to force evidence.

- Help: run separately, send no prompts/responses; wait for each final report.
- Codex approvals: harmless approval request, unfocus at least three seconds then
  approve once; another request, unfocus then reject; Esc during a turn; exit/wait.
  No always/auto-approve or policy changes. Keep terminal size stable.
- OpenCode: trivial prompt; naturally offered permission approve then deny another;
  invalid-model error; Esc; initial session plus **two switches**, at least three
  seconds per observation; exit/wait. Auto-allowed permission means **blocked**,
  not an excuse to invent an override. Lists do not prove selected-session authority.

Raw help/PTY/OSC/notify/SSE/GET/config can contain secrets, prompts, source, account
details, paths, IDs and tokens. **Return only each printed capture directory path
and blocked step/gate names; never paste, commit or upload raw contents.** Private
0700 directories/0600 files are not a same-UID sandbox. Existing notify programs
may run with their usual side effects. Both configuration checksums/names-only
comparisons detect changes, not their author; nothing is auto-restored. Wait for
final checksum/cleanup reports; absent/limited reports are missing evidence, never
success. SIGKILL/power loss can prevent restoration, unread PTY tails may be lost,
and there is no stale-PID cleanup or automatic retry. Review/delete privately when
no longer needed. No raw evidence or machine-specific user path is included here.

## 2026-10-23 中文更新：验收修复交接（不改写以上历史）

详见[执行方验收修复报告](2026-10-23-phase-2-executor-acceptance-fixes.md)。本地提交
`5b147a4`（RC1）、`d24887a`（RC4）、`843b087`（用户批准的 RC3 五秒总启动预算）、
`7eb967a`（仅 Hook 测试计时）和 `d5a088f`（RC2 采集说明）已交付；RC2 尚无新采集，
仍为 **UNKNOWN（待用户补充）**，不是 adapter 已修复。独立最终 Swift 为 482 tests / 49 suites
通过；capture Python 首次环境错误失败保留，纠正外部 HOME/TMPDIR 后 63/63 通过。
历史 RC1/RC3 Hook 超时不豁免；owner 仍须同步 spec §9，人工验收未重跑，既有 replay/combined-click
审查问题仍 OPEN，**Phase 2 未通过验收**。本次仅文档追加，原有 owner 改动与验收报告未动、未暂存。
