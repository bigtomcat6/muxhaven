# Independent Host builds and gradual terminal upgrades

Date: 2026-10-30 (Australia/Sydney).

Status: approved by the user on 2026-10-30. The user explicitly confirmed that
upgrading one terminal may end its old process and recreate it on the new Host,
restoring a supported agent conversation. Uninterrupted process migration is not
required. The [test-first implementation plan](../plans/2026-10-30-host-generation-upgrades.md)
is prepared for review and execution-method selection. Product implementation,
service registration, installation and replacement of a running Host have not
been performed by this design work.

## 1. Outcome and scope

Updating the desktop app must not require a Host replacement when its Host build
is unchanged. When a new Host build is available, new terminals use that build
while existing terminals continue on their original Host. The user can upgrade
individual workbench entries as tasks finish, or retain the existing explicit
End all terminals and update action.

One managed Host per build and application namespace serves many terminals.
Several older builds may remain while their terminals drain. The GUI presents
one workbench, with each terminal routed to its actual owner. Closing a view or
quitting the GUI still detaches without terminating healthy background tasks.

This changes service discovery, durable record ownership and client routing.
It amends the single-Host deployment and upgrade assumptions in the
[local lifecycle design](2026-10-16-local-host-lifecycle-design.md) and the
[retention design](2026-10-24-persistent-terminals-and-opencode-resume-design.md).
Their process ownership, control authorization, privacy, retention and explicit
recovery rules remain in force. These amendments take effect only after the
implementation and its acceptance checks; planned behavior is not current evidence.

No remote Host control, automatic update downloads, arbitrary process adoption,
per-terminal daemon, new provider recovery adapter or general workflow engine
is included. Installed CLI versions and global harness configuration are unchanged.

## 2. Current evidence and alternatives

The inspected checkout is `98703a6`; the locally available `origin/main` is
`000e026`. This is source inspection, not a live installed-App/Host observation
or a fresh remote-branch check. Implementation must start from reconciled main,
including its native OpenCode tabs and Host-owned shared services.

- `RuntimeBuildIdentity` reads the containing desktop app's version and source
  receipt. `AppModel.hostBuildDiffersFromApp` compares whole-app identities, so
  UI-only releases can display a Host mismatch.
- `BackgroundHostService` registers one bundled agent and creates one
  `RemoteTerminalHost`. Explicit refresh unregisters and registers that agent.
- `HostServicePaths` selects one socket and catalogue per namespace.
  `HostServiceOwnership` serializes the owner before catalogue reconciliation.
  `SessionStore.reconcile` marks records from another generation interrupted;
  two live Hosts must never open/reconcile the same catalogue as writers.
- Recovery currently supports verified OpenCode conversations and reopening a
  login shell. It explicitly rejects unimplemented Claude/Codex recovery.
- On the inspected main, each Host owns its OpenCode shared-service registry.
  Ending a TUI is not proof that its server-side work has stopped.

| Approach | Decision |
| --- | --- |
| Independent build detection with one Host | Useful foundation, but still makes a changed Host wait for every terminal to finish. |
| Independent builds, one Host per build, gradual draining | Selected; meets both update requirements and reuses the PTY/attachment boundary. |
| One Host process per terminal | Rejected; unnecessary process, service-registration and lifecycle overhead. |

## 3. Host identity and compatibility

Introduce a Host build key separate from desktop version, Git HEAD, runtime
generation and durable Host identity. Generate it from the effective Host build
inputs: Host service, Core, Host, Ingress, hook, embedded bridges/resources,
resolved dependency revisions and relevant target settings, toolchain, architecture
and minimum OS. Include relevant generated-source inputs. Ignore unrelated GUI,
localization, documentation, release numbering and repository-wide dirty changes.
Shared Core changes count conservatively; no semantic equivalence analysis.

Hash a canonical sorted input manifest containing actual file bytes. Record exact
artifact integrity separately: signing timestamps and a new desktop source receipt
must not themselves create a different Host build key. Build tooling must reject
unaccounted Host inputs. Local development and distribution identities stay isolated.

If the key is unchanged, reuse the installed runtime, its service and its HostID;
do not re-register or restart it. Display desktop provenance and Host provenance
separately. A historical build without this key is Unknown, not assumed equal.

Compatibility remains an independent handshake check: base wire compatibility
and explicit capabilities for discovery, status, OpenCode launch/shared services,
native tabs and the new lifecycle/record-transfer operations. A different key is
not automatically incompatible. Missing capability blocks only the affected
operation with an actionable error; never invent support from a version string.

## 4. Deployment and activation

Package a self-contained, signed, GUI-less Host support app containing the Host,
hook, bridge resources, immutable build manifest and bundled agent plist. Stage
and verify it, then publish it atomically into private per-user application storage
under a build-key directory. Never edit or replace a published runtime in place.
Its bundle identity and launchd label distinguish namespace and build. Runtime
state and the session database live outside the signed bundle.

Register/status/unregister are bounded command modes of that support app's own
main executable, using `SMAppService.agent(plistName:)` from its owning bundle.
The desktop invokes those modes with structured arguments; it does not try to
register another bundle's plist as if it belonged to the desktop. Each managed
Host is independently launchd-owned, without a permanent supervisor process.
Derive deployment namespace from the signed support bundle's deployment identity;
keep it separate from the source-input build key. Registration arguments cannot
redirect a production runtime into a development or foreign namespace.

This follows the arrangement demonstrated by
[Apple's GUI-less service sample](https://developer.apple.com/documentation/ServiceManagement/updating-your-app-package-installer-to-use-the-new-service-management-api).
Apple also documents that
[agent plists belong to the calling app](https://developer.apple.com/documentation/servicemanagement/smappservice/agent%28plistname%3A%29?language=objc).
Applying this arrangement to several preserved per-user runtime bundles is a
design inference, not validated macOS 26 behavior. The first implementation gate
must verify signed staging, distinct registration, permission/status presentation,
selective unregister and survival across desktop replacement in disposable bundles.
Failure blocks this deployment choice; do not bypass background-service approval
or silently replace it with an in-GUI Host, root daemon or legacy plist installer.

A private Host directory records installed runtimes, their HostIDs, endpoint
identities, catalogue locations and the active build for new terminals. Filesystem
operations preserve existing owner/permissions/symlink/identity checks. Registry
entries are discovery hints, not proof of process identity or liveness.

Activation verifies the candidate's artifact, registration, handshake and required
capabilities before atomically changing the active build. Old Hosts enter a
persisted draining state and reject new create/recover requests, including requests
from older clients; input, attach, metadata and explicit termination remain usable.
All managed new-terminal operations check the directory's activation revision;
an activation race either commits to the former active Host before the switch or
retries on the new one, never allocates on both.

Desktop-only updates keep this selection. An older desktop must not silently
select its older bundled runtime: automatic promotion requires a verified newer
distribution ordering. Compare numeric desktop release `(major, minor, patch)`
then numeric build within the same distribution channel, never raw string order.
Keep the highest accepted distribution tuple even when its Host key is unchanged.
Missing, equal-but-conflicting or development provenance requires explicit
selection; no automatic downgrade. An unchanged key merely updates desktop
provenance. If candidate startup or approval fails, preserve old terminals and
the current selection, show the failure,
and require an explicit choice before launching new work on the older build.

## 5. Catalogue, routing and ownership

Keep one private catalogue, socket, instance lock and HostID per runtime build.
Never point a new Host at an active older Host's database. Startup reconciliation
applies only to that Host's own generations. Hook receipts, bridge identity,
OpenCode service-acquisition endpoints and secrets remain scoped to their owner.

Add a narrow Host-directory store with transactional record-routing and upgrade
intent tables, using the existing SQLite dependency. Hosts atomically reserve and
validate record ownership there; each Host remains the sole writer of its own
terminal catalogue. The directory holds no terminal content, credentials or full
environment. Cross-store work uses durable phases and reconciliation, not a
pretended transaction spanning process termination and multiple databases.

`SessionRecordID` continues to identify one logical workbench entry across
recreations. The routing entry identifies its current Host and terminal attempt.
Every new PTY gets a new `TerminalSessionID`; process generations, attachments and
grants are never carried over. Address operations with verified HostID, generation
and terminal/attachment identity. A build hash or bare terminal UUID is not routing
authority. Retain prior attempts as history rather than deleting their records.

A client-side `TerminalHost` facade aggregates catalogues and routes operations
and attachments to existing `RemoteTerminalHost` clients. Keep the renderer and
AppModel dependent on that boundary. Core owns Foundation-only identity/transfer
values; Host owns directory transactions, RPC validation, process and persistence
behavior; the Mac service layer owns registration and UI review.

Merge by record ownership and attempt identity. Late source updates cannot replace
the new attempt, duplicate sidebar entries, reset ordering or replay attention.
Only the current owner accepts metadata mutations; transfer preserves custom name,
group and pin, reconciles concurrent edits, and retains historical read/results
without applying old activity sequences to a new attempt. New status still needs
fresh structured evidence. Aggregate pagination/history without losing ended rows.

One unreachable Host marks only its terminals unknown/stale. Healthy owners remain
usable. Never infer termination or success from an empty list, disconnect or stale
database. Preserve the existing 32-live-terminal limit across managed Hosts using
transactional capacity reservations; uncertain attempts retain their reservation
until resolved. Existing per-Host bounds remain additional limits.
An upgrade transfers its existing capacity slot after source-end acknowledgment;
it does not need a thirty-third slot or permit overlapping attempts at the limit.

OpenCode services share within each Host, not across builds. Temporary duplicate
services are an accepted coexistence cost. Retirement/upgrade must honor the
existing verified execution-claim cleanup; never interrupt another terminal's root
or reuse an older Host's endpoint/password in a replacement.

## 6. Upgrade one workbench entry

Offer Upgrade terminal on entries owned by a draining Host, including ended entries
that can be reopened. Review source, target and restoration kind before destructive
work. Preserve the logical sidebar entry and ordering; explain that programs and
in-memory terminal state end. No scrollback, shell variables, arbitrary commands,
TUI drafts or complete native tab layout are promised to survive recreation.

The operation has one durable ID and these phases:

1. **Preflight.** Check target readiness/capabilities, directory, configuration,
   supported recovery context and capacity before ending anything. Source evidence
   selects the last confirmed eligible harness, not an old conversation ID left by
   a harness that has already exited. Resolve ambiguous roots/configurations with
   the existing review flow. A new target is pinned for this operation even if a
   later desktop update changes the default.
2. **Reserve.** Transactionally reserve this record for upgrade against its current
   owner, attempt and revision. The source rejects concurrent recovery/upgrade;
   both Hosts validate the reservation. Persist intent before terminating anything.
   Cancellation before termination releases it without changing the old terminal.
3. **End source.** After confirmation, request normal verified termination from the
   source Host and await its explicit end/cleanup acknowledgment. For OpenCode this
   includes the existing owned-execution cleanup rules, not just TUI exit. A timeout,
   lost reply, incomplete attribution or Host disconnect is uncertain: stop and
   reconcile, without creating the replacement. A different Host generation alone
   is not an end acknowledgment or permission to duplicate provider work.
   An already-ended record uses its committed end/retirement evidence and skips
   termination. Retired history does not require restarting its former Host;
   interrupted or uncertain history instead uses the explicit recovery review.
4. **Finalize transfer.** Read committed source metadata/recovery evidence again.
   If the recovery target changed, require a fresh review. Commit the ended source
   attempt and an ownership-transfer intent. The source keeps a transferred-history
   marker and refuses further create/recover for that record. The target imports
   the minimal typed record context; it does not call local recovery with a foreign
   terminal ID or open the source database as a writer.
5. **Recreate.** The target persists its operation and newly allocated terminal ID
   before spawning, then creates the new attempt with the same record ID. An
   authenticated import/recreate RPC checks source/target identities, reservation,
   operation and expected phase. Do not transfer old launch IDs, grants, bridge
   IDs, service leases, raw argv, full environments or terminal output.
6. **Reconcile.** Commit the target attempt and routing revision, then attach and
   obtain a fresh Host-generated snapshot/control grant. Distinguish Started from
   Conversation restored; only verified provider binding confirms the latter.

At most one operation owns a record. Persist enough target outcome information to
answer retries after GUI loss; double clicks, two windows and lost replies must
query/reuse that operation. Never rerun a spawn whose outcome is unknown. A crash
after durable intent but before outcome resolution leaves a visible pending or
interrupted attempt; it does not authorize automatic command replay.

Preflight failure leaves the old terminal intact. Failure after its acknowledged
end retains an ended/failed workbench entry and an explicit Retry action. Retry
first queries the existing operation and current owner; it cannot create a second
live attempt. Canceling at this stage does not resurrect the old process. There is
no silent fallback to another Host, default configuration or new conversation.

| Restoration kind | Behavior |
| --- | --- |
| Login shell | Open the account's login shell in the recorded launch directory. Do not replay jobs, commands or a guessed current directory. |
| Verified OpenCode recovery | Revalidate the exact confirmed root, original configuration reference and native storage/project context using existing recovery. Start a new TUI with a new lease; no prompt/tool replay or implicit new conversation. |
| OpenCode without a usable recovery target | Keep the source intact during preflight; offer explicit target correction or a separately selected new TUI. |
| Claude/Codex or another unsupported agent recovery | Explain that conversation restoration is unavailable before ending it. Offer an explicit fresh launch using supported launch behavior, or a shell. Never invent resume arguments. |

## 7. Draining, retirement and all-at-once update

The old Host continues serving its existing terminals for as long as needed.
Retire it only when it atomically confirms no live terminals, pending launches,
transfers, cleanup work or attachments needing its in-memory screen. Draining is
not a timer and quiet output is not proof of safety. Keep the active Host available.

Use a server-side retirement gate to reject new allocations before checking idle;
extend the existing explicit stop-if-idle safety rather than racing list then stop.
Preserve durable history and routing, stop cleanly, then unregister only that
runtime. Never unregister a busy/unknown Host or use `kickstart -k`. If the GUI
quits first, Hosts still refuse allocations while draining; the next GUI connection
resumes safe retirement. No new periodic maintenance daemon is required.

Once retired, read ended history without restarting that Host. Recovering it is an
explicit recreation on the current active Host. In-memory screens expire on Host
retirement and are not written as transcripts. Keep runtime files until service
unregistration and executable/resource-use checks confirm removal is safe; uncertain
cleanup remains retryable. Historical records are never deleted by runtime cleanup.

Preserve End all terminals and update as a distinct destructive action. Review all
known Hosts and the exact terminal/generation set, including detached terminals
and other windows. After confirmation, set a shared creation gate and revalidate
the reviewed set before ending anything; a changed set requires a new review.
Then end those terminals safely, retain records, retire old services and activate
the selected verified runtime. Do not automatically restore the retained records.
If any owner is unreachable, cleanup is incomplete or registration fails, report
the partial result and keep unresolved Hosts/files. Never label it a full update.

## 8. First adoption and older clients

Today's singleton Host executes inside the desktop bundle. Copying its executable
does not relocate the running process. The initial release must keep that bundle
protected by current build/install guards until its terminals end and its service
can be explicitly unregistered. A one-time drain-and-switch is required before
replacing this legacy layout; first adoption cannot promise rolling replacement
of an already overwritten legacy bundle. No forced Host termination is authorized.

While waiting, the new client may display/attach to a compatible legacy Host at
its original endpoint without changing its catalogue. Do not start a second writer,
claim legacy record-transfer capability or initiate uncertain automatic migration.
After the explicit safe stop, preserve a consistent catalogue backup, import its
records/metadata into the directory and managed catalogue with an idempotent
migration marker, and retain the original until validation succeeds. Migration
failure leaves data available and blocks activation rather than rebuilding records
from guesses. Reopening records remains explicit; adoption does not launch jobs.

After adoption, the preserved runtime bundles are independent of desktop replacement.
An old desktop unaware of the directory must fail visibly at the retired singleton
entry point rather than revive a writable legacy catalogue. While holding its
instance lock after safe stop, archive the legacy catalogue consistently, then
publish an empty schema-marker database at the former path. Its SQLite
`user_version` is `2147483647`, which the inspected legacy `SessionStore` rejects
before reconciliation or spawn. Retain a validated archive reference and adoption
marker in the directory; never use that sentinel as a managed catalogue schema.
Recovery from a crash between archive, import and marker publication must finish
or block adoption before new allocations are enabled. A legacy executable may
still request its old registration; it must fail closed at the marker, without
gaining ownership of managed records. Native acceptance must exercise that case.

Managed runtimes validate ownership even when an older client calls legacy
create/recover operations. Preserve existing compatible attach/control behavior.
Unknown schemas are read-only/error states, never automatic downgrade migrations.

## 9. User presentation

Settings shows the desktop build, the Host selected for new terminals and older
Hosts with their terminal counts and reachability. Show Host build changes and
capability limitations independently. An unchanged Host must not produce an update
prompt simply because the desktop's version/commit changed.

On a draining terminal, expose its Host and Upgrade terminal action in existing
details/context actions. Use confirmation text specific to termination and the
selected restoration kind. Failed/pending upgrades stay visible and retryable.
Use current status symbols, semantic system colors and the existing `Strings`
resolver, updating English and Simplified Chinese together. No service-file or
transfer-protocol details belong in ordinary launch flows.

## 10. Validation and handoff

The implementation plan must begin with the disposable, signed service-layout gate
in section 4, before restructuring live ownership. Use production-code regression
tests with red-green-refactor for the following behavior groups:

- Same Host inputs across UI-only releases yield the same key and no restart;
  Host/dependency/hook/bridge/toolchain changes yield different keys. Verify input
  coverage, local dirty source, artifact tampering and unknown legacy identities.
- A/B coexistence, activation/create races, two windows, stale clients, global
  capacity, mixed capability sets and an unreachable owner preserve routing and
  unrelated terminals. Exercise generation/sequence/control replay rejection.
- Upgrade shell and OpenCode entries while preserving metadata/record identity
  and changing terminal identity. Verify exact configuration/storage/root, no
  automatic prompt, separate launch/restore confirmation, and scoped service cleanup.
- Inject failures and GUI/Host loss before and after every durable phase. Cover
  duplicate requests, uncertain termination/spawn, concurrent metadata changes,
  cancellation, disk-full, import failure and restart. No automatic job replay.
- Retirement races, viewed ended screens, pending operations, history pagination,
  idle-stop refusal, selective unregister and safe file cleanup. All-at-once
  update reports reviewed scope and partial failures truthfully.
- First adoption, failed/partial catalogue migration, older desktop launch,
  incompatible schemas, permission denial and unchanged legacy bundle safeguards.

For Swift changes run full `swift test`, `swift build` and
`swift build --product MuxHavenMac`. Packaging changes also require
`bash scripts/app/test-build-app.sh`; bridge changes require
`node --test scripts/opencode-bridge/bridge.test.mjs`; release changes require
`python3 -m unittest discover -s scripts/release/tests -v` and the affected release
runbook checks. Use isolated application identities/storage and synthetic providers.
Follow private capture instructions before any capture; stop at trust/login gates.

Native macOS acceptance must demonstrate that A's terminals and screens continue
while B accepts new terminals, desktop quit/reopen reconnects both, one entry can
be ended/recreated without ending another, and an ordinary desktop-only update
does not touch the Host. Exercise attach/detach, input control, focus, resize,
scrollback and IME on the recreated terminal. Validate Developer ID signing,
notarization and background-service approval separately from ad-hoc test bundles.
Logout/reboot, real-provider, notification and physical keyboard evidence remain
separately labeled; fixtures do not establish those acceptance results.

This design change itself requires `git diff --check`, local link/source review
and an ambiguity/consistency review. The next step after the user's written-spec
approval is a test-first implementation plan and a choice of execution method.
No product-code, installation, release or active-session change is included here.
