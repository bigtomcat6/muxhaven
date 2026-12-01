# Phase 2 round 2 — verification record and owner follow-ups

Date: 2026-10-22. Branch: `feat/ui-shell`. Item 5 is documentation/integration
only: no new production code, tests, public API, design or plan. **Not whole-round
PASS, full attention-sequence continuity, V0.1 readiness or Phase 2 acceptance.**
Independent whole-range review returned **REQUEST CHANGES** for two protected
owner issues. Ordinary validation and signed-packaging PASS do not cancel them.

The [round-1 status](2026-10-22-phase-2-executor-status.md) and all Phase 1 reports
remain unchanged historical records. Phase 1B's user-accepted **G1-R PASS WITH
ACCEPTED RISK** is unchanged and does not accept Phase 2. The old round-1 resource
blocker is resolved at signed-packaging scope; it is not a current owner decision.

## Delivery and attribution

Authority: [handoff section 8](../handoffs/2026-10-21-phase-2-executor-handoff.md#8-round-2-2026-10-22),
then sections 3–6. Baseline owner commit
`f3127a6b1bc6fb701591d9175bf7db500a80c0c6` supplies standard-resource selection
and the protected attention-sequence/seed contract (reported 418 tests / 43 suites).

Concurrent design-owner commit `c4376bf291b9113b8f00b246ffdcb43ab32b1143` adds
status UI, Needs you/read state and Cmd-J (Tasks 10/11 code present). It is **not
executor work**. Owner edits appeared after the controller's initial clean check,
were present when item 1 began, and were preserved unstaged until their owner
committed them. Item 1 repeated final validation on that stable parent; its final
worktree/index was clean. The owner's commit is included in the whole-range review.

| Round-2 item | Executor commit / disposition | Delivered scope | Recorded bare tests / suites |
| --- | --- | --- | --- |
| 1 / Task 15 | `3885b83ed3b9211ab0bab01926bd022360241e3f` | Remove root link; strict signed original/relocated bundle and actual Strings locale checks. **Completed at packaging-test scope**, not installation/app acceptance. | 430 / 45, 97.175 s |
| 2 / sequence | `115b0df8884ffe5aa5aadea0c7778cdb7ef6dbec` | Seed every authorized Router replacement: accepted start and ended-history input reset. Literal 2→2→3 and catalogue regressions. **Full lifetime guarantee BLOCKED** by Core bind/rebind. | 432 / 45, 99.879 s |
| 3 / launch preference | `039dc6eb2e22a7a36877ef36858da75e8e72866a` | Load app-owned saved preference at launch; saved flag plus validated hook controls Host configuration. | 437 / 46, 100.074 s |
| 4 / evidence | **SKIPPED**, no commit | No capture directories supplied; no private search, provider/help/version/capture execution or speculative adapter/capability change. | Not run |
| 5 / integration | This docs-only commit | Record existing independent validation/review, current claims and owner follow-ups; fresh documentation/Git checks only. | No runtime rerun |

Counts include owner tests and are test functions, not inflated parameter cases.
Item 2 focused RED exited 1 (17 tests / 2 suites, 57 issues); unchanged tests then
passed 17 / 2, exit 0. Coverage includes nine harness pairs across active restart,
end/restart and end/input-clear/restart, ignored events/generation preservation,
and actual synthetic catalogue propagation. It does not disguise binding failure.

Item 3 loads `<Application Support>/MuxHaven/preferences.json` using the Host-owned
`PreferencesStore.applicationStore(in:)` helper, without path creation or migration.
Saved false stays off with a valid hook; true/default still requires hook validation.
Existing corruption/quarantine policy is reused. Tests use synthetic temporary
stores/HOME and an actual configured Host, not real user preferences or AppDelegate
runtime. Saved false yields no integration functions/announcements/hook calls;
saved true enables synthetic integration. Final focus 5 / 2 and expanded focus
63 / 5 passed, exit 0. **Task 14 Settings/live-Host changes are not implemented by
this work.** The saved-off launch-wiring blocker is resolved at this tested scope.

Item 1's intended RED was a real signing failure after successful compilation:
`unsealed contents present in the bundle root`. It stopped before the later root
assertions; those were reached in GREEN, not independently shown failing in RED.
The first RED's numeric exit was not captured; its observed exit was nonzero.
No signing/publication gate was bypassed. Actual unmodified owner Strings compiled
into a Foundation-only probe returned English `Home` / `New shell` and Chinese
`首页` / `新建 Shell` using relocated resources. Strict app/helper signatures passed
on original and copied deliverables; standard Resources compared identically with
no root resource bundle/link, including dangling links. No actual app entry ran.

## Validation provenance

**Exact runtime-tested revision:** `039dc6eb2e22a7a36877ef36858da75e8e72866a`.
The already-executed fresh independent tester plaintext return was integrated by
the controller into local `round2-final-validation-report.md` because the tester
lacked `apply_patch`. It is neither a tester-authored persisted report nor an item-5
runtime rerun. Initial/final tester worktree/index were clean with no HEAD drift.
The actual independent read-only review return is separately integrated in
`round2-final-review.md`; it is not runtime UI evidence or this author's review.

| Independent command / check at that revision | Actual exit and result |
| --- | --- |
| `swift build` | 0, PASS |
| `swift build --product MuxHavenMac` | 0, PASS; not launched |
| `swift build --product muxhaven-hook` | 0, PASS |
| Bare `swift test` | 0, PASS; **437 tests / 46 suites, 97.935 s** |
| Focused Router/catalogue/preferences/configured-Host tests | 0, PASS; **22 / 4, 1.367 s** |
| `swift test --filter 'BudgetTests\|BudgetIsolationTests'` (regex alternation, no literal backslash) | 0, PASS; **4 / 2, 3.807 s** |
| Exact Linux source-copy Docker command below | 0, PASS; **61.28 s**, compile/link only; **zero Linux runtime tests** |
| Capture Python unit discovery, synthetic HOME, bytecode disabled | 0, PASS; **63 tests, 1.341 s**; no capture entry/provider execution |
| `python3 scripts/app/test-publication.py`, synthetic HOME | 0, PASS; **7 tests, 0.434 s** |
| Individual `bash -n` on build-app, test-build-app and publication scripts | All 0, PASS |
| `/bin/bash scripts/app/test-build-app.sh`, once, no install | 0, PASS; original/relocated strict signatures, Resources identity, no root link, actual Strings EN/zh probes |
| Release hook `otool -L` / forbidden-framework check | 0, PASS; no AppKit, Metal, CoreText or SwiftTerm |
| Compile retained counterexample against actual current Core objects | **0**, successful compile |
| Execute that counterexample once | **1**, **four failed continuity assertions**; not a known-issue PASS |

```sh
docker run --rm -v "$PWD":/src:ro swift:6.2 sh -c 'mkdir /work && tar -C /src --exclude=./.build --exclude=./.swiftpm -cf - . | tar -C /work -xf - && cd /work && swift build --build-tests -j 2'
```

Isolated canonical fixture footprint: 6,947,392→28,738,112, delta **21,790,720 /
67,108,864 bytes**. This is a fixture child delta, not whole-Host/peak memory.
The separate isolation child measured 21,856,256 with parent pressure 100,663,296;
its deliberately controlled exit 1 was asserted by its passing parent. Filtered
tests are not additional unique tests on top of 437. Expected cleanup refusals,
ingress/OSC limits and connection/budget-child diagnostics remain in green logs.

Tester commands used 600000 ms timeouts, pipefail/full combined tee logs, actual
command and tee exits (all tee exits 0), and inspected full output. All 314 old
workspace artifact hashes (excluding controller progress) were preserved; the
21-entry final validation manifest verified. The controller's first manifest check
used the wrong working directory and reported missing relative paths; the correctly
located check passed 21/21 without changing artifacts. This was a verification
working-directory error, not a runtime failure or a hidden retry. Item 5 also
verified that manifest from its directory, without rerunning runtime commands.

Local evidence is retained in the ignored repository-relative workspace
`.superpowers/sdd/2026-10-21-phase-2-v0-1-preview/`: `round2-progress.md`,
`round2-item1-report.md`, `round2-item2-report.md`, `round2-item3-report.md`, both
independent return integrations, distinct logs, and the retained Core reproduction.
These are local artifacts, **not portable published links**. This report carries
the results and limitations for other checkouts.

## Independent review — two owner blockers

Review scope: **all `f3127a6..039dc6e` commits**, including concurrent owner
`c4376bf`, not merely the executor's last commit. Verdict: **REQUEST CHANGES**.
The reviewer found authorized items 1/2/3 sound, with no other owned material issue;
item 4's skip was correct. Ordinary suite PASS does not confer approval.

1. **Important, known — Core bind/rebind sequence loss.** Protected
   `Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalStatusTracker.swift:52–53`
   reconstructs status without `attentionSequence`, defaulting to 0. The actual
   current Core compiled successfully; its independent executable exited 1 with
   four assertions: first bind after a seeded 2 and different-session rebind each
   produced **2→0→1**, expected **2→2→3** after the next identical hint. This is
   concrete, not merely theoretical: Router forwards accepted bind signals and
   `OpenCodeAdapter.swift:55–64` emits binds for accepted complete user-prompt events.
   Same-session early return does not test this case. The original repeated-text
   identity contract is now added and Router reset seeds work, but binding still
   blocks the full terminal-lifetime guarantee. **Core owner must preserve the
   count through genuine bind/rebind and add regressions.** No test waiver, fake
   hint/text, clearing pulse or borrowed `since` workaround is acceptable.
2. **Important, NEW — concurrent-owner ended-unread filtering.** Protected
   `Packages/MuxHavenCore/Sources/MuxHavenCore/NeedsYou.swift:45–46` returns nil for
   every ended activity. Legitimate harness/terminal end retains status, yet unread
   completed/failed/attention can disappear from Needs you, Home counts/priority and
   Cmd-J before being read, including a coalesced first observation already ended.
   This is **static review, not runtime UI reproduction**. **Owner must correct
   read semantics**, restrict ended filtering to unactionable waiting, retain unread
   completion/failure/hints until read or approved history reset, and test both the
   ordinary end transition and first-seen-ended case. No executor edit authorized.

## Decisions taken under standing authority

Grouped round-2 rulings, including retained failed attempts; no new design decision
or scope expansion is made by this documentation operation.

| Problem | Conservative choice | Cost / risk | Revisit trigger |
| --- | --- | --- | --- |
| Explicit shared checkout and concurrent owner changes | Use requested feature checkout; preserve unstaged owner edits until `c4376bf`, then repeat validation on the stable parent; stage only owned files | No new isolation; repeated final checks and owner attribution required | HEAD drift or overlapping owned-file edits |
| No designated capture directories | Skip item 4 explicitly, no empty commit, search or capability promotion | No new prompt/approval/permission evidence | User supplies designated captures |
| Signing RED stops before later structural assertions | Retain actual signing failure and reach later assertions in GREEN; never bypass signing/publication | No isolated root-assertion RED | Approved safe assembly test seam |
| Resource proof without forbidden app/UI launch | Compile actual protected Strings in a Foundation-only probe; verify strict signed original/copy and identical Resources | Not actual app entry, checkout-hidden runtime, installed/Dock/notification acceptance; absolute origin marker remains | Approved user-run manual acceptance |
| Router ownership cannot fix protected binding reducer | Seed both authorized resets; retain failing actual-Core proof and escalate exact bind/rebind failure | Full terminal-lifetime guarantee remains blocked | Core owner fix and literal 2→2→3 regressions |
| Saved preference launch path without real preferences/UI operations | Host-owned explicit Application Support helper and testable configuration; thin AppDelegate wiring, synthetic stores and configured-Host proof | No live Settings/Task 14 or whole-app restart proof; future UI must reuse shared path | Owner Settings integration/user acceptance or changed persistence ownership |
| Missing APIs and initially mistaken empty-variable fixture expectations | Distinguish compile RED from behavioral RED; retain failed attempted GREEN/diagnostic, correct fixture literals and repeat old-expression behavioral RED before GREEN | Item 3 retains five nonzero invocations, not waived failures | Fixture environment contract changes |
| New protected NeedsYou review finding | Record static finding and request owner read-semantics fix/regressions; do not edit protected files | Source approval remains blocked despite sound executor items | Owner fix of ended and first-seen-ended cases |
| Validation provenance and final integration | Use attributed actual independent returns, distinguish manifest working-directory error, make one English docs commit; fresh docs/Git checks, no runtime rerun | Runtime evidence stays at exact `039dc6e`, never claimed fresh after the docs commit | Controller final unchanged-source check; runtime rerun if source changes |

## Needs a decision and acceptance limits

- **Two owner fixes above:** protected Core bind/rebind and concurrent-owner
  NeedsYou read semantics/regressions. They prevent approval, not documentation.
  Do not reopen the resolved standard-resource/signing gate.
- **User evidence:** installed help for all first-prompt forms, correlated Codex
  approval, and joint OpenCode captured Config/installed-compatible merge semantics
  preserving restrictions; authoritative selected-session/snapshot recovery and
  additional prompt schemas remain unverified. Prompt-free launch, normal capture,
  sticky monitoring loss and unchanged capability subsets are the safe alternatives.
- **Design UI/manual acceptance:** Tasks 10/11 code is present but not approved;
  Tasks 12–14/16 remain undelivered by the executor. Launch/workspace/settings,
  notifications/Dock and actual preference/app behavior need owner work and user
  acceptance, including **one week of human daily use with issues triaged**.

No actual app entry, UI/Dock/notifications, authorization, installation/`--install`
or checkout-hidden whole-app runtime was tested. No real provider/help/version/
capture entry, actual user configuration/startup/preferences operation, new
worktree/probe, dependency change, subagent, push or PR was performed by item 5.
Signed packaging is not notarization or installed-app acceptance; **do not use
`--install` as an accepted installation path**. Linux proof is compile/link only.

## User-only evidence commands and privacy

Carry forward these exact five commands from round 1, **user only**, separately
from the repository root. Item 5 did not run them:

```sh
python3 scripts/harness-capture/help_evidence.py claude
python3 scripts/harness-capture/help_evidence.py codex
python3 scripts/harness-capture/help_evidence.py opencode
python3 scripts/harness-capture/codex_approvals.py
python3 scripts/harness-capture/opencode.py
```

Read the [full capture-kit README](../../../scripts/harness-capture/README.md#before-running),
including [help](../../../scripts/harness-capture/README.md#first-prompt-help-evidence--three-separate-user-commands),
[Codex approval](../../../scripts/harness-capture/README.md#codex-approval--osc-9-evidence),
[normal OpenCode](../../../scripts/harness-capture/README.md#opencode--one-command)
and [integrity/cleanup](../../../scripts/harness-capture/README.md#files-integrity-and-cleanup).
Use macOS/Python 3.11+, existing login/default config, interactive terminal for
sessions and curl for OpenCode; only trivial data in the printed fresh throwaway
`work/`, never a real repository. Stop at login/upgrade/global-config/startup-trust
gates; only the README's manually accepted fresh-folder Claude trust exception
exists. No extra overrides, auto-allow/always-approve, policy/sandbox/auth/binding
weakening or forced permission evidence. Custom config locations remain refused.

- Help: run separately, send no prompts/responses and wait for final reports.
- Codex: harmless pending approval, unfocus at least three seconds, approve once;
  another request, unfocus then reject; Esc during a turn; exit and wait. Keep
  terminal size stable. Missing notification is not approval/completion proof.
- OpenCode: trivial prompt, naturally offered permission approve/deny, invalid-model
  error, Esc, initial session plus two switches, at least three seconds per
  observation; exit and wait. Auto-allowed permission means **blocked**, not grounds
  to change configuration. Lists do not establish selected-session authority.

**Return only printed capture directory paths and blocked step/gate names. Never
paste, commit or upload raw help/PTY/OSC/notify/SSE/GET/config contents**, prompts,
source, IDs, paths, accounts or tokens. Private 0700 directories/0600 files are not
a same-UID sandbox. Existing notify programs may run with their usual side effects.
Checksum/names-only reports detect changes, not authors; nothing is auto-restored.
Wait for final integrity/cleanup reports; absent/limited reports mean missing
evidence, not success. SIGKILL/power loss can prevent restoration, unread tails may
be lost, and there is no stale-PID cleanup/automatic retry. Review/delete privately
when no longer needed. No raw capture or machine-specific user path is published.

## Documentation integration boundary

Only README current claims and this new report are tracked item-5 changes. Phase 1
and round-1 reports, specs/plans/handoff, contracts, UI/AppDelegate, HostClient,
source and tests are preserved. Fresh link/anchor, privacy, whitespace, revision,
scope and historical-preservation checks plus precommit/staged Git review are
recorded in local `round2-item5-report.md` and distinct item-5 logs. Runtime results
above belong to `039dc6e`, not the later docs commit; the controller owns final
unchanged-source checks after that commit. No whole-sequence PASS is asserted.
