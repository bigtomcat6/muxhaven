# Phase 2 — capture evidence and bounded Host first-prompt support

## Authority and provenance

2026-10-22 follow-up to approved handoff §8 item 4, plan Tasks 7/8 and spec
§4.2. Implementation parent: `5983e894933841a84284c1602111206bdd3fddde`.
The user supplied five private captures; a separately authorized read-only agent
derived a sanitized structural report. This implementer read that report in full,
not the raw captures. Evidence is attributed, not independently recaptured or
authenticated here. No private paths, identities, transcripts, accounts, tokens,
configuration values or raw artifacts are included. All test data is synthetic.
Historical surfaces-report sections are preserved verbatim.

## Installed-help grammar and Host behavior

| Harness | Documented interactive default | Host prompt suffix after unchanged adapter extras |
| --- | --- | --- |
| Claude Code | One optional positional prompt | `[PROMPT]` |
| Codex | No-subcommand interactive default, one optional positional prompt | `[PROMPT]` |
| OpenCode | Default TUI command; project positional is not a prompt | `["--prompt", PROMPT]` |

No print/headless/run/exec/review/profile form is used. All three help captures
report EOF, exit 0, matching byte counts and no cleanup failure. They do **not**
document a standalone end-of-options marker or prove combined adapter-argument
runtime compatibility. No such marker is inserted.

The Host preserves the original prompt's UTF-8 bytes, including Unicode, quotes,
metacharacters, whitespace and newlines, as one argv value. Nil and empty retain
their prior no-prompt meaning; nonempty whitespace is not trimmed away. A trimmed
copy is used only to reject a leading `-` and exact positional command ambiguity.
OpenCode accepts command-looking words as explicit `--prompt` values, but still
rejects leading hyphens conservatively. No prompt is interpolated into shell
source, evaluated or sourced.

Public command/alias names from installed help, plus conservative `help`:

- Claude: `agents attach auth auto-mode doctor gateway import install logs mcp
  plugin plugins purge respawn rm setup-token stop kill ultrareview update upgrade
  help`.
- Codex: `agents exec e review login logout mcp plugin app-server remote-control
  app completion update doctor sandbox debug apply a resume queue archive delete
  migrate-rollouts unarchive fork cloud exec-server features help`.

An internal startup builder checks NUL, NUL-delimited argv bytes, JSON bytes and
base64 bytes **before login-shell lookup, per-terminal files, records or spawn**.
The existing **65,536-byte** transport cap is not raised. Both paths share it.
The zsh path uses the existing cleared, one-shot startup variable/argv decoder,
then returns to the shell; child shells do not repeat it. The direct path appends
the suffix to the adapter argv and retains its normal lifetime. Claude settings,
read-only Codex notify chaining, notification flag, OpenCode loopback arguments,
five-second lookup/cache and cancellation/resource-ending behavior are unchanged.

**UI is not enabled:** the design-owned `firstPromptSupported` remains false.
Owner wiring can use this documented Host support later. No UI, locator runtime
help inspection, public protocol, Core/notification contract or dependency changes.

## Conservative evidence boundaries

- **Codex:** zero OSC 9 candidates/prefixes observed; four notify records were
  completion-shaped with four distinct thread/turn pairs. No approval correlation
  or focus-dwell proof. Capabilities stay completion-only; absence does not prove
  approval signaling impossible.
- **OpenCode:** event/global/alternate streams contained 656/803/55 JSON frames;
  no malformed JSON was reported. One legacy permission ask and one matching reject
  were observed, duplicated by the global wrapper, not a second decision. Existing
  synthetic reject coverage already maps this to **inputProvided only**, not
  cancellation, failure or completion. No adapter/capability expansion is needed.
- User updates: 21 records, six message identities, one session; the current parser
  accepts five updates for five distinct messages. Fourteen include an empty-diffs
  summary; two omit model variant. Newly seen shapes do not authorize broader
  binding/normalization, question V2 or reconnect handling.
- Completed assistant updates: six accepted records for three semantic identities,
  two each, six distinct envelope IDs, unchanged completion values. No intervening
  user-message update was observed inside each pair; OS input and notification
  posting are unproven. Replay review remains separate; this change fixes none of it.
- Five read-only GET candidates: 1,089 frames, 1,082 HTTP 200, seven unavailable
  statuses, three byte-truncated frames and four other request failures. Empty
  maps/active arrays or busy entries prove no outcome, TUI selection or recovery.
- Config permission schema exists (`ask`/`allow`/`deny`, scalar/rule objects,
  agent/mode fields), but inline override/merge precedence was not demonstrated.
  No permission override is added.
- Configuration before/after saved hashes/sizes and empty key-change lists agree
  for two monitored files. This is not transient-change/whole-system immutability
  proof. Collector EOF/exit/cleanup is not provider success. Poll budgets/truncation
  bound coverage; no 401/403 is not an authentication guarantee. Private-mode
  markers do not authenticate provenance or isolate same-UID access.
- Unfilled manual approval/focus/Esc/two-session-switch and blocked-step results
  remain **UNKNOWN**, not PASS. No real provider, help/version/capture entry, app,
  UI, install, account, quota or user-configuration operation was run here.

## Decisions taken under standing authority

| Problem | Choice | Cost / risk | Revisit trigger |
| --- | --- | --- | --- |
| No verified end-of-options or positional-command precedence | Reject leading-hyphen and exact trimmed documented positional commands plus `help`; no guessed `--` | Some legitimate prompts must be rephrased | Verified installed parser/escaping evidence |
| Shared startup transport is bounded | Apply existing NUL/JSON/base64 65,536-byte checks to both paths before lookup | Direct launches cannot use a larger prompt just because they bypass zsh | Owner-approved transport change, not a raised cap here |
| Help grammar is stronger than runtime evidence | Implement only argv support with controlled fakes; leave UI hidden and capabilities unchanged | Real-provider adapter-combination behavior remains unverified | User-authorized runtime evidence and owner UI wiring |

## Validation and remaining work

| Author-run check | Result | Local log |
| --- | --- | --- |
| Initial test compilation | Exit 1: Swift type-checking limit in a test expression; split expression before behavioral RED | `capture-item4-red.log` |
| Valid-prompt RED against original blanket guard | Exit 1: one test, nine harness/path cases, nine blanket-unverified errors; nil/empty controls had passed first | `capture-item4-red-behavior.log` |
| Safety-message RED | Exit 1: one test, six cases, 156 expected diagnostic distinctions absent from blanket rejection | `capture-item4-red-safety.log` |
| Initial prompt GREEN | Exit 0: two tests / one suite, all 15 parameter cases, 6.151 s | `capture-item4-green-prompts.log` |
| `swift build` | Exit 0, 0.40 s | `capture-item4-build.log` |
| Bare `swift test` | **Exit 1: 457 tests / 49 suites, one failure**, 117.048 s; new prompt tests and all other tests passed | `capture-item4-swift-test.log` |
| Focused launch/adapters suite | Exit 0: **141 tests / 10 suites**, 108.590 s; includes the unchanged locator test that failed in the bare run | `capture-item4-focused.log` |
| Exact required Linux read-only Docker source-copy `swift build --build-tests -j 2` | Exit 0, 209.03 s build timer; compile/link only, **zero Linux runtime tests** | `capture-item4-linux.log` |
| Unicode option-prefix RED → GREEN | Hyphen plus combining mark was accepted: six cases, 24 issues, exit 1; scalar-prefix fix: one test / six cases PASS, exit 0, 0.148 s | `capture-item4-unicode-dash-red.log`, `capture-item4-unicode-dash-green.log` |
| Final `swift build`, after scalar-prefix fix | Exit 0, 0.51 s | `capture-item4-build-final.log` |
| Final bare `swift test`, after scalar-prefix fix | **Exit 1: 457 tests / 49 suites, same one locator failure**, 116.487 s; prompt tests pass | `capture-item4-swift-test-final.log` |
| Final focused launch/adapters suite | Exit 0: **141 tests / 10 suites**, 105.175 s | `capture-item4-focused-final.log` |
| Final exact required Linux Docker check | Exit 0, 149.95 s build timer; compile/link only, **zero Linux runtime tests** | `capture-item4-linux-final.log` |

Self-review found that Swift's grapheme-based `hasPrefix("-")` misses an ASCII
hyphen followed by a combining mark. A synthetic whitespace/hyphen/combining-mark
case reproduced actual acceptance, lookup and allocation on all six paths before
the fix. Checking the first Unicode scalar now rejects that input before effects.
The final required checks reran because production code changed, not to retry
unchanged code until green. Both earlier and final full-suite failures are retained.

The bare-suite failure is
`HarnessLocatorTests.cancellationAndOversizedOutputAreBounded`: the owned fixture's
PID file was absent when `expectReaped` read it. The unchanged test cancels after a
fixed 100 ms sleep, without waiting for the fake shell to publish its PID. The
unchanged resolver may be cancelled before fixture publication; that is consistent
with the failure, not a conclusive scheduler trace. Both locator source and tests
are untouched. Both separately required focused runs passed, but **do not turn
either failed bare run into PASS**. No unchanged-code retry, skip, waiver or
unrelated locator fix was made. **Whole-suite validation remains blocked** by this
repeated failure. Minimum escalation: controller investigation of the unchanged
locator cancellation fixture and authorization for any separate test/source fix
before a green whole-suite claim. Independent final review is still pending.

Final prompt coverage includes all three harnesses through integrated zsh,
integration-disabled zsh and non-zsh direct launch: **54 owned fake launches**,
UTF-8 byte equality (including decomposed Unicode), multiline/metacharacters,
nil/empty/whitespace semantics, one-shot/nested-shell behavior, no injection,
unchanged extras/settings/read-only notify/loopback monitoring and natural ending.
Each form accepts an ASCII prompt exactly at the base64 cap and rejects one byte
above it. The six rejection parameter cases exercise **168 synthetic invalid
inputs**, checking no lookup, harness run, record or per-terminal files. Existing
lookup-cache/cancellation, launch-failure, prompt-free, lifetime and resource-ending
tests remain in place. Existing OpenCode synthetic reject mapping already tests
inputProvided, so no new fixture or adapter change was needed. Final build/test/
Linux logs contain no compiler warnings/errors (the retained initial test compile
failure is separate).

Local `capture-item4-report.md`, `capture-progress.md` and distinct `capture-item4-*`
logs retain failed attempts and RED/GREEN evidence without overwriting older logs.
This is an author-run bounded follow-up, not independent final review or Phase 2
acceptance. Existing separate review findings at the parent concern all-adapter
outcome replay and combined-notification click selection; neither is resolved here.

**Needs a decision:** no new argv-design decision; separate controller handling
of the repeated locator full-suite failure is needed for validation. UI enablement,
identity-safe replay fixes and notification-click selection remain owner/separate
review work; real-provider/manual acceptance and blocked steps remain unverified.

## Final closeout at `292b068` — separate evidence, not Phase 2 acceptance

The preceding validation section is **implementation-stage history**. Its two
failed bare runs (457 tests / 49 suites each) remain failures, preserved verbatim.
Prompt implementation `eee1500` was followed by the separately authorized,
**test-only** fixture-readiness fix `292b068`; at this snapshot the bare-suite
validation blocker is resolved, not waived or retried unchanged until green.

The fixture's 100 ms sleep was not a PID-publication barrier. A controlled RED
reproduced missing publication despite successful owned-child reaping; it did not
demonstrate a production leak or reconstruct either historical scheduling trace.
The fix waits, with a bounded deadline, for actual owned-child readiness after
completed PID publication, then measures strict **< 2 s post-cancel** completion.
Strict `ECHILD`, the production five-second cap and independent oversized-output
coverage remain unchanged; deterministic pre-start cancellation coverage was added. **No production locator change**.

### Independent review and final validation

Local evidence is under `.superpowers/sdd/2026-10-21-phase-2-v0-1-preview/`:
`capture-final-review.md`, `capture-final-validation-report.md` and
`capture-locator-fix-report.md`. The review/validation documents integrate actual
controller-received returns, not reviewer-/tester-authored artifacts or this
author's own review. The independent reviewer read `5983e89..292b068` source:
**statically spec-compliant, no material finding in this delta only**. The reviewer
ran no tests; this is not whole-Phase-2 acceptance.

The independent tester ran these at `292b068`; this author read the actual final logs but reran no tests/builds. All rows below exited **0**.
Log names use the prefix `capture-final-validation-` plus the listed suffix.

| Independent check | Actual result | Log suffix |
| --- | --- | --- |
| Focused locator / first-prompt tests | 14 tests / 2 suites | `smallest.log` |
| `swift build` | PASS | `build.log` |
| Bare `swift test` | 458 tests / 49 suites, 111.596 s | `swift-test.log` |
| Both products: MuxHavenMac and muxhaven-hook | Built, not launched as apps | `mac-product.log`, `hook-product.log` |
| Isolated BudgetTests | 1 test / 1 suite; 21,692,416 < 67,108,864 bytes | `budget.log` |
| Exact approved read-only source-copy Linux Docker command | Compile/link PASS; zero Linux runtime tests | `linux.log` (exact invocation retained) |
| Fake-HOME capture Python unit tests | 63 tests PASS | `capture-python.log` |
| Fake-HOME native publication Python tests | 7 tests PASS | `publication.log` |
| Mandatory signed-bundle check | Strict original/relocated signatures and Resources; actual Strings EN/zh; hook isolation and safety refusals; no install/app entry | `bundle.log` |

### Separate OPEN P2 findings — unchanged since `5983e89`

Outcome identity is discarded by the adapters and the Router has no outcome
deduplication. After input marks a completion stale, the same completion can
become new: changed `since`, fresh unread / Needs You, an attention transition and
a new pending-notification UUID. All five current actual-source offline probe scenarios follow; these are **not OS notification posts**.

| Current probe | Checks / failures | Exit | Final-validation log suffix |
| --- | --- | --- | --- |
| Codex identical replay after input | 28 / 5 | **1 — FAIL** | `probe-codex-replay.log` |
| Claude identical replay after input | 28 / 5 | **1 — FAIL** | `probe-claude-replay.log` |
| OpenCode identical replay after input | 28 / 5 | **1 — FAIL** | `probe-opencode-replay.log` |
| Codex distinct-turn control | 27 / 0 | 0 | `probe-codex-distinct.log` |
| Same-state resynchronized control | 28 / 0 | 0 | `probe-same-state-resynchronized.log` |

These failures are not PASS and are not swept away by the green 458-test suite.
The second P2 finding is static-only: a combined notification carrying multiple
session IDs uses the global next-needing-you candidate, potentially outside those
IDs. No UI click was exercised. Actual sanitized OpenCode capture evidence has
six completed updates for three semantic identities, with different envelope IDs
and no intervening SSE user-message update in each pair: semantic duplicates are
observed, but OS input and an actual false notification are **not proved**.

### Decisions taken under standing authority — additional closeout row

| Problem | Conservative choice | Cost / risk | Revisit trigger |
| --- | --- | --- | --- |
| Fixed sleep did not prove fixture PID readiness | Bounded real-child readiness barrier; retain strict cancellation/reap checks and pre-start coverage | Test-only synchronization; excessive starvation can explicitly fail setup | Failure after readiness or failed ECHILD needs investigation; establish real readiness, not a raised limit |

**Needs a decision:** owner UI enablement and separately authorized, identity-safe
replay / combined-click fixes; protected contract/UI files remain owner-controlled.
UI `firstPromptSupported` is still false; capabilities and caps are unchanged.
No permission override, snapshot recovery, selection or real-provider/manual
acceptance proof is added; those acceptance results remain **UNKNOWN**. Five captures are already supplied; no new capture commands or rerun request is needed.
This pass only appends documentation: no tests/builds/providers/app/capture entry,
raw-capture/config/startup/probe-worktree operations or ignored-file edits. The
unrelated owner plan remains unstaged and untouched; no whole-worktree-clean claim.
Controller final documentation review and local commit remain controller steps under explicit handoff authority; this pass stages, commits and pushes nothing.
