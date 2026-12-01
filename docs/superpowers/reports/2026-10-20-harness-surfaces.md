# Bounded harness integration spike — 2026-10-20

## Outcome and scope

**Partial evidence, not full Task 2 acceptance.** Only Claude Code produced observed
hook fixtures. No adapters were implemented or live-checked. No OpenCode execution
(including help or a wrapper) was attempted: the user identified an explicit tool-policy
denial. That boundary was not bypassed. No global configuration was edited.

| Harness | Installed version verified | Real sessions launched / limit | Observed fixture provider |
| --- | --- | --- | --- |
| Claude Code | 2.1.299, help/version | 3 / 3 | Yes: four event structures |
| Codex | 0.144.5, help/version | 1 / 3 | No |
| OpenCode | Unverified; plan version is not an observation | 0 / 3 | No |

Every real launch was counted in the SDD ledger **before** execution, including the
failed launches. Help/version did not start account sessions. No additional real
sessions are part of validation or future fixture-driven adapter checks.

All real launches used a private external scratch containing only executor-created
throwaways, an owned subprocess and PTY, bounded deadlines, and owned-child-only
cleanup attempts (the third Claude child's cleanup remains unconfirmed).
Raw evidence remains outside the repository. This report contains structure and
synthetic placeholders only; no actual prompts, transcripts, locations, account
information, identifiers or credentials are reproduced.

## Launch mechanisms and preservation evidence

### Claude Code

Help identifies `--settings <file-or-json>` as **additional** per-launch settings.
The capture settings used this schema (placeholders are not actual locations):

```json
{
  "hooks": {
    "SessionStart": [
      { "hooks": [ { "type": "command", "command": "<private-capture-command>", "timeout": 3 } ] }
    ]
  }
}
```

Each command used `/bin/sh -c` with `umask 077` and `/bin/cat` redirecting stdin into
an event-specific private throwaway. The same group shape was configured for
`SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PermissionRequest`,
`PermissionDenied`, `PostToolUse`, `PostToolUseFailure`, `Stop`, `StopFailure`,
`Notification`, `Elicitation`, `ElicitationResult`, and `SessionEnd`. Configuring an
event is **not** evidence it fired.

Successful launch syntax, with a synthetic prompt placeholder:

```text
claude --settings <scratch-settings> -p --no-session-persistence --output-format stream-json --verbose --tools '' -- <trivial-prompt>
```

The `--` matters: the first attempt omitted it and the variadic `--tools` consumed
the positional prompt. That attempt still counts. The corrected second launch
completed normally and emitted the captured hooks on **stdin**, not argv.
The stream result also reported success; success is not inferred from silence or
process exit alone.

The third, interactive launch used:

```text
claude --settings <scratch-settings> --permission-mode manual --tools Write --ax-screen-reader
```

Its runner could not confirm reaping the owned child within either five-second
cleanup wait, including after an owned-handle kill. The runner failed before saving
its in-memory PTY output/result. No interactive prompt, permission approval, Esc,
completion, or gate can be claimed from that attempt. No stale-PID search or broad
kill was used, and no further Claude launch is authorized by this spike.

**Merge/replace:** the public [hooks reference](https://code.claude.com/docs/en/hooks)
states hook entries merge across settings levels. Help describes additional
settings, and per-launch capture worked. The executor read user settings **once**
through a redacting process, solely checking for hooks; none were present.
Consequently, runtime co-firing/preservation of an existing user hook is
**unobservable**, not verified. Other global configuration was not inspected.
Future integration must surface this limitation rather than promise verified
preservation of every user's hooks or policy-managed configuration.

### Codex

Help verifies `-c, --config <key=value>` as an invocation override, parsed as TOML.
The attempted TUI syntax was:

```text
codex -c 'notify=["python3","<private-capture-script>"]' --no-alt-screen -s read-only -a untrusted
```

No prompt was sent, no permission was approved, and no notify payload was captured.
The runner reached its 80-second deadline and reaped its own child after termination
(80.14 seconds total). Offline allowlisted inspection of the private PTY capture
identified a trust/startup choice, including continue/yes controls. Nothing was
accepted. Stop Codex here; do not retry in another mode to get past that gate.

**Source evidence, not an observation:** at tag `rust-v0.144.5`,
[legacy_notify.rs](https://github.com/openai/codex/blob/rust-v0.144.5/codex-rs/hooks/src/legacy_notify.rs)
appends a serialized `agent-turn-complete` object as the **last argument** and sets
stdin to null. Fields are `type`, `thread-id`, `turn-id`, `cwd`, optional `client`,
`input-messages` (string array), and `last-assistant-message` (string or null).
Neither this transport nor these fields were captured in this spike. They do not
justify observed fixtures or an observed capability.

**Replace evidence:** the installed help says override;
[config_override.rs](https://github.com/openai/codex/blob/rust-v0.144.5/codex-rs/utils/cli/src/config_override.rs)
replaces the destination value, and
[merge.rs](https://github.com/openai/codex/blob/rust-v0.144.5/codex-rs/config/src/merge.rs)
recursively merges tables but replaces other values, including arrays. Thus a
`notify` argv array replaces the configured program; it is not a second listener.
User notify configuration was not read, and runtime preservation was not tested.
Do not silently install this override in a later adapter. Treat it as a visible
limitation; leave structured capabilities unavailable until the preservation
decision is resolved. Do not invent chaining to an unread user command.

### OpenCode

Plan candidate syntax is `opencode --port <port> --hostname 127.0.0.1`.
**Never executed here**, directly or indirectly, because of the explicit tool-policy
denial. No installed version, flag support, documentation endpoint, SSE path,
session-status endpoint, event data schema, merge behavior, or TUI session identity
was observed. No port was opened and no HTTP/SSE request was made. Source/docs could
only establish candidates, not fill these observation gaps.

## Scenario availability

“Unobservable” means unavailable under this bounded run, not that the harness can
never expose it. No status follows from a deadline, silence, disconnect, or exit.

| Spec scenario / fixture | Claude Code | Codex | OpenCode |
| --- | --- | --- | --- |
| `userSubmittedWork` | **Observed**: `UserPromptSubmit` | Unobservable | Unobservable: policy blocked |
| `inputRequested` | Unobservable | Unobservable | Unobservable: policy blocked |
| `inputProvided` | Unobservable | Unobservable | Unobservable: policy blocked |
| `turnSucceeded` | **Observed**: `Stop`, successful no-tool turn | Unobservable | Unobservable: policy blocked |
| `turnFailed` | Unobservable; CLI argument failure is not a turn failure hook | Unobservable | Unobservable: policy blocked |
| `turnCancelled` | Unobservable; no captured Esc result | Unobservable | Unobservable: policy blocked |
| `retryScheduled` | Unobservable | Unobservable | Unobservable: policy blocked |
| `sessionBound` | **Observed**: `SessionStart` with `session_id`, `source: startup` | Unobservable | Unobservable: policy blocked |
| `attentionOnly` | Unobservable; no `Notification` or notification subtype captured | Unobservable | Unobservable: policy blocked |
| `sessionEnded` (Claude only) | **Observed**: `SessionEnd`, `reason: other` | Not required | Not required |

No permission request was observed or approved in any harness. No error-model,
retry or session-switch scenario was observed. The runner's intended actions are
not evidence that those actions happened.

## Committed schema and fixtures

`HarnessFixtures.swift` contains **only constants**, in `ClaudeCodeFixtures`:
`sessionBound`, `userSubmittedWork`, `turnSucceeded`, `sessionEnded`, plus deliberately
synthetic negative `unknownEvent` and invalid-JSON `malformed`. There is no
`CodexFixtures` or `OpenCodeFixtures` enum: neither produced a captured payload.
All unobservable scenarios deliberately lack a constant.

Observed complete Claude structures (all listed text fields are strings):

- `SessionStart`: `session_id`, `transcript_path`, `cwd`, `hook_event_name`, `source`.
- `UserPromptSubmit`: `session_id`, `transcript_path`, `cwd`, `prompt_id`,
  `permission_mode`, `hook_event_name`, `prompt`.
- `Stop`: `session_id`, `transcript_path`, `cwd`, `prompt_id`, `permission_mode`,
  `effort: { level: string }`, `hook_event_name`, `stop_hook_active: false`,
  `last_assistant_message`, `background_tasks: []`, `session_crons: []`.
- `SessionEnd`: `session_id`, `transcript_path`, `cwd`, `hook_event_name`, `reason`;
  the successful-turn capture additionally has string `prompt_id`. The fixture
  uses that richer captured variant. Two starts, two ends, one submission and one
  stop were captured across the first two launches; no third-launch hook was found.

Binding uses `session_id`, never the Host terminal identity. Discrimination uses
`hook_event_name`. Actual notification subtype field/name is not verified. Every
identifying/text value is replaced with `ses-fixture-1` or `synthetic`; observed
event names, startup/end enums, boolean, empty collections and field types remain.
Unknown/malformed inputs are explicitly authored negative cases, not observations.

## Decisions taken under standing authority

- Preserve the selected checkout and architecture; only fixtures and this report
  are source-controlled deliverables. This spike has no production behavior change
  or claimed production RED-to-GREEN test.
- Retain incomplete coverage and absent providers instead of manufacturing fixture
  schemas from documentation. Risk: Tasks 5–7 cannot promise the full scenario set.
- Stop Codex at the startup/trust gate without accepting a persistent trust choice;
  do not spend remaining sessions in an alternate mode. Risk: notify remains
  source-only evidence and no Codex fixture provider is available.
- Respect the OpenCode policy denial without probing wrappers. Risk: all OpenCode
  transport/capability work remains blocked.

## Needs a decision

1. OpenCode execution remains prohibited by harness policy. Task 7 needs genuine
   authorized evidence from a policy-permitted environment; no bypass is proposed.
2. Claude interactive runner/cleanup confirmation and permission/cancellation
   coverage need a separately authorized follow-up; the three-session budget is
   exhausted. No cleanup completion is claimed for the third child.
3. Codex needs an authorized way to proceed without an unapproved trust/configuration
   change, plus a preservation policy for its replacing `notify` override. No live
   adapter validation is covered by this consent.
4. Existing Claude user-hook co-firing remains unverified because no user hooks
   existed. Keep the limitation visible; do not edit global hooks to manufacture it.

## Validation

All outputs were inspected; validation launched no real harness:

| Check | Actual result |
| --- | --- |
| Offline fixture structure/value checks | Pass: four structures match captured variants, synthetic values only, negative JSON cases checked, six constants and no unobserved provider |
| `swift build` | Pass, 2.49 s build timer |
| `swift build --build-tests` | Pass, 1.17 s; new fixture compiled into Host tests |
| Full default `swift test` | Pass: 164 tests / 19 suites, zero known issues or unexpected failures, 120.598 s test timer |
| Exact plan Task 8 Step 4 Docker source-copy command | Pass: Linux products/tests compiled and linked, 57.01 s build timer; **zero Linux runtime tests** |
| Isolated `swift test --filter BudgetTests` | Pass: 1 test / 1 suite, 1.719 s, delta 21,807,104 bytes |

The full default run measured a process-wide concurrent budget delta of 38,109,304
bytes. This run passed; it does **not** repair or invalidate the prior R8 default
concurrent failure of 67,682,472 bytes against the unchanged 67,108,864-byte cap.
The existing R8 isolated and serial fallback passes remain separate historical
evidence, not relabeled default success. No Task 2 serial fallback was needed or
run; no budget cap, fixture, assertion or scheduling policy was changed.

Author self-review only (user prohibits subagents); no independent whole-branch
review, manual acceptance, full harness coverage, or cleanup confirmation for the
third Claude child is claimed. Task 2 remains partial for the decisions above.

---

## Round 4 U3 — user-captured evidence (historical round 2 above is unchanged)

This section supersedes **availability**, not the history or limitations of the
round-2 run. No new provider, help/version process, live API request, global
configuration read/write, or external process search was performed. Private
captures were inspected read-only by a bounded local sanitizer. No raw JSON,
prompts, transcripts, capture locations, account details, real identifiers or
tokens were copied into the repository or logs. Fixtures are hand-authored, with
synthetic identities/text and observed structural enums only.

### Versions, transport and preservation

| Harness | Round-4 version evidence | Launch / transport | Preservation |
| --- | --- | --- | --- |
| Claude Code | Capture does not identify the installed version; 2.1.299 remains historical only | `--settings <private-runtime-file>`; hook JSON on stdin | Project UserPromptSubmit and Stop hooks co-fired (4 and 2 markers respectively) alongside per-launch hooks; not a global/policy hook guarantee |
| Codex | Capture does not identify the installed version; 0.144.5 remains historical only | `-c 'notify=[...]'`; JSON in final argv argument | Replacing override uses S2 `muxhaven-hook codex-notify [-- <user-argv>...]`; forwards first, then asynchronously starts unchanged user argv with same final payload |
| OpenCode | **1.19.3**, from captured session info | `--port <p> --hostname 127.0.0.1`; captured GET `/event`, `/global/event`, `/api/event` | No configuration override; adapter uses only `/event`; current TUI identity is not established by server-wide events |

Codex launch consumes an explicit `CodexNotifyConfiguration` snapshot on the
existing launch context. The default and `.unreadable` **throw before launch**;
`.absent`, `.arguments([])` and nonempty argv are distinguished and preserve S2's
semantics. The adapter never discovers or reads a global file. Existing S2 tests
exercise the bounded, read-only, no-follow config parser and real synthetic notify
chaining; U3 adds launch-descriptor/quoting/fail-closed tests. No trust override is
invented here: the launch context has no working-directory field, and Host launch
integration is outside this item. Generated Claude files remain descriptors only,
inside the private runtime directory; the eventual consuming Host owns 0600 writes
and cleanup. No files are generated for Codex or OpenCode.

### Scenario table and exact declared capabilities

“Unavailable” below means no authoritative capture for that scenario, not that a
provider can never support it. Captured event names alone do not establish an
outcome. Connection loss, process exit and absence from a status map never succeed.

| Scenario | Claude Code | Codex | OpenCode |
| --- | --- | --- | --- |
| Submitted work / started | Observed `UserPromptSubmit` | Unavailable | Observed `session.status`, status.type `busy` |
| Permission pending | Observed `PermissionRequest`, Bash input and suggestions | Unavailable | Observed `permission.asked` |
| Permission answered | **Unavailable**: PostToolUse is a different prompt/command | Unavailable | Observed `permission.replied`, `once` and `reject`; both mean answered, not successful/cancelled turn |
| Normal completion | Observed `Stop`, false stop_hook_active, empty background tasks/crons | Observed `agent-turn-complete` | Observed `message.updated`: assistant, finish `stop`, created/completed timestamps, no error |
| Turn failure | Unavailable | Unavailable | Observed `session.error`, `APIError`, false isRetryable |
| User cancellation | Unavailable | Unavailable | Observed `session.error`, `MessageAbortedError` |
| Retry | Unavailable | Unavailable | **Unavailable**: documented retry schema, no captured retry event |
| Session binding / switching | Observed `SessionStart`, startup and clear | Completion carries thread-id; first sessioned event can bind; no explicit switch event | **Unavailable for TUI selection**: session.created/updated identify server sessions, not the currently shown session; no tui.session.select captured |
| Attention only | Unavailable | Unavailable | Unavailable; no generic text inferred from errors |
| Claude session end | Observed clear / prompt_input_exit, plus retained historical other | — | — |

Exact `AdapterCapabilities`:

- Claude Code: `[started, inputRequested, succeeded, sessionBinding]` (`0x08b`).
- Codex: `[succeeded, sessionBinding]` (`0x088`). No `started` claim.
- OpenCode: `[started, inputRequested, inputProvided, succeeded, failed, cancelled,
  liveMonitoring]` (`0x13f`). No `retry` or `sessionBinding` claim. Live monitoring
  describes the macOS transport, **not verified end-to-end TUI binding**.

### Structures, counts and conservative parsing

Claude: 20 collector records, none truncated: 14 per-launch events (2 starts,
4 submissions, 2 PreToolUse, 1 PermissionRequest, 1 PostToolUse, 2 Stop, 2 ends)
and 6 project markers; 2 session identities. Common fields now include
`scratchpad_dir`. Startup additionally has `model`; clear-start does not. Clear-end
has `prompt_id`; prompt-input-exit-end does not. PermissionRequest includes
`effort.level`, Bash `tool_input.{command,description}` and one suggestion with
`type`, `rules:[{toolName,ruleContent}]`, `behavior`, `destination`. PostToolUse
adds `tool_use_id`, numeric `duration_ms` and tool_response stdout/stderr plus
false interrupted/isImage/noOutputExpected. It shares a session with the request,
but **not** its prompt, command/input or permission mode. Neither tool hook maps
to an answer or a turn outcome. Historical complete variants remain supported;
unknown/newer combinations and collection shapes fail closed.

Codex: 6 final-argument payloads, 2 thread identities. Complete objects have
`type`, `thread-id`, `turn-id`, `cwd`, `client`, `input-messages` (string array;
observed lengths 1, 2, 3, 4, 6), `last-assistant-message` (observed string only).
No null assistant text or absent client was observed; those variants are ignored,
not silently inferred from source documentation. The representative fixture keeps
one complete observed one-message variant; other array lengths share its schema.

OpenCode `/event`: complete envelope `{id,type,properties}`. Status and permission
properties carry `sessionID`. Permission asks have id, permission, patterns,
metadata.command, always and tool messageID/callID; answers have requestID/reply.
Both answers match captured request/session identities. `session.error` has
`error.{name,data}`: aborted has message; APIError additionally has statusCode,
false isRetryable, responseBody, responseHeaders (15 string entries) and metadata
(1 string entry). Dynamic dictionary names/values are synthetic in fixtures.
Completed assistant info includes id/sessionID/parentID, role, time created and
completed, modelID/providerID, mode/agent, path cwd/root, cost, tokens (total,
input/output/reasoning/cache read/write), variant and finish. All 55 captured
message info sessionIDs matched the envelope; both session-created info IDs
matched their sessionID. Parsers validate nested identity agreement, closed
structure/types and completion timestamp order; unknown errors, finish values,
roles and newer fields are ignored. Nonempty control-free IDs are required;
provider IDs are never substituted for terminal UUIDs.

Observed outcome-relevant `/event` counts: 26 busy, 9 idle, 2 permission asks,
2 replies, 2 session errors (one APIError, one MessageAbortedError), 8 assistant
finish-stop updates and 10 tool-call finish updates. Idle and tool-call finishes
are explicitly **not** success. The `/global/event` wrapper and `/api/event`
data/location/metadata envelope are incompatible and intentionally unsupported.
Only one unique server session appeared: that is not proof of TUI selection.
GET `/session/status` is documented as an ID-keyed SessionStatus map (busy/idle/
retry), but **no response was captured**. It is not used for resynchronization.

### Monitor status and limits

The macOS `URLSession.bytes(for:delegate:)` monitor requests only loopback
`/event`, refuses redirects and non-200/non-SSE responses, emits live on a valid
response and lost on EOF/error/oversized events, then reconnects after 0.5, 1, 2,
4, 8, 8… seconds until stopped. Stopping cancels active streaming or backoff.
SSE parser state is capped at 1 MiB/event; overflow is observable, not a silently
skipped authoritative event. Signal buffering is 128 entries plus one retained
pending signal; slow consumers apply backpressure instead of dropping authority.
Foundation's transport buffers are not part of that application-level bound.
No raw stream or error-body logging exists. Existing LoopbackPort bind-zero-close
reservation remains unchanged, including its recorded reservation/spawn race.

The default monitor is **unbound** and never adopts arbitrary server traffic.
An additive initializer accepts an externally established selected session and
filters other-session events, but these captures establish **no automatic binding
or switching source**. No production Host or status UI integration was added.
Reconnect cannot reconstruct missed outcomes; it stays disconnected until a new
authoritative event for the bound session, never idle/missing-map success.

The exact Linux Docker build first demonstrated that Swift 6.2
FoundationNetworking has no public `URLSession.bytes` member. On that platform
the monitor emits unavailable and finishes without HTTP. Parser/SSE/adapter code
and dependencies remain cross-platform; no dependency platform gate was added.
This is an explicit unsupported streaming API limitation, not invented Linux API
compatibility or a claim of Linux runtime monitoring tests.

### Decisions / remaining evidence

Preserve S2 chaining and settled interfaces; allow only additive nonprotocol
descriptors, and fail closed on missing configuration knowledge. Keep all
unobserved capabilities absent rather than infer outcomes from tool hooks,
silence, idle, disconnect or exit. Risk: several scenarios remain invisible.
Revisit when the user supplies authoritative matching captures.

**Needs a decision (3 evidence groups):** (1) TUI-selected-session identity and
switch evidence, (2) captured status-response semantics before reconnect resync,
(3) missing scenarios: Claude answer/error/cancel/retry, Codex non-completion and
OpenCode retry/attention. No live provider check is authorized by this item.
Thus Task 7 remains **partial** despite fixture-tested parsing and transport;
U1/U2's independent blockers are unchanged. The final U3 validation and local SHA
are recorded in the local `round4-U3-report.md` and round-4 ledger, not retroactively
inserted into historical round-2 results above.

### U3 validation (no live providers)

| Check | Actual result |
| --- | --- |
| Final targeted adapters, monitor, SSE and privacy | 58 tests / 7 suites passed, 0.495 s |
| Full `swift build` | Exit 0, 3.45 s |
| Full default `swift test` | Exit 0, **247 tests / 30 suites**, no failures or known-issue waivers, 90.285 s |
| Both products | MuxHavenMac exit 0 (0.32 s); muxhaven-hook exit 0 (0.10 s) |
| Separate isolated BudgetTests | Parent 1 test and isolated child 1 test pass; child delta 21,774,336 / 67,108,864 bytes |
| Exact Task 8 Step 4 read-only Docker source-copy command | Exit 0, compile/link complete, 112.49 s; **zero Linux runtime tests** |
| Fixture key/value allowlist and source privacy scan | Pass: synthetic fixtures; 14 intended source/test/report files; private capture/home paths and credential patterns absent; unrelated pycache excluded |

The first Docker attempt failed on the genuinely unavailable public streaming
API; that evidence remains in the local logs, not relabeled as a passing build.
The final Linux build warns that the test-only URLProtocol subclass inherits an
unavailable Sendable conformance in FoundationNetworking; compile/link succeeds.
This minor warning is deferred. The known U5 EOF flake passed in this full run;
U5 was not changed, weakened, waived, or declared fixed. Author self-review only
(subagents prohibited); no independent whole-branch review or manual acceptance
is claimed. Review confirmed the recorded TUI-binding/resync evidence gaps remain
important acceptance limitations, not reasons to fabricate capabilities.

---

## Round 5 V3 — documented GET candidate inventory (structure only)

Only the user-designated private captured OpenAPI document was read, with a
bounded structural extractor: public GET paths, summaries, response schemas/types
and parameter requirements only. No raw document, examples, response payloads,
identifiers, accounts, prompts, tokens or actual capture location are reproduced.
No provider/help/entry-point execution or live HTTP request was made.

| Documented GET | GET summary | Successful JSON response schema/type | V3 policy |
| --- | --- | --- | --- |
| `/session` | List sessions | Array of `Session` | Read-only list candidate |
| `/session/status` | Get session status | String/ID-keyed object of `SessionStatus` | Read-only status candidate |
| `/experimental/session` | List sessions | Array of `GlobalSession` | Read-only list candidate |
| `/api/session` | List sessions | `SessionsResponse`: `data` array, `cursor` object | Read-only list candidate |
| `/api/session/active` | List active sessions | Object containing `data` object | Read-only active-list candidate; not selected |
| `/session/{sessionID}` | Get session | `Session` | Refused: dynamic parameter, no explicit ID contract |
| `/api/session/{sessionID}` | Get session | Object containing `data: SessionV2Info` | Refused: dynamic parameter, no explicit ID contract |

The five literal candidates have no required parameters in this document; optional
query fields are never sent. Legacy list/experimental list document 400
`BadRequestError`. Status documents 400 as a union of
`effect_HttpApiError_BadRequest` and `InvalidRequestError`. API lists document 400
request/cursor errors and 401 `UnauthorizedError`. Dynamic session retrieval also
documents 404 not-found errors. These are documentation types, not observed errors.
`SessionStatus` is an object union with string `type`; one variant additionally
has integer `attempt`, string `message`, object `action` and integer `next`.

**No documented GET identifies the current/selected TUI session.** All GET
path/summary structures in this document were checked. `/project/current` is
"Get current project", not session selection. `/tui/control/next` is "Get next TUI
request" (object response): a control/request queue, explicitly never polled.
Other dynamic session children/todo/diff/message/history/context/permission/question
and session-SSE routes are not selected-session evidence and are outside the poll
inventory. No undocumented `/session/current` or guessed ID is introduced.

**Closest Safe Alternative:** capture only the five documented literal list/status
candidates, conditionally rediscovered from the next run's `/doc`, independently of
the existing SSE collectors. Refuse dynamic/required/unresolved parameters; one
request per second per candidate with hard response/deadline/count/file/concurrency
bounds and private records. See the kit README for limits and the user's required
initial-session plus two-switch checklist. This is a capture mechanism only.

**Needs a decision:** an authoritative source relating the TUI's selection and
both switches to harness sessions is still absent. A single server ID, active list,
status map, idle/missing entry or SSE event is not promoted to selection or success.
No new response was inspected in V3; adapters, capabilities, fixtures and reconnect
resynchronization are unchanged. Revisit only after the user's next private capture
or a separately approved authoritative selection contract. V4 is not part of V3.

---

## Phase 2 Task 7 — user-operated evidence modes (2026-10-21)

This section adds tooling and an evidence gate, **not new observed provider
capabilities**. Historical observations above remain historical. No installed
Claude Code/Codex/OpenCode, including help/version or capture entries, was executed
by this executor. No real session/API request, private capture read, user config
or startup write, adapter/fixture/Core/Host/UI change is part of this task.

### First-prompt evidence gate

| Harness | Actual help available for interactive first prompt | Task 8 obligation |
| --- | --- | --- |
| Claude Code | Unverified: historical option summaries/headless `-p` use are not a complete TUI first-prompt help artifact | Disable `firstPrompt` until actual user-produced help is reviewed |
| Codex | Unverified: historical `-c` help summary is not first-prompt syntax evidence | Disable `firstPrompt` until actual user-produced help is reviewed |
| OpenCode | Unverified: no installed help artifact with a user-designated private path | Disable `firstPrompt` until actual user-produced help is reviewed |

Plan Step 1 conflicts with the stronger prohibition on agent invocation. The safe
implementation is user-operated help capture, not a web-derived guess. Each command
below runs exactly `<name> --help` **only when the user invokes the entry point**,
without prompt/session arguments, in a new throwaway directory with stdin disabled.
Private combined stdout/stderr is bounded to 256 KiB/5 seconds after spawn, with
owned-handle cleanup. `help.json` records limits/failure/exit; it never enables a
prompt form automatically. No observed-help claim follows from public docs.

### OpenCode permission-ask: joint evidence missing; no override mode

Official pages fetched read-only on 2026-10-21 (current documentation, not pinned
to the historically captured 1.19.3):

- [Config precedence](https://opencode.ai/docs/config/#precedence-order): inline
  `OPENCODE_CONFIG_CONTENT` is a runtime layer; configs merge, conflicting keys
  override, unrelated settings survive; managed settings have higher precedence.
- [Permissions](https://opencode.ai/docs/permissions/): `allow`/`ask`/`deny`,
  scalar/object rules, last matching rule wins; agent permissions can override
  global permissions. Documentation alone does not prove a safe replacement of
  all pre-existing nested permission/agent rules in the installed program.

Existing captured-document structure in U3/V3 establishes API GET/event/response
shapes only. It does **not** establish the relevant Config permission structure
or how inline scalar/object overrides merge with nested restrictions. Relevant
reports omit actual private capture paths; no authorized known path was available,
so no home/capture search or additional raw read was performed. Runtime preservation
and permission-ask behavior are not observed.

**Needs a decision:** obtain user-designated captured Config structure and documented
installed-compatible merge/replacement semantics before adding an override that
forces ask without weakening restrictions. **Closest safe alternative:** existing
normal `opencode.py`, no permission changes. If it auto-allows, mark permission
steps blocked. No speculative inline JSON, project/global config edit or production
permission change is introduced. Existing capability bits are unchanged; native
permission coverage for the user's current configuration remains unconfirmed.

### Codex approval evidence transport, not approval support

`codex_approvals.py` preserves normal capture's per-launch throwaway trust and notify
chain and adds `-c tui.notifications=true` only to this child. It privately records
PTY output (32 MiB/900 seconds) and complete OSC 9 byte candidates (65,536 bytes per
sequence; 1 MiB framed file). BEL and ST terminators and split chunks are supported;
oversize/incomplete/file-limit markers are explicit. This is not a production
terminal parser: variants such as OSC 9;4 are not auto-classified as approvals.
No actual approval-related OSC 9 has been observed by Task 7.

Keyboard/output relay queues are each capped at 64 KiB with nonblocking I/O.
Initial window size only; child controlling terminal and wrapper terminal/flags
have explicit ownership/restoration. EOF, input disconnect, cancellation, deadline,
storage/display failure and failed reap/restore are capture results, not harness
outcomes. macOS can discard unread tail bytes on last-slave close; missing output
cannot disprove a notification. Cleanup uses retained child handles only, bounded
wait/terminate/kill, no stored PIDs, process search or new listeners. Existing notify
callback privacy/bounds/chain and both configuration before/after comparisons stay
in effect. Normal `codex.py` does not gain this flag/PTY transport.

### Exact user commands and checklist

From the repository root, manually, not through automated validation:

```sh
# New help-only modes: run separately, return three directory paths.
python3 scripts/harness-capture/help_evidence.py claude
python3 scripts/harness-capture/help_evidence.py codex
python3 scripts/harness-capture/help_evidence.py opencode
# New bounded approval/OSC 9 mode.
python3 scripts/harness-capture/codex_approvals.py
# Existing normal modes (OpenCode is the safe permission alternative).
python3 scripts/harness-capture/opencode.py
python3 scripts/harness-capture/claude.py
python3 scripts/harness-capture/codex.py
```

The complete [kit README](../../../scripts/harness-capture/README.md) is mandatory:
Python 3.11+, existing login/default config, throwaway `work/` data only, no global
edits, no alternate bind/auth/permission workaround. Help gets no responses and no
session prompts. Codex approval checklist: trivial prompt; harmless approval request,
unfocus terminal at least three seconds then approve once; another request, unfocus
then reject; Esc during a turn; exit and wait for reports. Do not choose always or
auto-approve, or weaken sandbox/policy if no approval appears. OpenCode checklist:
trivial prompt; naturally offered approve/deny; invalid-model error; Esc; observe
initial session and two switches with three-second pauses; exit. Claude and normal
Codex keep their full existing README checklists and trust rules. Only Claude's
fresh throwaway folder has its historical manual trust exception; no login, upgrade,
other-folder trust or config-change gate may be accepted.

Raw help/PTY/OSC/callback/SSE/response/config data may contain secrets, paths, IDs,
prompts and account details. Keep all raw files private (kit directories 0700/files
0600); never paste or commit them. Return **only printed directory paths plus blocked
step/gate names**. Wait for final checksum/cleanup reports; missing/truncated/failed
reports are missing evidence, never success. Compare checksums locally, do not
auto-restore configuration. Kill/power loss cannot guarantee cleanup. No automatic
provider retry, upload or later stale-PID cleanup occurs.

### Decisions taken under standing authority / revisit

1. Replace prohibited agent help execution with user-operated bounded help evidence.
   Cost: all first prompts remain unavailable; revisit with actual user help.
2. Omit OpenCode ask override for missing joint structure/merge proof, rather than
   guess a wildcard or scalar that may change existing restrictions. Cost: current
   auto-allow permission gap remains; revisit with named authoritative evidence.
3. Keep new Codex mode opt-in, with existing notify chain; do not infer new
   capabilities from a flag or synthetic OSC sequence. Cost: approval hints remain
   unverified; revisit with a user capture correlated to pending approval.

Task 7 validation and all failed attempts are retained in the Phase 2 workspace's
`task-7-report.md` and distinct logs. Tests exercise synthetic fake-HOME pipe/PTY
peers and callbacks only; no installed provider/entry is run. Author self-review
only (subagents prohibited), not independent review or manual acceptance. Linux
compile/link is not triggered: only capture tools/tests/docs/reports change, not
Package.swift, Host, ingress or hook. Task 8 and later tasks remain untouched.

Final checks: Python **63 tests passed** (52 existing +11 new, synthetic HOME);
**14 Python files** compiled in memory without executing entries; `swift build`
exit 0; bare `swift test` **366 tests / 39 suites passed**, no test failures or
compiler warning/error. Earlier failed attempts and diagnostics are preserved,
not relabeled as passes. These checks establish tooling behavior only, not live
help, native permission prompts or Codex approval delivery.

## Phase 2 capture follow-up — 2026-10-22 (handoff §8 item 4)

The user-provided sanitized evidence now documents interactive first-prompt grammar:
`claude PROMPT`, `codex PROMPT` and `opencode --prompt PROMPT` (default TUI, not
project positional/run). The Host supports these forms with exact one-value prompt
argv, conservative ambiguity rejection and the unchanged 65,536-byte startup cap.
The design-owned launch-panel field **remains hidden**. Installed-help grammar is
not combined adapter-argument runtime proof; tests use only controlled fakes.

Codex has zero observed OSC 9 candidates and four distinct completion notify
identities: no approval capability expansion. OpenCode has one matching legacy
permission ask/reject; reject remains inputProvided, not an outcome. New summary
and optional-variant prompt shapes do not broaden normalization. Empty/busy GET
snapshots prove no outcome, selection or recovery. Permission schema presence does
not establish inline override/merge precedence; no override is added. Semantic
duplicate OpenCode completions are observed; replay and combined-click review
findings are separate and unchanged. Unestablished user steps remain UNKNOWN.

See [portable evidence, provenance, decisions and validation limits](2026-10-22-phase-2-capture-evidence.md).
The historical report body above is unchanged; its earlier first-prompt evidence
gap describes that earlier milestone, not the new Host support. No raw capture
paths/content/IDs or user configuration values were copied into this report.
