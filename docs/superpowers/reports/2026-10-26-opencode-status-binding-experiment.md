# OpenCode status binding and turn-order experiment

Date: 2026-10-26, Australia/Sydney.

## Outcome

The isolated experiment confirms two independently reproducible false-completion
paths in the existing monitor:

1. A child/subagent user message replaces the root conversation binding. Its
   completion is then displayed while the root conversation remains busy.
2. In one root conversation, a second prompt can arrive before the first prompt
   finishes. The first result marks the conversation completed even while the
   second prompt is still being processed.

Filtering child sessions alone does not address the second path. The implementation
needs verified session identity, user-message/assistant-parent correlation, and
ordered, duplicate-aware handling of completion and inactivity observations.

This report records an experiment, not a product fix or release acceptance.

## Scope and method

- Source baseline: `78429d83fe293c07020f45bf777a9d3438d640a8`.
- OpenCode executable: **1.18.35**; SHA-256
  `8c3c351b138cfe35905ab11846a1373f1beea590aee7eda412fb765b72c79d82`.
- One successful headless-server round and three rounds through an actual
  OpenCode TUI in an owned PTY. The TUI's own loopback API submitted the prompts;
  no visual selection or keyboard-input acceptance is claimed.
- Every invocation used disposable HOME, XDG, configuration, cache, state and
  working directories, `--pure`, an explicit loopback hostname, and a local
  OpenAI-compatible provider returning synthetic responses. The configured model
  and small model both used that provider.
- Each round exercised a normal response, another prompt in the same root,
  two real `task` tool subagents, another root conversation, and two prompts
  submitted while the first was in flight.
- The provider held the root's final response after the children finished. At
  that checkpoint, the real `/session/status` response still reported the root
  as `busy`.
- The event collector retained event/message/session metadata and projected tool
  state, rather than terminal text or provider request bodies. Parser replay
  fixtures replace assistant filesystem paths with synthetic values.
- Existing user sessions, configuration, the installed app and the formal Host
  were not operated on or changed during this experiment.

The first headless attempt failed because the throwaway probe's loop variable
shadowed Python's `round` function. That attempt is retained and excluded from
all successful-run counts and protocol conclusions.

## Observed protocol behavior

### Session identity can be checked using the same instance

The installed `/doc` describes `GET /session/{sessionID}`. For all **24** sessions
in the successful runs, querying after the first user-message event returned
HTTP 200, the requested ID, and the expected working directory. All eight child
sessions returned the correct session-level `parentID`; all 16 roots omitted it.
The largest measured first-message lookup duration was **269.271 ms**. This is an
observation, not a latency guarantee or a production timeout recommendation.

The corresponding `session.created` observations also carried the child relation.
Their presence in this trace does not justify depending on receiving historical
creation events after a late subscription. A lookup remains necessary when
classification is unavailable.

An unknown, synthetic session ID returned HTTP 404. A failed lookup is not proof
that a session is a root. Root classification must validate a complete expected
response, including ID and scope, rather than merely noticing a missing parent.

`Session.parentID` names a parent **session**. `AssistantMessage.parentID` names a
parent **user message**. They serve different purposes and cannot be substituted.

### Message identity is needed for turn tracking

The runs contain **32 distinct user messages and 96 user-message updates**.
Summary updates repeat existing message IDs, including after assistant completion.
They are not new submissions and must not restart a completed turn.

All **32 distinct assistant messages with a completed timestamp and `finish: stop`**
reference a captured user message in the same session through their `parentID`.
The traces also contain repeated completed-message updates.

For each queued-prompt scenario, the second user message precedes the first
assistant's completed `stop` update. The first result therefore cannot establish
that the whole conversation has finished its outstanding work.

### Busy does not always mean another turn has started

For **28 of 32** distinct stop results, the next two status observations for the
same session are `busy`, then explicit `idle`. The remaining four are the first
results in the queued-prompt scenarios: their next two status observations are
`busy`, `busy`, with another response still pending.

Consequently, removing the existing post-completion filter wholesale would
misinterpret real housekeeping. Keeping its current session-wide latch would
continue to conceal queued work. Neither output silence, transport EOF nor
absence from the busy map establishes success.

## Replay against unchanged production code

An isolated Swift executable compiled the actual, unchanged `OpenCodeAdapter`,
`OpenCodeMonitor`, `SSEDecoder` and identifier validation source. It used the Core
module built during this diagnosis and a launch-only shim; no launch method was
called. URLProtocol supplied the recorded event payloads to the real URLSession
streaming/monitor path. No production parser or monitor logic was substituted.

All **eight** recorded busy checkpoints reproduced false completion:

| Checkpoint | Cases | Actual OpenCode observation | Existing monitor result |
| --- | ---: | --- | --- |
| Children finished; root final response held | 4 | Root busy in HTTP status snapshot | Completed, bound to child |
| Second prompt pending after first result | 4 | Root busy in ordered SSE status | Completed, bound to correct root |

Replay stops before transport-loss handling when inspecting the erroneous state;
stream EOF is not used as evidence of task completion.

## Throwaway policy experiment

A separate Python state model evaluated the proposed decisions against the
recorded traces. It is deliberately not a MuxHaven implementation.

The model:

- Classifies binding candidates using verified metadata and excludes children.
- Accepts each user-message ID once and associates assistant outcomes with the
  latest submitted user message in the bound root.
- Holds a matching stop result as a completion candidate until an explicit idle
  observation, preserving working status through queued work and housekeeping.
- Deduplicates event/result identities and keeps recovery identity on the root.

All eight busy checkpoints remain Working with the correct root/recovery ID.
Both complete traces end Completed. Additional replay checks cover duplicate
traces, ordered replay after a delayed identity decision, failed classification,
and mismatched identity responses: **18 model checks passed** in total.

The delayed-decision check buffers a recorded trace before resolving identity; it
does not test a real HTTP timeout, cancellation, bounded-buffer implementation or
production actor reentrancy. Failed/mismatched identity decisions are injected
into the model. Only the unknown-ID 404 was exercised against the real endpoint.

## Consequences for implementation

1. Treat a user-message observation as a binding candidate. Validate session ID,
   root/child relation and scope before publishing binding or recovery metadata.
   Unknown metadata must not authorize a new binding or a success result.
2. Keep OpenCode message identities in the version-specific observation path.
   Repeated user summaries are not new turns; an older prompt's result cannot
   complete work submitted later.
3. Replace the current broad conclusion latch with ordered turn-aware handling.
   Matching stop plus explicit idle is supported by these 1.18.35 samples;
   housekeeping busy alone neither proves a new turn nor justifies ignoring
   later, independently identified work.
4. Preserve event ordering while identity lookup is pending. Bound memory,
   cancellation, stale-generation results, metadata failures and every ingress
   path require implementation-level regression coverage.
5. Keep status and recovery identity consistent. Existing saved child identities
   require revalidation; do not silently infer the selected TUI conversation.

## Evidence, cleanup and limits

Private local artifacts are in the ignored directory
`.superpowers/experiments/2026-10-26-opencode-status-binding/`:

- `manifest.json`, `openapi-selected.json`, and the throwaway experiment scripts.
- `run-20261026-034051-serve/`: excluded probe failure.
- `run-20261026-034129-serve/`: successful server round, 12 checks.
- `run-20261026-034241-tui/`: three successful TUI rounds, 28 checks.
- `analysis.json`, `production-replay-results.json` and
  `policy-model-results.json`.

All three retained experiment-process handles were stopped and reaped. Both
successful runs closed their local provider listeners. Disposable data and
metadata evidence remain for review.

No production Swift source was modified. The isolated Swift replay compiled and
ran successfully; the complete repository test suite and app build were not run
for this documentation-only result. There is no claim that the installed app is
fixed, that native UI status acceptance passed, or that future OpenCode versions
share this protocol. Real provider behavior, general permission/question flows,
reconnect recovery and selection without a submitted prompt remain outside this
experiment.
