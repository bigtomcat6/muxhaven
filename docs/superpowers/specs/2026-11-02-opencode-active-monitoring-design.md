# OpenCode active monitoring and health distinctions

Date: 2026-11-02
Status: Approved by the user on 2026-11-02 for continuous implementation and verification. Preserve existing terminals; never restart the running personal Host.

## Intent and evidence

Keep monitoring reliable when a conversation accumulates more than 128 historical
child conversations. Follow current activity and pending user requests without
keeping every historical child in the live monitoring graph. Preserve existing
terminals, PTYs, native conversations, and background Host processes.

The reported failure is confirmed in Host revision `a19615dd`: three disconnected
conversations had 173, 142, and 200 total family members, while two live
conversations had 123 and 76. Incomplete reports continued arriving approximately
every five seconds. Isolated execution of that embedded bridge reproduced complete
snapshots at 128 total family members and incomplete snapshots at 129 and above.

The executing GUI was 0.1.14 (46); the executing Host was 0.1.13 (44). Their bridge
sources are identical. These are dated observations, not release or deployment
claims for this proposed change.

## Chosen approach and alternatives

Keep the existing shared upstream event subscription. There is no separate
connection to close for each historical child. Instead, dynamically admit and
retire identities in the bridge's live observation graph.

Raising the historical-family limit would postpone the same failure and preserve
unnecessary per-descendant requests. Creating separate subscriptions for children
would duplicate the existing event stream and introduce lifecycle races. Neither
is selected.

## Live observation scope

1. Retain the selected conversation, its root, and the roots represented by the
   existing native tab projection.
2. Read fresh `session.active`, location-scoped `permission.request.list`, and
   location-scoped `form.list` snapshots. These identify running conversations and
   pending user requests without enumerating historical descendants.
3. Resolve candidate ownership through exact `session.get` ancestry reads. Admit
   only candidates belonging to the observed roots, plus the ancestors needed to
   prove that relationship. Ignore verified foreign candidates. Missing or cyclic
   ancestry prevents a complete snapshot; it cannot silently establish idle.
4. Include pending permission and form owners even if they are absent from the
   active map. The active map alone is not a complete source of user attention.
5. Retire idle children once a fresh reconciliation confirms that they have no
   active execution or pending request. Removing a child from this observation
   graph never interrupts, closes, deletes, or archives the native conversation.
6. Admit returning children after attributed activity/request events and fresh
   ancestry validation. Subscribe before reconciliation and merge ordered deltas
   over the snapshot, preserving reply tombstones and selection generations.
7. Reconcile on selection changes, reconnect, relevant events, and the existing
   five-second heartbeat when event coverage cannot independently establish the
   whole live scope. Do not perform network reads on every 100 ms route poll or
   terminal output byte. Keep one reconciliation per scope in flight, cancellation,
   bounded concurrency, and existing deadlines.

Apply this scope to both selected-root status and native-tab attention. Fixing
only one would leave the other dependent on the historical-family limit.

Keep the existing report-byte, request, and delta budgets. Session budgets apply
to current roots, live candidates, and necessary ancestry rather than accumulated
history. An actual live-scope overflow is explicit incomplete evidence and must
recover after the live scope shrinks; it must not permanently latch an invocation
into failure merely because historical children once exceeded the bound.

## Outcome and replay guarantees

Only an observed, correctly attributed root execution conclusion establishes a
turn result. Neither retirement, absence from `session.active`, a snapshot, nor a
transport reconnect establishes success, cancellation, or a new completion.

Keep root replay protection across route changes and reconciliation. Child
retirement must not promote a replayed event into a new root result. Audit cursor
and execution-event ledgers so historical child turnover cannot exhaust a
cumulative session bound. Freshly admitted children require a current attribution
and observation boundary; do not remove replay protections just to reclaim memory.

## Health and presentation

Separate receipt of an accepted launch-attributed, increasing-sequence bridge
report from receipt of a complete verified state snapshot. Any accepted report
renews bridge transport liveness; incomplete data does not renew state authority.
Malformed, stale, cross-launch, or unsupported reports do not renew that lease.

Add an optional structural upstream-transport indicator to the existing bridge
report. It reports the bridge's actual SSE connection/freshness independently of
`complete`. A complete report cannot simultaneously claim a disconnected upstream.
Missing information from an older plugin remains unknown; it cannot prove healthy
upstream transport.

Map observations into existing Host evidence categories where possible and keep
old Codable clients readable. Do not add an unrecognized raw monitoring-state enum
value to an older client's wire stream merely for a new label.

- Connected transport with incomplete or unverifiable state: display
  **Snapshot incomplete / 快照不完整** and retain historical results and known
  pending requests as unconfirmed. Do not display verified idle or complete.
- Confirmed upstream loss, plugin disposal, ingress failure, or expired bridge
  heartbeat: display **Monitoring disconnected / 监控连接已断开**.
- A fresh complete snapshot restores current activity. It does not manufacture a
  missed turn conclusion or repeat a notification.

Update Core presentation policy, Host handling, status indicators/popovers, and
both English and Simplified Chinese resources. Distinguish state uncertainty from
transport failure in the sidebar and toolbar, not only in diagnostic details.
Preserve existing unconfirmed-attention precedence.

Check service and client compatibility together. Older Host evidence remains
readable and existing attachments stay usable. Do not advertise new health
semantics for a Host that does not implement them.

## Existing terminals and delivery

Build and test from a focused checkout based on current `origin/main`, preserving
unrelated design work and untracked files. Use disposable native fixtures for
runtime verification. Do not rebuild an executing app bundle, terminate a busy
Host, interrupt a user execution, or edit global harness configuration.

Code completion and live adoption are separate evidence. A new GUI does not update
the bridge already loaded in a TUI or the code already loaded in a Host. This task
does not assume live script replacement or undocumented plugin hot reload is safe.
Deliver a verified candidate while the current terminals continue running; report
which processes still require adoption. Any immediate recovery of existing live
terminals requires a separately verified supported bridge reload path that does
not replace their PTYs. If none exists, retain those terminals and report that
limitation instead of silently restarting them.

## Required validation

Use red-green-refactor against production bridge/reducer code with external SDK
fakes only. Cover at least:

- 200 and 1,000 historical children with only a small live/request set.
- Idle child reactivation, completion retirement, nested ancestry, and simultaneous
  root/child activity without concluding the root from a child result.
- Pending permission/form on an inactive child, independent request replies, and
  replies that race reconciliation. No per-historical-child form reads.
- Cross-project and cross-root candidates, missing/cyclic ancestry, malformed
  snapshots, true live-scope overflow, and recovery when that scope shrinks.
- Sustained child turnover beyond 128 distinct historical identities without
  weakening root replay protection; duplicate, late, reordered and A-B-A events.
- Incomplete reports renewing transport liveness while remaining uncertain,
  upstream disconnect, heartbeat expiry, disposal, and complete resynchronization.
- Native tab attention across selected/unselected roots and older message decoding.

Run `node --test scripts/opencode-bridge/bridge.test.mjs`, full `swift test`,
`swift build`, and `swift build --product MuxHavenMac`. Exercise the affected status
interaction on macOS using disposable sessions. Packaging tests apply only if
assembly changes and must honor running-bundle safeguards. Label synthetic,
disposable native, personal runtime, and human acceptance evidence separately.

## Verified upstream contracts

- [OpenCode 2.2.0 session protocol](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/protocol/src/groups/session.ts): process-local active sessions and exact session identity.
- [OpenCode 2.2.0 permission protocol](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/protocol/src/groups/permission.ts): location-scoped pending permissions.
- [OpenCode 2.2.0 form protocol](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/protocol/src/groups/form.ts): location-scoped pending forms.
- [OpenCode 2.1.4 form protocol](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/protocol/src/groups/form.ts): the same form-list contract exists in the other supported v2 runtime.
- [OpenCode 2.2.0 TUI context](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/plugin/src/tui/context.ts): native route, cached family, and per-session request interfaces; cached history is not fresh activity authority.
