# Claude Code idle asyncRewake verification

Date: 2026-12-01

Status: **NO-GO. Idle Claude delivery remains disabled.** The 2.1.332
findings below are preserved as historical. The independent 2.1.333
Host-controlled follow-up is decisive: a pre-commit `/clear` cancel works, but
once the Host grants the final Stop-hook commit, a suspended helper can resume,
exit 2 and wake the new cleared session even after a post-commit cancel frame
and write-side shutdown. Host-minted token correlation passes only in the
fixture and does not remove that boundary. This report adds no product version
gate, hook registration or runtime behavior.

## 2.1.333 Host-controlled follow-up (decisive NO-GO)

### Scope and provenance

- Real Claude Code **2.1.333** from the pinned local artifact (reports 2.1.333),
  not the 2.1.332 artifact used by the historical record.
- Disposable HOME, XDG directories and project; a synthetic API key and an inert
  loopback Anthropic Messages fixture only. No real credential, keychain or
  paid call. Recorded runs used a sandbox that denied read and write of the
  live user Claude configuration tree and JSON file. One early startup
  check made before the sandbox was in place displayed a read-only
  external-import dialog naming a live user memory file; it was not answered, no
  content was retained, and every recorded run used the sandbox.
- Launch-scoped `--settings` only. The fixture configured seven public observer
  events (`SessionStart`, `SessionEnd`, `UserPromptSubmit`, `Stop`,
  `PermissionRequest`, `PostToolUse`, `Notification`) plus one `Stop`
  `asyncRewake` sender. Only `SessionStart`, `SessionEnd`, `UserPromptSubmit`
  and `Stop` were actually observed in these runs. Only public fields were used:
  `asyncRewake`, `timeout` and ordinary commands. No `rewakeMessage`,
  `rewakeSummary`, project hook, project settings, global configuration, PTY
  message delivery, approval/trust/login answer or permission decision was used.
- The probe made no repository or product edit. The separate bundle is
  uncommitted. The stand-in Host is fixture code, not MuxHaven Host code, and
  this is not an end-to-end product run.
- Evidence paths in this section are relative to the separate bundle
  `agent-messaging-evidence/claude-idle-2.1.333/`. Its `README.md` and
  `results.json` summarize the initial gated/base slice; the later follow-up
  files and the separate long-timeout slice (`d-long-timeout.json`) are cited
  directly.

### Gated controls (a–e)

**a. Controlled `/clear` — FAIL (decisive).** The pre-commit gates pass. A held
Stop sender was cancelled on `SessionEnd(reason=clear)` and exited 0 with 0
bytes on stdout and stderr; a stale full-session subscription was rejected
`stale-session-or-launch`; no provider request or wake occurred between clear
and the new turn, and the new session later delivered its own marker once
(`gated-clear.json`). A helper waiting in a second Host commit check before
writing or exiting 2 had its commit denied after `SessionEnd(clear)`; no
stderr write, token-bearing `UserPromptSubmit` or wake followed
(`clear-inflight.json`). The post-final-grant boundary fails. After the Host
granted the last commit, the helper was suspended before its stderr write and
exit 2; `/clear` produced `SessionEnd(clear)` then `SessionStart(clear)`; the
Host wrote one post-commit cancel/unavailable frame and shut down the write
side; on resume the helper wrote its stderr wake and still exited **2**, and
the new cleared session received a real `UserPromptSubmit` and a real new
model request with the marker exactly once in a user-role `<system-reminder>`
item (729 chars, request 2; the next request carried the same history copy).
The captured helper exit was 2, not 0, and the cancel did not suppress the wake
(`clear-post-commit.json`). A
later attempt to fence the helper exit before `/clear` is **NOT PROVEN**: the
helper exited 2 first, but the TUI deferred `/clear`, no session end/start
occurred, and the wake ran in the same session after cleanup input
(`clear-post-commit.json`). Limits: one stand-in cancel mechanism, no process
kill, no product Host code, and Claude's internal async reaping was not
independently instrumented; the later-fence timing was controlled but not
deterministic. This is the decisive no-go: the proposal cannot rely on a
post-commit cancellation to stop an already-authorized `asyncRewake` helper.

**b. Slow stream, handoff gate and provenance — PASS (fixture) with limits.**
The gated slow stream passes: a message staged while the fixture stream was
active was not handed off (`requests_at_stage=1`, `handoff_before_stop=false`,
Host busy/not eligible); after the stream ended and the `Stop` observer
arrived, handoff occurred and the exact full marker appeared once as a
user-role `<system-reminder>` carrying the Stop blocking-error/task-notification
envelope; the terminal showed `Stop hook feedback`, not the raw marker
(`gated-main.json`). The wake's own `UserPromptSubmit` is a normal event, not
an authoritative system event: it had a new prompt ID, 192-char marker-bearing
content, and `prompt_is_system_reminder=false`; a real user prompt also
receives a fresh ID (`gated-main.json`, `host-events-2.1.333.json`).
Host-minted token correlation passes in the fixture: each handoff carried a
fresh 39-char (128-bit) token; the actual wake exposed the full token exactly
once for both handoffs, space-bounded at offset 143 in a 220-char prompt, with
the expected live session; each token was consumed once (0 duplicate
consumptions, 0 sends after consumption); a later normal prompt requeued
pending work only and did not retry a consumed handoff; each wake request
carried its token once (`correlation-followup.json`). Limits: synthetic
single-turn fixture with no tools, permissions or long peer text; the token was
deliberately first in the delivered stderr, so survival after long peer text or
truncation is not proven; an adversarial peer copying a previously observed
token was not tested; the fixture requeue was an injected `UserPromptSubmit`,
not a real second Claude `Stop`; `PermissionRequest`/`PostToolUse` gating after
handoff remains unverified.

**c. Cancel with exit 0 — PASS (caveat).** Sender cancellation on
clear/session-end and on operator cancel exited 0 with 0 stdout and 0 stderr
and produced no new provider request or appended marker (`gated-main.json`,
`gated-clear.json`). The exercised cancel was session-end/operator-initiated,
not a distinct Claude cancel event. This does not cover the post-final-grant
case in (a), where cancellation failed to stop the authorized helper.

**d. Timeout — PASS for the observed range, not the full hour.** The short
`timeout: 2` case sent SIGTERM(15) to the sleeping hook, produced one provider
request, no wake and exit 0 (`d-short-timeout.json`). The long case configured
`timeout: 3600`; the same hook PID was alive at 2, 60, 300, 599, 601, 605 and
610 s, blocked for 611 s, then was released by the fixture, exited 0 with no
signal, caused no follow-up model request and left the transcript unchanged;
the whole run took 623.13 s (`d-long-timeout.json`). Limits: this observes only
past 600 s; it does not establish the full 3600 s, an upper clamp above the
observed range, idle delivery or a PTY write. Other versions and settings
origins were not tested.

**e. Launch `--settings` vs downgrade — PASS (launch source only).**
Launch-scoped `--settings` Stop observers and the `asyncRewake` sender fired and
delivered markers/wakes; no 2.1.333 downgrade or silent removal was observed
(`e-launch.json`, `base-idle.json`, `gated-main.json`, `gated-clear.json`). The
project-origin half was not rerun under an explicit no-touch rule; it is out of
scope and is not recorded as a failure. Project/trust/config origins remain
unverified.

### Ungated A–F reruns on 2.1.333 (launch `--settings` only)

| Item | Verdict | Observed and limits | Evidence |
| --- | --- | --- | --- |
| A. Idle Stop `asyncRewake` exit 2 | PASS | Exit 2 started a second model turn. The marker appeared exactly once in the new request as a user-role `<system-reminder>` with the Stop blocking-error/task-notification envelope; the terminal showed `Stop hook feedback`, not the raw marker; the second Stop had `stop_hook_active: true` and exited 0. | `base-idle.json` |
| B. Unsubmitted draft | PASS, non-submission only | The draft remained visible after the wake and appeared in no provider request checked at the wake. Byte equality and cursor position were not instrumented. A later `/exit` typed into the still-present draft was not a clean cleanup test and is not delivery evidence. | `base-slow.json` |
| C. Slow stream / pending permission | PASS, changed from 2.1.332 | The 2.1.332 queued slow-stream marker loss did not reproduce: the extra request after the slow stream contained the exact marker once as a user-role `<system-reminder>`. It was still queued until the stream ended, not delivered mid-stream. With a permission dialog pending there was no new request, no marker and no PTY input; the dialog remained. This is a harness behavior change, not a controlled gated-path regression, and it does not prove the gated control safe. Delivery after approval or denial was not measured. | `base-slow.json`, `base-permission.json` |
| D. Timeout | PASS, near-term and observed >600 s | `timeout: 2` sent SIGTERM(15) to the sleeping hook, one request, no wake, exit 0. `timeout: 3600` observed the same live PID past 600 s (611 s blocked; 623.13 s whole run), released by the fixture, exited 0, no follow-up model request and no transcript change. The full 3600 s and any upper clamp remain unproven. | `d-short-timeout.json`, `d-long-timeout.json` |
| E. Launch `--settings` vs downgrade | PASS, launch source only | Launch-scoped hooks fired and delivered markers/wakes; no 2.1.333 downgrade was observed. The project-origin half was not rerun (explicit no-touch), is out of scope and is not recorded as a failure. | `e-launch.json` |
| F. `/clear`, resume, end | FAIL `/clear`; PASS normal resume/exit with limits | The ungated old Stop hook survived `/clear` without a signal and at 6 s woke the new cleared session with a one-message request containing the exact marker (cross-clear wake). A normal `--resume` preserved history and delivered the resume marker, but it appeared twice in one text, so exact-once was not met. `/exit` exited 0 for the idle/clear/gated sessions; a held sender specifically at `/exit` was not exercised. The slow-stream session left the synthetic draft in the composer, so its `/exit` appended to the draft and did not complete; that cleanup was inconclusive and the probe terminated. | `base-clear.json`, `resume.json`, `base-slow.json` |

### Decisive no-go conditions

1. **Post-final-grant `/clear` wake (blocker).** The tested pre-commit
   cancel/deny does not protect a helper that already holds the final Host
   commit. It exited 2 and woke the new cleared session despite a post-commit
   cancel frame and write-side shutdown. A control that only revalidates before
   the final grant cannot prevent this; a different post-grant mechanism must be
   designed and separately verified. Idle delivery is not safe on the proposed
   control.
2. **Wake provenance is not established by event shape.** The async wake is an
   ordinary `UserPromptSubmit` with a new prompt ID and marker-bearing content,
   not a system-reminder event. Host-minted token correlation matched in the
   fixture, but the requeue was an injected prompt rather than a real second
   `Stop`, and permission/`PostToolUse` races, long-peer-text truncation,
   adversarial token copying and product integration remain unverified. Token
   correlation is necessary and fixture-only; it does not fix condition 1.
3. **Ungated `/clear` still crosses generations.** The old held Stop hook
   survives `/clear` and wakes the new session with the marker. The 2.1.333
   preserved slow-stream marker is a harness behavior change, not evidence that
   the gated control is safe.
4. **Remaining unverified paths.** Project-origin hooks were not rerun; resume
   with a still-live old origin, a held sender at `/exit`, the full 3600 s
   timeout, byte-exact draft/cursor preservation and permission-decision
   delivery remain unverified.

### MuxHaven decision and boundaries

- Idle Claude delivery remains disabled. The receipt remains
  `Not sent — cannot verify an empty Claude composer.` The 2.1.333 follow-up
  does not change the agent-messaging design or enable any path.
- This report adds no product version gate and registers no hook. No source,
  test, Ingress, App or other runtime configuration changes; #114 is unchanged.
- No PTY fallback is enabled or proposed, and no private hook fields
  (`rewakeMessage`, `rewakeSummary`) are used or required.
- Do not rely on a post-commit Host cancel to stop an authorized helper. Any
  future control must be designed and verified against the post-final-grant
  `/clear` boundary, with the provenance and remaining limits above.
- This was synthetic Claude activity against a stand-in Host and loopback
  fixture, not an end-to-end A→B→A product run. No real provider, credential or
  keychain was used.

### Unverified / not claimed

- A real second Claude `Stop` for the fixture requeue; `PermissionRequest` or
  `PostToolUse` gating after handoff.
- Post-final-grant revoke mechanisms other than one cancel frame plus
  write-side shutdown. Killing the helper was not used because it cannot yield
  exit 0 and would suppress the wake.
- The later exit-before-clear fence; the recorded attempt did not achieve
  helper exit 2 → `/clear` → dispatch.
- Byte-exact draft preservation and cursor position; delivery after approval or
  denial of a pending permission.
- Project-origin hooks (explicit no-touch) and resume with a still-live old
  origin; a held sender at `/exit`; slow-stream `/exit` cleanup.
- Full 3600 s elapsed or an upper timeout clamp above the observed range.
- Token survival after long peer text or truncation, or adversarial copying of
  an observed token.
- End-to-end MuxHaven App/Host messaging, real provider behavior and any
  product acceptance.

### Evidence and validation

All paths are relative to the separate, uncommitted bundle
`agent-messaging-evidence/claude-idle-2.1.333/`. `README.md` and `results.json`
summarize the initial gated/base slice; the follow-up files and the separate
long-timeout slice are cited directly.
Verified present and cited in this section: `gated-main.json`,
`gated-clear.json`, `clear-inflight.json`, `clear-post-commit.json`,
`correlation-followup.json`, `host-events-2.1.333.json`,
`provider-requests-2.1.333.json`, `base-idle.json`, `base-slow.json`,
`base-permission.json`, `base-clear.json`, `d-short-timeout.json`,
`d-long-timeout.json`, `e-launch.json`, `resume.json`,
`fixture-settings-redacted.json`, `cleanup.txt`, `README.md`, `results.json`.

Validation for this docs-only update:

- `git diff --check` passed.
- Every evidence filename cited in this section exists under the bundle.
- No absolute path, raw token or payload, session ID or private artifact is
  committed; this report contains counts, booleans, lengths, durations,
  exit/signal status and role/envelope labels only.
- Swift build/test, macOS UI checks and end-to-end acceptance were not run:
  this change edits one report and adds no product code, hook registration,
  Ingress/App change or runtime behavior.

## Historical 2.1.332 record

The following is the original 2.1.332 report, preserved as historical. Its
statements that 2.1.333 was not exercised apply only to that 2.1.332
experiment; all paths refer to the separate
`agent-messaging-evidence/claude-idle/` bundle.

Status: **NO-GO for enabling idle Claude delivery on the current public
`asyncRewake` Stop-hook path.** A launch-scoped `--settings` wake works, but
`/clear` session generation, slow-stream delivery and project-origin payload
handling do not. Idle delivery remains disabled.

### 2.1.332 scope and provenance

The probe exercised Claude Code **2.1.332** from the pinned local artifact
against a loopback Anthropic Messages fixture in a disposable HOME, XDG and
project. The default launcher resolved to 2.1.333; that version was not
exercised. No real credential, keychain, user configuration, running Host or
existing terminal was used. Prompts and turns were synthetic, and no raw
capture is included here.

Only the public hook settings `asyncRewake: true` and `timeout` were used. The
internal `rewakeMessage` and `rewakeSummary` fields were not used and are not
relied on. No permission approval or PTY input was sent while the permission
dialog was pending. These findings are version-pinned to 2.1.332 and do not
establish 2.1.333 behavior. The public [hooks reference](https://code.claude.com/docs/en/hooks)
documents `asyncRewake`; this report describes the pinned implementation
observed, not a promise that another release behaves the same way.

### 2.1.332 findings

The evidence bundle is separate and uncommitted. Table paths are relative to
the workspace containing the repository and point under
`agent-messaging-evidence/claude-idle/`.

| Item | Result | Observed | Evidence |
| --- | --- | --- | --- |
| Idle Stop (A) | PASS | An idle `--settings` Stop hook exited 2 and started a second model turn. The marker appeared once in `messages/3/content/0/text` as a `user`-role `<system-reminder>` containing `<task-notification><summary>`; the terminal showed generic `Stop hook feedback`, not the raw marker. The second Stop had `stop_hook_active: true` and exited 0, ending the loop. | `agent-messaging-evidence/claude-idle/a-idle.json`, `agent-messaging-evidence/claude-idle/provider-requests.jsonl` |
| Unsubmitted draft (B) | PASS, non-submission only | A draft typed during a slow stream was not submitted; no provider request contained the draft token, and the text remained visible after the wake while the marker wake was present. Byte equality and cursor position were not instrumented. | `agent-messaging-evidence/claude-idle/b-draft.json`, `agent-messaging-evidence/claude-idle/provider-requests.jsonl` |
| Slow stream (C) | FAIL | A held Stop exiting 2 during a different slow stream did not abort or disconnect that stream, but the wake was queued until completion. The extra request at 6.655 s and the terminal carried no marker. | `agent-messaging-evidence/claude-idle/c-stream.json`, `agent-messaging-evidence/claude-idle/provider-requests.jsonl` |
| Pending permission (C) | PASS, pending only | The dialog stayed pending. While it was pending there were no new requests, no PTY input and no approval. Delivery after approval or denial was not measured. | `agent-messaging-evidence/claude-idle/c-permission.json` |
| Near timeout (D) | PASS, near-term only | `timeout: 2` killed the sleeping hook child with SIGTERM and produced only the original request; no wake. The pinned artifact's default hook timeout constant is 10,000 ms. No upper-clamp boundary was run. | `agent-messaging-evidence/claude-idle/d-timeout.json`, `agent-messaging-evidence/claude-idle/hook-d.jsonl`, `agent-messaging-evidence/claude-idle/source-notes.md` |
| Project origin (E) | FAIL, fixture payload loss | A project Stop hook woke the model (`stop_hook_active: true`, two requests, terminal feedback) but delivered no marker to the request or terminal. This is fixture payload loss, not a source-wide degradation claim. Source inspection found only the separate SessionStart project startup/resume forcing (`async: true`, `asyncRewake: false`), not a Stop-specific strip. | `agent-messaging-evidence/claude-idle/e-project.json`, `agent-messaging-evidence/claude-idle/source-notes.md`, `agent-messaging-evidence/claude-idle/provider-requests.jsonl` |
| `/clear` (F) | FAIL | The old held Stop hook survived `/clear` without a signal. When triggered it exited 2 and woke the new cleared session with a two-message request and no marker; the old origin could reach the new generation. | `agent-messaging-evidence/claude-idle/f-clear.json` |
| `/exit`, normal resume (F) | PASS, normal paths | `/exit` sent SIGTERM(15) to the held hook and no wake occurred. A normal `--resume` after exit preserved history and delivered a marker. Resume with a still-live stale origin was not tested. | `agent-messaging-evidence/claude-idle/f-exit.json`, `agent-messaging-evidence/claude-idle/resume.json` |

### 2.1.332 no-go conditions

1. **`/clear` generation leak (blocker).** A pending Stop hook from an old
   session is not reaped by `/clear` and can wake the new session with an empty
   notification. Delivery must be bound to the originating session/launch
   generation, and pending hooks must be reaped or cancelled on `/clear` and
   SessionStart, or mismatched delivery refused. The observed behavior can
   inject a stale wake into a new session.
2. **Slow-stream marker loss (blocker).** A callback that completes while
   another turn is streaming is queued until the stream ends, but the request
   loses the marker. Do not treat the later completion as a usable
   notification. Wait for a genuinely idle session or verify the queued payload
   before enabling delivery.
3. **Project-origin payload loss.** The project Stop hook woke without a marker
   in this fixture. Source inspection did not find a Stop-specific strip; only
   the separate SessionStart project startup/resume rule was found. The cause is
   not proven, and this observation is not a claim that all project-origin
   hooks are broken. Prefer the reviewed launch `--settings` path and exclude
   project origin from deployment until separately verified.
4. **Unverified stale-origin resume and timeout bounds.** Resume after a
   still-live origin and the upper timeout clamp were not exercised. Gate both
   behind the same generation and finite-timeout rules; do not infer an upper
   clamp from the 10,000 ms default constant.

### 2.1.332 MuxHaven decision and boundaries

- Idle Claude remains unreceptive. The
  [agent messaging trial design](../specs/2026-12-01-agent-messaging-design.md)
  keeps the idle branch disabled and retains the receipt
  `Not sent — cannot verify an empty Claude composer.` The basic launch-scoped
  wake is technically viable, but not safe to enable with the blockers above.
- No PTY fallback is enabled or proposed. Idle delivery was not tested through a
  terminal write, and this report does not authorize one.
- No private hook fields (`rewakeMessage`, `rewakeSummary`) are used or
  required.
- This report changes no runtime design, source, tests, user or project
  configuration, or terminal. In particular, the seven existing hook events,
  Ingress and Apps are unchanged.
- No end-to-end A→B→A agent-messaging run was performed. This was one synthetic
  Claude session against a local fixture, not proof of a product messaging
  flow.
- No new experiment was run for this 2.1.332 record; it records the existing
  sanitized evidence only.

### 2.1.332 unverified / not claimed

- B: byte-exact draft preservation and cursor position.
- C: delivery after approval or denial of the pending permission.
- D: any upper timeout clamp or other boundary beyond the 2 s near-term kill;
  the 10,000 ms default is a source constant in 2.1.332, not an upper clamp.
- E: the cause of project-origin payload loss and other project/trust/config
  combinations.
- F: resume with a still-live old origin; `/clear` through other SessionStart
  paths.
- Claude Code 2.1.333 behavior; only 2.1.332 was exercised.

### 2.1.332 evidence and validation

The compact evidence bundle is separate and uncommitted. Start with
`agent-messaging-evidence/claude-idle/README.md` and
`agent-messaging-evidence/claude-idle/results.json`; the per-case files are
cited above, and the sanitized settings and cleanup statements are
`agent-messaging-evidence/claude-idle/fixture-settings-redacted.json` and
`agent-messaging-evidence/claude-idle/cleanup.txt`. It contains relative
times, callback counts, booleans, role/envelope labels and PID/signal status
only; no raw provider payloads, transcripts, prompts, machine-specific paths or
raw captures are committed.

Validation for the 2.1.332 docs-only report:

- `git diff --check` passed.
- Every evidence filename cited in this 2.1.332 record exists under
  `agent-messaging-evidence/claude-idle/`.
- Swift build/test and macOS UI checks were not run: this change adds only this
  report and no Swift source, hook registration, Ingress or App code changed.
