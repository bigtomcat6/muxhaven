# OpenCode v2.1.4 compatibility acceptance

Date: 2026-10-27 (Australia/Sydney).

Status: implementation candidate. Native **2.1.4 acceptance remains open** because
no such binary is installed locally. The user selected installed **1.19.4** for
native v1 regression testing in place of requiring a separate 1.19.3 binary.
No supported-version claim extends to other 2.x releases.

## Scope and source boundary

- [Design](../specs/2026-10-27-opencode-v2-compatibility-design.md)
- [Implementation plan](../plans/2026-10-27-opencode-v2-compatibility.md)
- [Disposable acceptance runbook](../../../scripts/opencode-bridge/README.md)
- Upstream target: `v2.1.4`, commit `68bc26b7da1990ce10ffecfbc1e09eb13aa5d824`.
- Candidate branch: `feat/opencode-v2-compatibility`.
- Local dependency snapshot: `29b30dbedf1e9779c3343c48212a3a0b55e63a48`, based on
  `f2619895b8fa3b5880d1eba7071eb59cee8a160f` plus the concurrently developed legacy
  recovery baseline. That snapshot preserves another checkout's work; it is **not**
  evidence for the separate legacy changes. Before PR creation, the feature branch
  was integrated with reviewed main `67d52acc4e1e87793ab019440e3e707d2ffaabb7`
  (including legacy recovery PR #44). Its localized older-Host guidance and the
  other main fixes were preserved. Fresh integration verification is recorded below.
- Implementation commits begin at `7b04fca`. Pre-integration tested implementation:
  `00822d67ebf74c70b4b9c3e56240eafca3de299a`. Subsequent evidence-only changes do not
  alter the tested source. The packaged provenance receipt records that commit
  with `dirty: false`.

The original checkout/index was preserved. Implementation and packaging use a
separate managed worktree. No personal App, background Host, terminal, shell
startup file, global harness configuration or installed OpenCode executable was
updated or replaced. Existing invocations retain their old functions/plugins;
rebuilding a GUI does not update their Host. The existing explicit Host update
flow remains outside this task.

## Implemented behavior

The version probe invokes the resolved native executable directly with bounded
output/time, cancellation and owned-process cleanup. Normal v1 versions retain the
legacy overlay/port/SSE path. Exactly 2.1.4 uses a private standalone CLI TUI plugin,
revision-2 bridge reports, fresh native SDK snapshots and an upstream freshness
lease. Unknown runtimes cannot acquire verified managed status.

V2 CLI configuration preserves the effective plugin array, options, relative-path
bases and unrelated inline fields. A pending native first-run migration of legacy
TUI plugins is refused with localized initialization guidance; MuxHaven does not
write or imitate that global migration. The plugin directory is 0700, contains
only 0600 `tui.js`, and has identity-pinned partial cleanup. A separate 0600 identity
receipt preserves the probed executable through the final direct/zsh exec boundary.
V2's PID check prevents a descendant tool from reusing its parent's status bridge.

Fresh v2 ancestry, recursive paginated children, active state, permissions and
forms are read through public native SDK APIs. Memoized UI caches cannot prove
completeness. Subscription precedes reads; bounded deltas, selection epochs,
durable sequence cursors and stable event IDs protect reconciliation and replay.
Local bridge heartbeats cannot renew upstream freshness. Gaps/disconnects lose
authority and clear observed completion candidates. Only an attributed observed
root start/conclusion pair records a result; child blockers still govern current
activity independently of the previous root result.

Host wire version remains 1. Optional launch capability 2 gates new managed
OpenCode create/recover requests through older Hosts, preserving existing attach,
input, resize, detach and other launches. Status implementation revision is 3.
Recovery reads exact identity-only `session_v2` rows without message reads,
migration or creation. A leftover v1 row cannot prove a v2 identity. Runtime
transition needs explicit confirmation and revalidation; downgrade is refused.
Every managed v2 resume is checked before PTY allocation. Direct resume startup
and shared effective environment construction preserve the validated database,
including an explicitly absent saved override.

## Automated verification before main integration

| Check | Final result |
| --- | --- |
| `swift test --no-parallel` | PASS: 782 tests (123 + 31 + 1 + 509 + 118), zero issues |
| `swift build` | PASS |
| `swift build --product MuxHavenMac` | PASS |
| `node --test scripts/opencode-bridge/bridge.test.mjs` | PASS: 34/34 with default process isolation |
| `python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v` | PASS: 12/12 |
| `python3 -m unittest discover -s scripts/release/tests -v` | PASS: 109/109 |
| `python3 -B scripts/app/test-runtime-provenance.py` | PASS: 1/1 |
| `bash scripts/app/test-build-app.sh` | PASS |
| `git diff --check` | PASS at verification checkpoint; repeated for final docs |

The first default Swift run failed on old executable fakes without --version and
timing assertions while concurrent native acceptance was loading. The fakes were
corrected; the final full run used serial execution alone. Deadlines and production
limits were preserved. Earlier Node runner stalls were fixture peer-cleanup issues;
the final required default command passes. No focused result substitutes for the
final full run. Subsequent CLI-migration and review fixes added two Host and two
Ingress regressions to the earlier 778-test full-suite result. Acceptance tooling
was subsequently updated and verified at `24fef32`; the Swift/embedded bridge
source and packaged products are unchanged from `00822d6`.

Packaging used the isolated worktree's unloaded output. Checks covered standard
layout, relocated signatures/resources, en/zh-Hans owner Strings resolution, icon,
metadata, helper framework isolation, short PATH, and running-bundle/overwrite
refusals. The local package uses ad-hoc signing; it was not installed or launched
as a GUI. Its independent Host is tested separately below.

Native-shaped SDK fixtures execute the production embedded script through a real
Unix socket. Coverage includes delayed native active state, unloaded/paginated
children, stale memoized request caches, A/B/A, independent same-session bridges,
request tombstones, gaps/replay exhaustion, explicit outcomes, upstream loss and
PID attribution. These are automated contract tests, not actual v2 evidence.

## Native acceptance

Only the installed native 1.19.4 binary is authorized/available. Native runs use
fresh private HOME/XDG/project/tmp paths, a random disposable Host namespace,
throwaway databases and loopback fixtures without inherited provider credentials.
The seed server is stopped before TUI startup. Synthetic prompts are submitted
through a disposable TUI-only native SDK driver after a live idle binding to the
seeded root. A private per-terminal/session gate controls submission. No keystrokes,
dialog answers, permission decisions or service credential discovery are automated.
Generated v1/v2 drivers have controlled Node/fake-SDK coverage, including the gate,
version-specific prompt schema and v1 open-dialog refusal.
Cleanup includes retained failed-create rows only in the run's own catalogue and
retained owned child-process handles. Raw logs and machine-specific paths remain
private and are excluded from Git.

| Native 1.19.4 check | Product | Result / private run ID |
| --- | --- | --- |
| Two real TUI selection bindings, initial idle without completion, private artifact modes, owned cleanup | Debug Host | PASS / `mh-live-9kdbugw9` |
| Bound native SDK prompt, loopback fixture-model requests and attributed explicit completed result, owned cleanup | Debug Host | PASS / `mh-live-97fes5ep` |
| Two real TUI selection bindings and private artifact/cleanup checks | Packaged Host | PASS / `mh-live-9nz3iz_9` |
| Bound native SDK prompt and attributed explicit completed result, owned cleanup | Packaged Host | PASS / `mh-live-qdfykq1c` |

The packaged Host reported version `0.1.0`, build `1`, status revision `3`, launch
capability `2`, source revision `00822d67ebf74c70b4b9c3e56240eafca3de299a` and
`sourceDirty: false`. Debug identity is development/unknown; its file hash below
identifies the exact tested product. The personal Host PID observed before and
after testing remained the same and was never sent a control/termination request.

| File | SHA-256 |
| --- | --- |
| Native OpenCode 1.19.4 | `417af53923f3d529759ab85ce3e8dd09116f742efcd332de591d2da6ebae696b` |
| Debug candidate Host | `d43ec01783120c7a8462013ff629b52eb4ff6572a9800c2aff4216529b2bb5ca` |
| Packaged candidate Host | `d45f220389ffd304e4204f61c5613c15cd6fe2e7bf4c14114df47eb6230f165b` |
| Packaged candidate hook | `00064b1813af36ff4cb5f0093b09d9cfe92ca1ea7d3e5caa580ad2211b8e97c3` |

Earlier synthetic startup attempts failed: first, resumeSessionID plus firstPrompt
violated the production launch contract; after using a new session, v1.19.4 emitted
the user message while the TUI route was still home. A private observer recorded
only structural metadata and confirmed that timing. The conservative bridge did
not attribute that prompt or infer completion from later idle/history. The final
bound SDK driver resolves the acceptance timing without changing v1 production
rules. Both failed attempts and cleanup results remain retained privately. The
startup-firstPrompt case itself remains outside accepted behavior; its GUI field
continues to be hidden.

Native 2.1.4 is **BLOCKED: binary unavailable**, not passed by substituting a fixture
or another version. No binary was installed or upgraded. Manual A/B/A and the full
GUI/provider matrix below are not covered by these loader/synthetic runs.

## Review and limits

One fresh final branch review found five material issues: cache completeness,
recovery environment mismatch, managed-create resume validation, post-probe file
identity, and invalid synthetic startup/cleanup. All received regression tests;
the tests failed before their corresponding fixes and focused reruns passed.
The fix pass retained existing deadlines and was followed by integrated checks.
No second review was requested.

Unperformed acceptance remains open:

- Native 2.1.4 loader, standalone service, exact recovery and synthetic-model turns.
- Real-provider v2 forms, permissions, retries, child activity, reloads, stream loss
  and A/B/A selection; same-session/two-config behavior has automated coverage only.
- Physical keyboard/Chinese IME, focus, scrollback/theme, resize, notifications and
  full native GUI detach/reconnect/recovery interaction. Unit/AppKit tests do not
  establish physical acceptance.
- Developer ID signing, notarization, installation, running-Host replacement,
  publication and release acceptance.

This candidate can be reviewed without changing active user terminals. It is not
a claim of completed native v2 or release acceptance.

## PR integration verification

Before squash merge, the feature branch integrated reviewed main
`67d52acc4e1e87793ab019440e3e707d2ffaabb7` (legacy recovery #44, workspace launch #43
and IME diagnostics #42). Integration source commit:
`8bcc3e62b4f924ac091a82b2b5da6941ce6f9135`. The older-Host localized guidance and
its test remain alongside v2 error handling. The IME and workspace source files
match that main baseline.

Fresh verification on the integrated tree:

- Full `swift test --no-parallel`: **788 passed**, zero issues
  (129 + 31 + 1 + 509 + 118 across all five test runs).
- Default Node bridge runner: **34/34**; offline smoke-tool tests: **12/12**;
  release tooling: **109/109**; runtime provenance: **1/1**.
- `swift build`, `swift build --product MuxHavenMac`,
  `bash scripts/app/test-build-app.sh`, and `git diff --check`: **PASS**.
- Packaged Host native v1.19.4 selection: **PASS**, private run
  `mh-live-zfxb4kr9`. Independent TUI bindings, initial idle without completion,
  private artifact modes and owned cleanup were established.
- Packaged Host native v1.19.4 bound SDK synthetic turn: **PASS**, private run
  `mh-live-_6894pb9`. An attributed explicit completion and fixture request were
  observed; owned processes and terminals were cleaned.

The package reports source `8bcc3e62b4f924ac091a82b2b5da6941ce6f9135`,
`sourceDirty: false`, status revision 3 and launch capability 2. Its Host hash is
unchanged from the packaged Host fingerprint above. Subsequent evidence-only
commits do not alter this tested product source. Native 2.1.4 remains blocked by
binary availability; GUI/IME and release acceptance remain open. Neither main
integration nor squash merge installs a product or updates a running user Host.
