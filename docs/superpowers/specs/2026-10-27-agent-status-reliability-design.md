# Agent status reliability and observability

Date: 2026-10-27 (Australia/Sydney).

## Intent and scope

The user requested delivery of both previously proposed batches in one pass:
runtime build identity and status explanations; independent current activity and
last turn results; OpenCode TUI selection, request aggregation and snapshot recovery.
The accepted discussion supplies the design direction. Implement on a feature
branch, using native execution and test-first steps. Preserve existing terminals;
installation, service replacement, release and publication are separate actions.

## Existing constraints

- Swift 6 language mode, SwiftPM tools 6.2, macOS 26.0 minimum.
- Keep Core Foundation-only and Host free of SwiftUI/AppKit.
- Host owns PTYs and normalized state; clients consume presentation/catalogue data.
- TerminalSessionID is a terminal lifetime; HarnessSessionID is a harness conversation.
- Never derive success from silence, a missing busy entry, a disconnected stream,
  screen text or a process exit.
- Keep protocol compatibility with older catalogues and Hosts; unsupported enhanced
  features must explain their limits rather than claim they are enabled.
- No new third-party dependencies or global user configuration writes.
- Source identifiers, comments and committed documentation are English.

## Architecture

Retain the existing Host and adapters. Add optional, Codable status evidence and
last-result fields to the shared catalogue, plus runtime identity in Host hello.
An authenticated, launch-scoped OpenCode TUI bridge supplies selected-conversation
snapshots. The Host validates attribution and sequence before applying them.
The existing SSE observer remains the fallback and outcome source for legacy v1.
Only one source controls current OpenCode activity at a time.

### Runtime identity

Hello includes optional version, build, source commit/dirty state and a status
implementation revision. Capture identity at service startup, not on each request.
Read signed-bundle provenance when available; development/unknown identity is
explicit, never guessed from a checkout. Existing protocol version and generation
remain transport compatibility and lifetime markers, not build versions.

Expose identity through TerminalHost with a default nil implementation. The UI
shows its own identity and the connected Host identity, and identifies old or
unknown status implementations without terminating any sessions.

### Current activity, last result and evidence

Preserve the existing public agent status for compatibility. Add a separate last
turn result (session, outcome ID, result, completion time and duration). Starting
new work changes current activity while retaining that result. A session switch
clears another session's result. Snapshot idle only updates activity; it cannot
invent a completed result or a completion notification.

Status evidence is structural: source, observation time, selected/bound identity,
event/reason codes, pending request count and last ignored-report reason. Never
include prompt text, tool arguments, credentials, model output or raw payloads.
Repeated housekeeping must not reset an already running turn's start time.

### OpenCode bridge and launch isolation

Generate a dependency-free JavaScript module and TUI configuration in the existing
private per-terminal runtime. OPENCODE_TUI_CONFIG selects the generated overlay
only for the launched command. Preserve an existing explicit TUI configuration's
settings and plugin entries, including JSONC comments/trailing commas on input.
Do not edit HOME, project configuration or global plugin directories. Unsupported
or unreadable overlays fail closed with an explained SSE-only fallback.

A fresh bridge ID is generated for each invocation, installed in its private
launch receipt and announced with the harness start. Bridge reports must carry
that ID, protocol revision, monotonically increasing sequence, selection generation
and a bounded normalized snapshot. Old invocations and reordered reports cannot
take over the terminal. Separate plugin ingress from unverified raw OpenCode SSE.
Use the existing same-user Unix status ingress through muxhaven-hook, with bounded
process timeouts and no inherited terminal handles.

The v1 `tui(api)` entry and v2 `setup(api)` entry normalize their different SDKs.
Observe actual TUI route selection, parent relationships, busy/retry/idle and
execution events, permission/question/form requests, cancellation and deletion.
Selection changes cancel older hydration, increment a generation and invalidate
queued reports, including A -> B -> A. Only the current owned subtree contributes.
An unrelated root never alters current state. Child completion never completes
the root; child requests contribute waiting state.

### Requests, snapshots and recovery

Represent pending requests as a set keyed by request kind and request ID, with
owning session and optional tool identity. Answering one cannot clear its siblings.
Fetch startup/reconnect status and request snapshots while retaining deltas; apply
the deltas over the snapshot before publishing it. Validate terminal tool state to
exclude requests left behind by an aborted tool. Unknown/incomplete snapshots
cannot produce authoritative idle. Reconnect may recover working/waiting/idle,
but cannot reconstruct a success missed during the gap.

Bridge heartbeats renew monitoring health; disposal or lease expiry removes bridge
authority and reports monitoring loss. A validated fresh snapshot restores health.
No timeout itself means idle or success. Keep the last result as historical data.
Root completion and background activity are distinct: pending requests and active
descendants prevent an unqualified completed badge; display background activity
separately when the root has ended.

### Compatibility and UI

Keep optional fields decodable from existing session stores and hello messages.
Status popover explains current activity, last result, evidence, session identity,
pending requests and monitoring health. Settings shows App/Host versions and status
implementation compatibility. Localize user-visible copy in English and Simplified
Chinese. The existing explicit Host-update confirmation remains the only action
that can replace an active service.

## Validation and acceptance

Test first: legacy Codable input, build mismatch, result preservation, turn timing,
snapshot idle without success, root/child isolation, multiple requests, replies and
cancelled tools, stale/foreign bridge IDs, duplicate/out-of-order reports, selection
changes, snapshot/event races, failed delivery, disposal and reconnect.

Run JavaScript integration tests against SDK-shaped v1/v2 fakes and the real bridge
module. Run Swift tests through production ingress/router boundaries. Verify generated
launch artifacts and preservation of user configuration using private fixture files.
Run the complete native Swift suite serially, swift build, swift build --product
MuxHavenMac, native source-inventory and relevant packaging checks. Exercise real
OpenCode in a disposable HOME/project with no paid provider requests where possible.
Document exact supported versions and any acceptance limits; fixture success alone
does not establish real TUI compatibility.

## References

- herdr OpenCode TUI bridge and tests:
  https://github.com/herdrdev/herdr/tree/master/src/integration/assets/opencode
- herdr centralized authority: https://github.com/herdrdev/herdr/blob/master/src/terminal/state.rs
- cmux lifecycle notifications: https://github.com/manaflow-ai/cmux/blob/main/Resources/opencode-plugin.js
- OpenCode v1.19.4 config loading: https://github.com/anomalyco/opencode/blob/v1.19.4/packages/opencode/src/config/tui.ts

These are design references. Implementation is native to MuxHaven's existing
boundaries, with no assumption that upstream fallback idle proves success.
