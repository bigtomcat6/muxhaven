# OpenCode 2.2.0 native window tabs

Date: 2026-10-28 (Australia/Sydney).

Status: the user approved this written revision and its clickable preview in
conversation. The preview is simulated; no MuxHaven product implementation,
installation or Host replacement is claimed. The current
[implementation plan](../plans/2026-10-28-opencode-native-tabs.md) is prepared for
review before execution.

This supersedes the implementation scope of the earlier
[attention-only design](2026-10-28-opencode-v2-tab-attention-design.md).
Its request attribution, oldest-first attention, control authorization and
selected-root result protections remain requirements below. The earlier
attention-only implementation plan is historical and must not be executed unchanged.

## 1. Outcome and runtime boundary

MuxHaven displays the current OpenCode TUI's conversation tabs in its native
window chrome, above the terminal content. The sidebar retains exactly one
OpenCode entry for that terminal. The terminal no longer shows a duplicate native
TUI tab strip while the external strip is healthy.

The feature targets the locally used, unmodified official OpenCode **2.2.0**.
The user removed the installed 2.1.4 keg and asked to align future feature work
with their normally used version. Do not maintain a second installed version or
a dual-version acceptance matrix for this feature. Preserve unrelated existing
v1/legacy launch and older-Host behavior; this design does not authorize removing
that code or changing historical evidence.

Identify the executable actually used by each launch with the existing bounded
version probe. Enable the external-tab feature only for verified 2.2.0 APIs and
layout. After an upstream upgrade, retain the original TUI strip until the new
version is explicitly verified. Do not patch, fork, replace or auto-upgrade OpenCode.

The [plugin feasibility report](../reports/2026-10-28-opencode-native-tab-plugin-feasibility.md)
records isolated native tab hiding, geometry recovery, switching, ordering,
close/reopen and Home/return observations. It is not evidence that MuxHaven's
native window integration or complete native input behavior is implemented.

## 2. One terminal, one native authority

OpenCode owns tab membership, order, titles, selected route, conversation storage,
drafts, scroll anchors and task execution. MuxHaven projects those values and sends
explicit commands through its launch-scoped bridge. Keep one Host-owned PTY and
canonical terminal screen for the TUI; tab selection does not create a terminal,
restart a process or instantiate separate terminal renderers per conversation.

The native bar belongs to the selected OpenCode terminal. Switching to another
terminal shows that terminal's own projection; Shell/Claude/Codex pages retain
their existing chrome. Do not merge tabs from different TUI launches into a new
global conversation collection. TerminalSessionID and HarnessSessionID remain
distinct. Persisted/shared native tab membership is presentation scope, not
exclusive ownership of an execution or its successful result.

Core owns Foundation-only values, Host owns validation and PTY lifecycle,
Ingress owns the TUI plugin/configuration and local transport, and the Mac app
owns SwiftUI/AppKit presentation. Provider parsing and renderer traversal stay
outside views. Selected-root results and recovery metadata remain separate from
the aggregate tab and attention projections.

## 3. Native window presentation

Place a compact horizontal strip in the main window's titlebar/toolbar region,
aligned over the terminal content to the right of the sidebar and traffic lights.
Keep the existing native window drag area, sidebar toggle and session actions.
The TUI content begins immediately below the native chrome; do not add a second
conversation strip inside it.

Each tab shows its sanitized native title, active selection and compact native
busy/attention/unread indication. Native unread activity is not a new successful
turn result. Use existing semantic status symbols/colors. Exact waiting requests
override ordinary activity; monitoring uncertainty is exposed in existing details.
The sidebar shows the existing OpenCode name/configuration and aggregate status,
with no conversation children. Group and Dock counts remain terminal-based.

Titles may be shortened visually; accessible labels and tooltips expose the full
sanitized display title. Use at most 256 UTF-8 bytes per transmitted title, cut at
a valid grapheme boundary. Do not log/persist titles in diagnostics or send
transcript/tool arguments. Empty titles use localized Untitled conversation copy.

As width shrinks, reserve space for the selected tab and the new-tab/menu actions.
Move overflow tabs into a native menu in their original order; do not shrink text
below the existing app's readable size or force a horizontal page scrollbar.
The menu also exposes Reopen closed tab. The preview reflows at narrow widths for
review; it does not change the actual app's supported window minimum size.

## 4. Explicit operations

| User action | Behavior and native authority |
| --- | --- |
| Click a top tab | Select exactly that root with `ui.tabs.focus`; verify the actual route. Background attention never redirects this explicit choice. |
| Click sidebar OpenCode / invoke Command-J / activate Needs you | Open the terminal and focus its oldest currently valid pending request, including the verified child session when necessary. |
| Click a notification | Prefer its still-live request; otherwise the oldest current request in that notified terminal, otherwise plain terminal navigation. |
| Click `+` | Dispatch native `session.new`, preserving OpenCode's location rules and Home/new-conversation state. Do not allocate a conversation ID or send a first prompt on behalf of the user. |
| Click a tab's close control | Use native `ui.tabs.close`. Follow its confirmed selected route, including native history/neighbor behavior. This does not end the PTY or cancel the conversation's work. |
| Drag a tab | Use `ui.tabs.move` with stable session identity; accept the order confirmed by the native list. An overflow menu keeps the same order. |
| Reopen closed tab | Dispatch the reachable native `session.tab.reopen` command. OpenCode's native history determines the target and location. |
| Native tab shortcuts / native TUI selection | Forward normal terminal input; observe the resulting route/list and update native chrome. |

Keep MuxHaven's current Command-T/Command-W ownership. This feature does not
silently reassign shell creation, terminal ending or window close shortcuts.
Keyboard-accessible tab controls and the native OpenCode bindings provide the
new conversation actions. New terminal/configuration selection remains a separate
existing app operation; tabs within one TUI inherit that TUI's launch configuration.

After closing the last real tab, show the native Home state and `+` affordance;
keep the OpenCode sidebar entry and PTY alive. Home/new conversation is a route,
not an invented HarnessSessionID. A first submitted prompt acquires its actual
identity through the existing verified first-turn path.

Closing a tab retires its visible attention membership once confirmed by the
native list. It does not report its unresolved requests as replied/cancelled.
Reopening reconciles those requests again. Viewing, typing, changing order and
marking notifications read never resolve a pending request. No next-tab jump is
triggered automatically after a reply.

## 5. Synchronization and command confirmation

Add a launch-scoped native-tab projection alongside selected-root status and
pending attention. A complete tab snapshot carries bridge identity, increasing
report sequence, tab-layout generation, actual selected route, tabs-enabled state,
and native ordered root IDs with sanitized titles and native display flags.
Include explicit Home/new-route state. Keep typed pending request identities and
verified ancestry in the independent attention block.

Subscribe/read through the public 2.2.0 plugin APIs:
[context](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/plugin/src/tui/context.ts)
and [implementation](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/plugin/api.tsx).
Use their reactive values or the existing 100 ms route poll for structural
comparisons; publish changes and the existing five-second heartbeat. Do not scan
the renderer tree on every output byte/frame or fetch all conversations every poll.

Keep the 128-unique-session / 128-request / 512-delta and existing 45,000-byte
report / 65,536-byte envelope limits. Counts apply across projections. A report
that cannot fit is incomplete, never a silently truncated complete tab list.
Unknown flags, ancestry gaps and stale upstream transport cannot invent completion.
Keep the existing 45-second upstream freshness and 15-second bridge lease rules.

The Host validates terminal/launch/version, sequence/generation and membership
before publication or command dispatch. A reorder/delete/recreate cannot turn an
index into authority for another conversation. A -> B -> A and late acknowledgments
retain the existing generation/replay protections. Validate new attention roots
without rebinding the selected conversation's execution tracker.

Extend the previously proposed narrow private control connection (`b`, revision 1,
4-byte big-endian framing, 4 KiB JSON frames, 32 peers, 250 ms admission/started-frame
deadlines) with typed select/new/close/move/reopen and presentation-ready/restore
messages. This is not an arbitrary remote command dispatcher. Negotiate optional
Host/client capabilities before using new operations; keep Host wire version 1.
The earlier unimplemented revision-3 bridge proposal may carry both tab and
attention blocks; do not create a revision merely for a document revision.

Every mutating tab operation requires the existing synchronized controlling
attachment. Read-only clients can inspect the strip and use the explicit existing
Take Control action. Never acquire control silently. At most one pending command
per terminal has a two-second end-to-end deadline; a newer explicit action cancels
the older waiter. Confirm selection from native route, order/close from the native
list and new/reopen from the native route plus membership. A successful API return
alone is insufficient. Cancel on detach, route departure, control/launch loss or
Host generation change; reject duplicate/old command sequences and late receipts.

## 6. Safe plugin-only hiding and restoration

Keep native tabs enabled. Use the plugin's public renderer to locate exactly one
verified 2.2.0 tab-strip node and change only its visibility. OpenTUI's
[visibility setter](https://github.com/anomalyco/opentui/blob/v0.7.0/packages/core/src/Renderable.ts)
removes the node from layout without unmounting OpenCode's tab controller. Request
a render and verify computed layout plus the content-pane expansion. Do not crop
terminal rows, destroy/reparent native components, replace the app slot, mutate
internal stores or turn native tabs off.

The node ID is generated and must not be hardcoded. A version-specific detector
must uniquely verify its ancestor/sibling relationship, orientation and layout,
using bounded traversal and no conversation-text matching. Horizontal and vertical
layouts need their own verified shape. Initial delivery only hides a verified
horizontal strip. An unverified vertical layout continues using the original
strip; do not change the user's native layout configuration to make hiding work.

Revalidate after mount, route-dependent component replacement and resize. Verify
Home/return with and without a previously validated node. If the shape is absent,
ambiguous, destroyed or changed, retain/restore the native strip and withdraw the
external strip. Do not guess another top row. Capture the prior visibility only
for the exact owned node, restore it on cleanup and do not change a replacement
node based on an old reference.

Hiding requires a valid external-presentation lease, not merely a running Host:

1. Bridge and Host negotiate 2.2.0 tab capabilities and synchronize a complete list.
2. The app renders that generation and acknowledges presentation readiness for
   its actual attachment. Only then may Host authorize hiding for that generation.
3. Every currently attached presentation client must support and display the
   external strip. Attaching an older/incompatible client restores the native
   strip before its presentation is served. Supported clients collapse their
   external strip while native presentation is required, avoiding duplicates.
4. GUI exit/detach/crash, lost readiness/control transport, incomplete membership,
   upstream monitoring loss or incompatible runtime withdraws the lease. Restore
   immediately when notified; expiry is bounded by the existing 15-second lease.
5. A later healthy client repeats synchronization/readiness before hiding again.

Readiness renews with existing bounded heartbeats; do not add an always-running
renderer scan or a new polling worker. Loss of tab presentation never terminates
the healthy TUI or its tasks. A local plugin failure that still permits cleanup
restores its owned node; process failure is handled by existing terminal lifecycle.
Native recovery, drafts and scrolling continue through the original OpenCode UI.

## 7. Attention and result rules retained

Observe currently open native roots plus the real selected root and their verified
families, including while Home is shown. Only attributed permission/form requests
establish pending attention. Subscribe before hydration, merge bounded deltas over
snapshots and do not resurrect a replied request from a late snapshot.

Order requests by stable first-observed time/admission order, independently of tab
ordering. Remove only the matching provider-resolved request or a freshly confirmed
scope member. An incomplete snapshot retains last-known pending attention with a
degraded marker and disables automatic attention navigation. Reconcile after
reopening a closed tab; reuse known ages only while their bounded launch ledger
still retains the unresolved identity.

A new background request can notify even if another tab of the same terminal is
visible. Suppress only for an actually visible owner in the key window; keep mute,
three-second coalescing and per-request replay deduplication. Completion/failure
history still requires selected-root structured evidence. Do not turn native busy,
unread, idle or disappearance into an execution outcome.

## 8. Verification and delivery scope

This change remains an architectural extension. The current implementation plan
targets the 2.2.0 native strip; do not execute the earlier attention-only plan
unchanged. Reuse its request/control boundaries instead of adding a second
status or command pipeline. Plan approval is separate from implementation evidence.

Regression-first tests must cover native list/title/order/route projection; direct
selection versus attention activation; new/Home/first prompt; close-last and native
reopen; reordering versus oldest request; stale acknowledgments; read-only control;
draft/scroll/focus preservation; unsupported runtime/layout; node recreation and
resize; readiness leases; GUI crash/detach/reopen; old/new clients sharing a terminal;
and the existing request hydration, result and recovery cases.

Run AGENTS.md's full Swift/build/Mac product checks, bridge Node tests and guarded
packaging checks when implementation changes their owners. Native acceptance uses
the existing installed 2.2.0 binary in disposable environments first. Keep actual
provider permission/form, physical shortcut/Chinese IME, scrollback, notification
and running-bundle evidence separate from mockups and synthetic requests. Follow
the private probe stop rules. No installation, personal Host update or release is
authorized by this design/preview request.

## Integration correction: shared-service ownership (2026-10-29)

Integration with the Host-owned shared service must preserve every live client's
background-tab ownership. For validated 2.2.0 revision-3 reports, shared cleanup
requires complete native membership and the complete aggregate family graph,
in addition to the selected-root evidence. All observed tab roots and descendants
contribute to the bounded historical claim set. A surviving client's hidden root
protects its whole family; ending clients can include their exclusive hidden
families. Missing/incomplete scope, unknown history, stale sequence and monitoring
loss retain the existing unconfirmed-cleanup behavior. Legacy revision-2 and
unbound-Home restrictions remain unchanged. This combines the already-approved
tab scope and shared-service ownership contracts without adding process owners.

## Review correction: canonical output consumption (2026-10-29)

A renderer-frame receipt on the control socket does not order the Host's separate
PTY consumer. Every hide/restore transaction therefore also owns an unpredictable
UUID `outputFence` in its private presentation request. After an actual presented
frame and verified geometry, the plugin emits that token through the public
renderer title control, then sends its geometry receipt. Timeout is not a frame.
The Host consumes the reserved title marker on its existing canonical-screen
queue, suppresses it from UI titles, and requires both the matching marker and
receipt before confirming presentation or admitting a waiting first frame.
Either arrival order is valid; foreign/stale tokens, wrong peers, deadlines and
bridge teardown cannot establish authority. An absent token/output API preserves
native presentation. No raw PTY bytes reach clients, no second escape parser is
introduced, and no global title/configuration preference changes.

A new explicit attachment can initiate one fresh bounded restoration after a
failed transaction; heartbeats cannot retry it. Selected request validation uses
the kind/owner/request tuple, including root/child collisions, consistent with the
aggregate projection. These corrections retain one PTY and all original control,
lease, source-size and lifetime limits.
