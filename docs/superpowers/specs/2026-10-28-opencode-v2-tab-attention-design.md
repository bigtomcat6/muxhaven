# OpenCode v2 tab attention and navigation

Date: 2026-10-28 (Australia/Sydney).

Status: historical attention-only scope, previously approved in conversation.
The current feature design is [OpenCode 2.2.0 native window tabs](2026-10-28-opencode-native-tabs-design.md),
which adds a native top strip and guarded plugin-only hiding. Use that revision
for future implementation. No product implementation or live acceptance is
claimed by this document.

## 1. Agreed outcome and scope

Keep exactly one sidebar entry for each Host-owned OpenCode terminal. Detect
permission and input-form requests in every currently open native TUI tab, display
Needs you on that one entry, and navigate to the requesting conversation when the
user clicks the entry, invokes Command-J, or opens an attention notification.

When several requests are pending, select the oldest observed request. Viewing a
terminal, selecting a tab, typing, or acknowledging an unread notification does not
resolve a request. Only attributed provider evidence resolves it. Background
requests update attention without moving the current TUI route automatically.

The delivery includes root conversations and their verified child sessions. It
does not add sidebar children, a second tab strip, tab editing, transcript access,
new terminal views, or background-tab completion notifications. Existing selected
conversation activity, turn results, recovery identity, PTY ownership and terminal
control grants retain their separate meanings.

## 2. Source baseline and upstream contract

The document is authored from checkout `1345ba3`, whose product code predates the
v2 integration. Read-only inspection found the newer local integration baseline
`258312a`, including `bf336ff` (v2 compatibility), `d9604ec` (first-turn evidence)
and `258312a` (2.2.0 support). Implementation must start from a reviewed baseline
containing those changes, rather than reimplementing v2 in this older checkout.
These source observations do not identify the currently running App or Host.

The upstream plugin contracts at both
[2.1.4](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/plugin/src/tui/context.ts)
and
[2.2.0](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/plugin/src/tui/context.ts)
expose `ui.tabs.enabled()`, `list()` and `focus(sessionID)`, plus
`ui.router.current()` and `navigate(destination)`. Tab entries identify root
sessions and expose active, busy, attention and unread projections. These flags
do not provide request identities or prove successful execution.

The native
[tab store](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/tui/src/context/session-tabs.tsx)
can persist tabs in global or working-directory scope. A listed tab establishes
that this TUI presents that conversation; it does not establish exclusive process
ownership or authorize attributing that conversation's execution to this launch.

Retain the baseline's exact supported-version allowlist, PID check, launch-scoped
configuration and upstream event freshness checks. Missing tab APIs disable this
extension while preserving the existing selected-conversation integration. Tabs
disabled in OpenCode use the existing selected-session/family scope. Other v2
releases require separate verification.

## 3. Chosen approach and ownership

Use a separate, launch-scoped attention projection alongside the existing
selected-conversation state. Rebinding the tracker to each background tab would
change recovery targets and turn history; a single aggregate activity without
request identities would not support accurate navigation or removal.

| Owner | Responsibility |
| --- | --- |
| Ingress bridge | Enumerate native tabs, verify ancestry, reconcile requests and execute an explicitly requested native navigation. |
| Core | Foundation-only attention values, request identities, target ordering and versioned structural messages. |
| Host | Validate reports, maintain attention timestamps, publish catalogue summaries, authorize and confirm navigation. |
| Mac app | Keep one row, display aggregate attention and route explicit user actions through the Host. |

The bridge observes the union of the current real session's root and all roots
returned by `ui.tabs.list()` when tabs are enabled. It verifies each root and its
family before accepting requests. Home and the native `dummy` placeholder do not
invent a conversation; existing open tabs remain observable while Home is shown.
An unlisted, unrelated server session is outside scope. A freshly confirmed tab
removal removes that root from this projection unless it remains the selected
root; this neither cancels its work nor resolves its native requests.

This deliberately expands attention observation beyond the selected root. It does
not expand the authority for turn results, execution starts or recovery metadata.
Keep the first-turn buffering and durable replay protections from `d9604ec`.

## 4. Attention reports and reconciliation

Extend `OpenCodeBridgeSnapshot` with an optional, versioned `tabAttention` block
in v2 report revision 3. Keep the selected root's existing fields separate. The
new block contains a scope generation, enumerated root IDs, verified structural
session ancestry, pending request identities and an independent completeness
flag. Every request contains its kind, native request ID, owning session ID and
verified root ID. It contains no prompt text, form fields, permission arguments,
session titles or transcripts.

The request key is `(bridgeID, kind, requestID, ownerSessionID)`. Scope generation
changes when tab membership changes, independently of selection generation.
Switching A -> B -> A must not recreate pending-request ages or clear other tabs.
Validate the complete block before advancing its cursor; the selected-state and
attention projections can be incomplete independently.

Subscribe before hydration. For newly admitted roots, reconnects and relevant
membership changes, reconcile native permission/form lists for the verified
families, merging bounded event deltas over the fetched snapshot. Undefined or
failed lists are incomplete evidence. A reply or cancellation observed during a
fetch cannot be undone by its late result. Durable gaps and stale upstream
transport invalidate completeness under the existing v2 rules.

Keep the baseline bounds: at most 128 unique sessions across both projections,
128 pending requests in total, 512 buffered deltas, the existing payload ceilings,
and the existing heartbeat/lease limits. Hydration is membership/event/reconnect
driven; it does not fetch every conversation on each route poll. Exceeding a bound
reports incomplete monitoring rather than presenting a truncated set as complete.

Host timestamps each newly verified request with its first-observed time and an
internal monotonic admission order. Replayed events, list refreshes and selection
changes preserve both. Requests first discovered in one hydration batch tie-break
by `(rootID, ownerSessionID, kind, requestID)`. The oldest pending request determines
the terminal's attention time; after its removal, the next oldest takes over.
This is observed age, not a claim about an unavailable provider creation time.

Fresh complete reconciliation may remove a request absent from its native list.
Explicit reply/cancel events remove only their matching attributed request. A
confirmed session deletion or scope removal retires only that session's targets.
An incomplete report preserves last-known pending requests as stale, marks
attention monitoring degraded, and disables automatic tab navigation until fresh
evidence returns. It never converts lost monitoring into a resolved request.
Retain Needs you for last-known pending requests with the existing degraded
monitoring indication; details must identify that their current state is unverified.

## 5. One-row status, read state and notifications

Publish an optional `OpenCodeAttentionState` on `TerminalSession`: bridge identity,
scope revision, selected session, monitoring completeness, pending targets and the
oldest observed time. This is live launch state; do not persist it as a recovery
descriptor. Host loss/restart requires fresh bridge evidence. Old saved catalogue
records must not manufacture live pending requests.

The row and status details give verified pending attention precedence over the
selected conversation's ordinary activity. Thus A may remain Working internally
while B makes the terminal display Needs you. Once the last pending request is
resolved, the display falls back to the current selected-conversation state.
The status popover can show the existing pending count and monitoring explanation;
no new conversation list or required count badge is added to the sidebar.

`NeedsYou` considers this projection independently of selected-session staleness,
terminal input and `ReadState`. Acknowledging what the UI has shown can clear
existing unread outcomes or hints, but cannot clear pending permission/form
requests. Aggregate group and Dock counts still count terminals, not requests.

Notification transitions identify new request keys even when the terminal was
already waiting. Apply the existing grouping, mute and coalescing policy and avoid
emitting two notifications for one request through both the old and new paths.
A terminal window being key is insufficient to suppress a background-tab request.
Treat a request as visible only when this terminal is shown in the key window and
the actual selected session is the request's owner. Unknown visibility remains
unseen. A later tab switch does not itself generate another notification.

Notifications retain the terminal identity and optional launch-scoped target
identity. On click, revalidate against current pending requests: use the original
target if still valid, otherwise the oldest current request in that notified
terminal. With none remaining, simply open the terminal. Combined notifications
retain the existing oldest-terminal policy, then select that terminal's target.

## 6. Explicit navigation and command transport

Unify sidebar row activation, Command-J and notification activation in an app-side
attention-opening action. Plain terminal navigation without a pending request
retains the native route. Handle a repeated click on an already selected row;
selection-binding changes alone do not cover that interaction.

The action opens/attaches the terminal, obtains its existing controlling attachment,
and asks the Host to focus the validated attention target. Read-only attachments
use the existing explicit Take Control flow; tab navigation must not bypass it.
Do not steal input control as a side effect of a notification click.

Existing status ingress is one-way and closes each bounded report connection.
Add one narrow Host-owned local Unix control listener for this feature, sharing
the existing private runtime directory and socket-safety utilities. Each supported
bridge maintains one connection for the invocation, rather than adding filesystem
polling or a process per tab. The concrete need is immediate Host -> TUI focus
delivery; status heartbeats alone would defer a user click by up to five seconds.

Use a fixed short socket name `b` in the owning ingress runtime. Pass its derived
path through a launch-only environment value. The bridge never supplies an
arbitrary path for the Host to connect to. Preserve directory ownership/mode,
no-follow creation, filesystem identity rechecks, same-UID socket peer validation
and identity-pinned cleanup. The Host owns the listener and accepted descriptors;
the plugin owns its connection and disposal. There is no TCP endpoint.

The control protocol is revision 1 with bounded length-prefixed JSON frames, at
most 4 KiB each and 32 admitted peers. Require a complete handshake and each
started frame within 250 ms. Idle connections follow the existing 15-second live
bridge lease rather than a partial-frame deadline. A handshake supplies terminal
and bridge IDs; accept it only for that terminal's current verified v2 launch and
advertised navigation capability. The channel accepts only handshake/receipts from
the plugin and focus/cancel messages from the Host. Connection loss disables
navigation but need not invalidate independently healthy status observation.
Reconnect may be attempted on the existing status heartbeat; do not add a retry
worker or replay a failed focus automatically.

Add a capability-gated Host operation carrying the controlling attachment,
terminal, launch, scope revision, request key and unique command ID. Permit at
most one pending focus per terminal. A command targets a particular request;
neither side may silently replace it with a different request after dispatch.
The Host validates current control, fresh pending membership and launch identity
before sending. The bridge rechecks those facts immediately before navigation.

For root requests, call native `ui.tabs.focus(rootID)` when tabs are enabled. For
a verified child request, focus its root tab and navigate to that child's session
through `ui.router.navigate`. With tabs disabled, navigate directly within the
verified selected family. Return failure if the root tab was closed; `focus` must
not implicitly reopen a removed tab after a stale click.

A successful API return is not confirmation. The bridge confirms the exact
observed route plus command ID in a subsequent report/receipt, and the Host
requires that command's confirmed selection before returning success. Use a
two-second end-to-end deadline. Include an increasing command sequence per bridge
and retain only the current command's disposition: its duplicate returns that
disposition without navigating again, and an older sequence is rejected. A newer
explicit action cancels the earlier pending
action; leaving the terminal, detaching, losing control, ending the launch or
changing Host generation cancels it as well. Recheck cancellation before applying
navigation. Discard late receipts and do not auto-advance after a reply: the next
user action selects the next waiting request.

If a request is resolved before dispatch, recompute once from fresh Host state.
If it disappears after dispatch, report the target as no longer pending without
switching to another target. If timeout occurs after native navigation may have
started, report navigation as unconfirmed; keep following the real route and do
not reverse it or retry automatically. Never synthesize terminal keystrokes or
answer a permission/form to achieve navigation.

## 7. Compatibility, failure handling and privacy

Advertise optional `openCodeTabAttentionRevision = 1` in Host hello/runtime info
and require it before sending the new Host operation. Preserve wire version 1,
the existing launch capability, v1 snapshots and baseline v2 revision-2 handling.
Absent attention fields mean unavailable, not an empty proven request set.
The new Host accepts legacy selected-only bridges without advertising multi-tab
coverage for those terminals; a new bridge falls back to the legacy snapshot
format when its handshake cannot negotiate this feature.

A new app attached to an older Host opens terminals normally and explains that
multi-tab attention/navigation requires an updated Host. Unknown request enums
must never be sent to an old Host. Existing shells, retained terminals, input,
resize and attachments remain usable. No automatic Host replacement, process
termination, global plugin/configuration changes, installation or release is
authorized by this design.

Keep Core free of process and UI ownership; keep all mutable terminal/bridge state
on its existing Host queue. Socket operations and hydration remain off MainActor.
Every connection, task and waiter has cancellation and cleanup ownership. Surface
navigation failures through existing app error presentation with English and
Simplified Chinese Strings entries. Expose sanitized identities and failure
categories rather than private request payloads.

## 8. Verification and acceptance

Use regression-first tests through the production bridge, reducers and Host paths.

| Layer | Required cases |
| --- | --- |
| Scope and requests | A selected/B waiting; multiple roots and child requests; Home/new-session transition; disabled tabs; unrelated server traffic; shared persisted tabs; same conversation in two independent TUI launches. |
| Ordering and races | Oldest observed first; stable ties; A -> B -> A; reply during hydration; late old-scope snapshots; duplicate/reordered durable events; membership changes; deleted parents; overflow; transport loss and fresh reconciliation. |
| Display and attention | One sidebar row; background request precedence; last request removed; typing/mark-read do not clear requests; group/Dock counts remain terminal-based; second request while already waiting. |
| Navigation and control | Row click including already-selected row, Command-J and notification; exact root/child destination; resolved/closed target; stale launch/scope; duplicate command; failed focus; unconfirmed timeout; cancellation; read-only/other-client control. |
| Transport and compatibility | Frame/peer/deadline bounds, same-UID admission, invalid handshake, cleanup and reconnect; old Host and old bridge; independent status/control-channel loss; local and service clients. |
| Regression | Selected-root result/recovery binding, first-turn buffering, replay deduplication, v1 integration, terminal attach/detach/focus/resize and preservation of active tasks. |

Run the full Swift tests/build, Mac product build, bridge Node tests and app
packaging checks required by AGENTS.md. Run the native smoke-tool tests if that
tool changes. Packaging must respect the running-bundle safeguards.

Use isolated native OpenCode 2.1.4 and 2.2.0 TUI checks for tab enumeration and
actual root/child navigation. Synthetic permission/form events can establish
transport and fixture behavior but must be labelled simulated. Real-provider
permission/form delivery, native notifications, physical keyboard/Chinese IME,
scrollback/resize and GUI detach/reopen require their own macOS acceptance evidence.
Follow the private capture runbook before any probe and its user-operated stop
rules. Identify the actual executing App/Host before interpreting runtime results.

The main acceptance scenario is: keep A visible, create a real pending request in
B, observe one MuxHaven row showing Needs you, activate it and confirm B's native
route; resolve B and retain Needs you for C until C is actually resolved. Repeat
from Command-J, notifications and an already-selected sidebar row. Confirm that
request arrival alone never moves A or ends its work.
