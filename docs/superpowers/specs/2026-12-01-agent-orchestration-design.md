# Agent orchestration (implementation design)

Date: 2026-12-01

Status: implementation design. Implementation, packaging and acceptance are
tracked separately; this note is the contract, not evidence of completion.

## Scope and ownership

Add a local, Host-owned orchestration family: one main Claude Code agent and direct
OpenCode child agents. The main is the only agent that talks to the user; children
work in disjoint directories and report through the Host. The feature is
same-Host, same-UID and macOS-only.

- `SessionRecordID` is the stable identity. A main record is the family root; a
  child record stores its `parentID`. A Host may hold multiple families, each with
  exactly one main; `AgentFamilySnapshot` exposes `mainIDs`, `AgentChildStatus` and
  notices read-only.
- The Host owns membership, the current terminal/provider binding, the event queue,
  claims and notices. Core carries typed values; views and the main never parse
  provider payloads.
- A binding is a main `TerminalSessionID` plus generation, or a child OpenCode
  conversation surface plus terminal/generation. The Host resolves a record's
  current binding on every command and rejects a stale target.
- Children receive no orchestration credential, prompt or helper path, so they
  cannot command siblings or spawn further agents.
- This is a same-UID trust model, not a process sandbox. The credential scopes
  accidental cross-family commands; it is in the main's process environment, so a
  same-UID process can read it. No claim is made against a hostile local process.

Non-goals: V2 mobile/browser work, cross-Host orchestration, grandchildren, direct
terminal keystroke injection, raw PTY/transcript delivery, global/project
configuration edits, and changing the local agent-messaging transport.

## Persistence and binding

Extend the managed `SessionStore` catalogue with Host-owned family/member, event
and notice rows. Do not put orchestration state into user `SessionMetadata`, a
launch spec or a recovery descriptor.

- Persist family/member record IDs, parentage, role and current binding. Persist
  events with a stable event ID, child record, typed kind, observation time,
  detail/request/result, binding and resolution state. Persist notices with kind,
  exact request ID when applicable, message and creation time.
- Never persist raw terminal bytes, prompts, transcripts or unbounded provider
  payloads. `AgentChildStatus.recentMessages`, `pendingRequestDescriptions` and
  `changedFiles` are bounded Host summaries, not a transcript or completion
  evidence.
- Bound event/notice retention per family. Prune resolved rows oldest first; do not
  silently drop unresolved rows.
- An OpenCode surface replacement updates the record's current binding without
  changing its family identity. Old events remain history and cannot authorize
  control of the new surface.

## Host capability and wire

- `HostHello.agentOrchestrationRevision` and
  `HostRuntimeInfo.agentOrchestrationRevision` are exactly `1` when supported.
  Advertising is opt-in through `AgentOrchestratingHost`; `TerminalHost` defaults
  throw `AgentOrchestrationError.unsupported`. The RPC server checks the negotiated
  revision and forwards only to a conforming Host. Typed orchestration failures use
  `agentFailure`, never a completed result or timeout.
- `createAgentMain(AgentMainLaunchRequest, revision)` returns
  `session(TerminalSession)`. The client supplies only the working directory and
  optional first prompt; the Host owns the executable, title and launch arguments.
- `agentCommand(AgentCommand, credential, revision)` returns a typed
  `AgentCommandReply`. The credential binds the caller to one main and its owned
  children; the request ID is the operation identity, including retries.
- `agentUI(AgentUIRequest, revision)` returns `agentFamily(AgentFamilySnapshot)`.
  It supports a snapshot, acknowledging a notice and returning control for one
  child.
- A GUI typed send must acquire the child's existing input/control grant before
  dispatch. Acquisition failure delivers nothing; `returnControl` releases agent
  control but is not a send.
- The helper uses the existing local Host RPC socket. `MUXHAVEN_AGENT_SOCKET`
  carries that existing path. Do not add a separate agent listener, socket or
  framing layer, and do not reuse or modify the local agent-messaging transport.
- An App preflights hello. A missing revision produces existing update-Host
  guidance and sends no agent frame; rebuilding the GUI does not upgrade a running
  Host. A revised Host keeps serving older Apps unchanged.

## Main launch and scoped helper

- Keep the private `claude-settings.json` hooks-only; do not read or edit user or
  project Claude configuration. Append the packaged
  `ClaudeAgentOrchestrationPrompt` with `--append-system-prompt`. Reject conflicting
  user launch options; options after `--` are prompt text. The prompt resource must
  ship in the `MuxHavenIngress` bundle used by the app and Host runtime.
- `ClaudeAgentOrchestrationLaunch` is ephemeral. It carries a fresh credential, the
  existing Host RPC socket path and an optional absolute `muxhaven-agent` path. It
  is never `Codable`, never enters a launch spec, catalogue record, preference or
  recovery, and is created immediately before each main start or restore.
- `MUXHAVEN_AGENT_CREDENTIAL` is the rotated credential;
  `MUXHAVEN_AGENT_SOCKET` is the existing Host RPC socket; `MUXHAVEN_AGENT` is set
  only when a bundled helper path exists. The credential never appears in argv,
  generated settings or files, is invalidated when the main ends or the Host
  generation changes, and is stripped from inherited, saved, conversation and child
  environments.
- The scoped CLI whitelist is the helper grammar plus the Host command enum:
  `spawn`, `send`, `answer`, `permit`, `stop`, `list`, `status`, `wait` and
  `notify-user`. `acknowledgeEvent` is helper-internal. Unknown verbs and operations
  fail closed; there is no general input, attach, terminate or arbitrary filesystem
  API for the main. The helper resolves `muxhaven-agent` from `MUXHAVEN_AGENT` or
  `PATH`, never from user configuration.

## Child events and independent OpenCode watch

- `spawn(directory, task)` creates one Host-owned child through the existing
  OpenCode conversation surface path in that absolute directory, binds the record
  and sends the initial task. The Host owns the executable, protocol and lifecycle.
- The Host watches each child's OpenCode conversation and tab attention
  independently of any App attachment or visible selection. It uses the existing
  generation, sequence, completeness and request-identity checks; a gap or
  incomplete snapshot produces no completion and no fabricated wait.
- Derive `waiting`, `completed`, `failed` and `attention` from accepted structured
  observations and `AttentionTransition` semantics: map waiting for input to
  `waiting`, preserve outcome identity and attention-sequence deduplication, and
  never turn idle, silence, SSE loss, a monitoring gap or a process exit into
  success. A `permission` event is a distinct exact pending request, not a second
  parse of provider text.
- Stamp each event with the child record and current binding. Discard stale,
  duplicate or reordered observations. The stored event has a stable event ID and
  no claim ID; a claim ID is minted per delivery.

## Wait, claim and ACK

- `wait` selects the oldest unresolved event for the caller's family, creates an
  exclusive claim with a stable claim ID and bounded expiry, and returns the stable
  event ID and typed payload. Concurrent callers cannot receive the same claim; a
  bounded timeout returns `timedOut`.
- The helper writes one complete JSON object to stdout, flushes it, then sends
  `acknowledgeEvent(eventID, claimID)`. ACK is a delivery receipt only: it makes
  the delivery terminal and prevents reassignment. It does not treat a failure or
  cancel its escalation.
- ACK is idempotent for the same live claim and family. A stale or foreign claim
  changes nothing. Acknowledged events are never reassigned or re-delivered, even
  across a rebind.
- Only an unacknowledged claim expires and becomes recoverable. Expiry permits the
  same event ID to be claimed again; an unseen claim can return after a Host
  restart, and the only duplicate-delivery window is after stdout was printed but
  before ACK. A stale claim ID cannot redeem a different event.
- Targeted failure handling is separate from ACK: a successful targeted `status`
  or successful targeted control (`send`, `stop`, `answer`, `permit`) treats that
  exact failure and cancels its unhandled escalation. A command that fails or is
  refused by the Host treats nothing. ACK alone never counts as handling a failure.

## Permission, form and takeover

- The restrictive fail-closed gate applies only to agent callers. An agent may
  grant only a single-use `.once` decision for the exact live pending request and
  only for the read-only actions `read`, `glob`, `grep` and `list`. `.always`,
  malformed requests, command execution, file mutation, version-control,
  network/external and cost actions are gated; rejection is still delivered for
  the exact request. Agent grants never use `.always`.
- The hard gate is only the exact pending permission request. `approvalRequired`
  names that request; it is not a child-wide or family-wide approval. A form answer
  is exact, bounded and data-only but is not a permission hard gate.
- `permit(child, requestID, allow|reject)` and `answer(child, requestID,
  answers-json)` are scoped to that child, exact request and current binding. The
  Host rechecks ownership, pending identity, selected surface and user control
  before dispatch; the client rechecks after the live read and maps provider 404
  to stale, never success.
- The GUI direct-answer path is unchanged and is outside the agent gate. It keeps
  its existing `allowAlways` behavior; the agent gate neither blocks nor narrows
  GUI `.always`. The user may answer directly or `returnControl`; while a child is
  user-controlled, agent commands fail with `userInControl`.
- The agent `.once` grant and the GUI direct answer are the only exemptions from
  the restrictive gate; neither creates a reusable permission. No generic allow,
  wildcard rule, rule write or simulated TUI keystroke is permitted.
- Targeted controls keep wire operation identity. A duplicate in-flight attempt is
  refused; a completed result replays to an exact retry rather than granting or
  sending twice.

## Notices, notifications and failure

`AgentNotice` has exactly three user-facing kinds; routine child activity never
creates one:

- `userRequested`: the main's `notify-user` posts immediately, for one final
  outcome or one hard gate.
- `approvalRequired`: an exact pending permission request needs a decision. It is
  the only hard gate and is never auto-answered.
- `unhandledFailure`: a child failure remains unhandled for 10 minutes. ACK does
  not start, stop or resolve this timer. A successful targeted status or targeted
  control for the exact child treats the failure and cancels the notice; failure
  is never inferred from idle, disconnect, a monitoring gap or silence.

The main's exact permission/direct question and failed result enter the existing
notification path immediately. Its generic `waitingForInput` is suppressed while
it has active children. Child waiting/completed/attention events go only to the
main's queue and do not notify the user. Existing visibility, mute, Dock badge,
unread and historical-result rules still apply.

## Recovery, transfer and sequencing

- Within one Host, reconnect, terminal replacement or OpenCode rebind retains
  family/member IDs and unresolved event IDs. Only unacknowledged claims expire
  and recover; acknowledged deliveries remain acknowledged. A Host restart expires
  unacknowledged claims and invalidates the old main credential; a relaunched main
  gets a new credential. A terminal that did not survive is interrupted with no
  synthetic completion.
- Cross-Host record transfer may move an ordinary session record, but not
  orchestration role, family membership, credential, queue, claims, pending
  approvals or control. The target treats it as an ordinary record; orchestration
  requires a new main launch. No credential or control crosses a Host boundary.
- Orchestration does not change the existing local agent-messaging transport,
  framing, socket lifecycle, delivery rules, OpenCode GUI veto, Claude FIFO/Stop
  exception or generated skills. Peer messaging remains available between
  ordinary terminals. V2 mobile/browser and cross-Host orchestration are out of
  scope.

## Validation plan

Implement test-first with Swift Testing, fakes only at external boundaries and
disposable state; no result is claimed here. Cover revision gating and old-Host
refusal; create/command/UI request identity; launch prompt/credential/socket
handling and environment stripping; stable event IDs, exclusive claims,
unacknowledged expiry and same-ID recovery, idempotent receipt-only ACK and
no reassignment; exact pending permission, `.once`-only agent gate, GUI
`allowAlways`, user control and form exactness; failure treatment by targeted
status/control and 10-minute escalation; independent OpenCode watch without an
attachment; same-Host rebind and cross-Host credential/control refusal. Real
provider and physical acceptance remain later gates.
