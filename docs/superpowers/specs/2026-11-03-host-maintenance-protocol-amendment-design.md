# Task10 maintenance owner protocol amendment

**Date:** 2026-11-03

**Status: Written specification approved by the user on 2026-11-03; implementation-plan review and execution confirmation remain pending. No implementation authorization.**

## 1. Purpose, authority and scope

This narrowly amends the reviewed-maintenance contract in section 7 of the
[original approved design](2026-10-30-host-generation-upgrades-design.md) and
Task10 of the [original implementation plan](../plans/2026-10-30-host-generation-upgrades.md).
Conceptual approval authorized writing this document only. Written-spec approval,
a separately written and approved implementation plan, and an execution choice
remain required. This document does not accept the existing Task10 implementation.

End all and update may end only the user-confirmed, owner-qualified exact terminal
set. A delayed maintenance request must not become ordinary End after recovery.
Recovery must release the allocation gate without granting fresh destruction or
misrepresenting already-admitted work as cancelled. Ordinary End stays independent.

The existing bare-ID `terminateForQuit` interface cannot identify maintenance
authority. A caller recheck followed by an await is not a fence. This amendment
adds dedicated, negotiated maintenance operations and durable owner admission,
not another process owner, generic workflow, worker, lease or driver election.

All twelve existing Task10 review findings remain open. They concern mapping
proof, retirement-generation guards, maintenance authority, selection authority,
cleanup evidence, target readiness, adopted history, adoption/current-selection
separation, deletion authorization, retirement reconciliation, production reconnect
wiring and observable storage errors. This document settles the maintenance
protocol design only; the other enforcement corrections remain required. Task11
UI work, Task12/release, installation and personal Host replacement are outside scope.

## 2. Owning components and existing boundaries

All source links below are repository-relative:

| Component | Responsibility in this amendment |
| --- | --- |
| [Core lifecycle values](../../../Packages/MuxHavenCore/Sources/MuxHavenCore/HostLifecycle.swift) | Foundation-only typed review, request, identity, status and issue values; no process or UI ownership. |
| [HostLifecycleController](../../../Apps/MuxHavenMac/HostLifecycleController.swift) | Produce the review, complete preflight, claim the sole driver, submit each effect once, aggregate evidence and explicitly recover on connection. |
| [HostDirectoryStore](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Service/HostDirectoryStore.swift) and [transactions](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Service/HostDirectoryStore+Transactions.swift) | Cross-process durable authority: immutable reviews, driver grants, effect admissions, revocation, selection CAS and evidence. SQLite transactions, not actor-local state, serialize independent instances. |
| [HostLifecyclePeer](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Service/HostLifecyclePeer.swift) | Dedicated owner-qualified maintenance end and read-only status operations. |
| [HostWire](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Service/HostWire.swift), [RemoteTerminalHost](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Service/RemoteTerminalHost.swift), [HostRPCServer](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Service/HostRPCServer.swift) | Optional capability negotiation, typed transport, generation checks and server enforcement. |
| [PersistentTerminalHost](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Persistence/PersistentTerminalHost.swift) and [LocalTerminalHost](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/LocalTerminalHost.swift) | Exact local-attempt validation, mutation/termination permit, durable admission immediately before effects, existing owned cleanup and PTY termination, affirmative outcome publication. |

The directory is authority for permission, not evidence of process liveness.
The owning Host remains the only executor and source of affirmative end/cleanup
facts. The controller cannot mint owner admissions or cleanup receipts.

## 3. Typed identities and interfaces

The public peer operations are named `endForMaintenance(_ request:
HostMaintenanceEndRequest) async throws -> HostMaintenanceEffectStatus` and
`maintenanceStatus(_ identity: HostMaintenanceEffectIdentity) async throws ->
HostMaintenanceEffectStatus`. The corresponding wire operations are
`endForMaintenance` and `maintenanceStatus`; the response body is
`maintenanceEffectStatus`. These are separate from `endForUpgrade`,
`upgradeStatus` and ordinary `terminateForQuit`.

The contract of the Core values is:

| Value | Required contents and meaning |
| --- | --- |
| `HostUpdateReview` | Existing review UUID, directory revision, terminal list and target, extended with immutable record/route bindings and authority described below. Its terminal list is exactly the projection of those bindings, not a separately editable set. |
| `HostMaintenanceEffectIdentity` | Review UUID, stable effect UUID, record ID and exact `HostedTerminalReference` (Host ID, generation, terminal ID). |
| `HostMaintenanceEndRequest` | Effect identity and the single driver UUID. The identity resolves an immutable stored review, including its authority; a client-supplied substitute review cannot override it. |
| `HostMaintenanceEffectStatus` | Full effect identity; admission state; separate PTY-end and owned-cleanup facts; typed issues; monotonically increasing evidence revision. It does not contain destructive permission. |

Each review binds the complete confirmed record/reference/route-revision set,
including authenticated historical routes, and distinguishes end-requiring attempts
from history already ended. Each end-requiring attempt has exactly one effect UUID
assigned before submission and durably stored at maintenance begin. The directory
enforces uniqueness by review plus exact attempt as well as by effect UUID.

The typed `HostMaintenanceAuthority` in the review binds the expected active/default build, selection channel/order,
directory revision, target build, verified immutable publication identity and target
Host generation used for readiness. Publication identity uses the existing authenticated
deployment identity, represented in Core without filesystem handles or machine paths.
The controller's deployment verification must match that identity; a build key alone
is insufficient. `HostMaintenancePublicationIdentity` contains the build key,
namespace, bundle-relative publication path and an ordered, portable value projection
of the verified `HostRuntimeTreeIdentity` entries (relative path, device, inode, mode,
size, modification seconds/nanoseconds and link count). It is equality evidence from
the authenticated deployment boundary, not a client-declared proof of authenticity.
See [HostRuntimeDeployment](../../../Apps/MuxHavenMac/HostRuntimeDeployment.swift).
No permission derives from an RPC request UUID or a timestamp.

Exact identity reuse returns existing status. Reusing any review/effect UUID with
different immutable contents is `wrongOwner`; a changed review/route/selection is
`staleReview`; missing required capability is `unsupported`; unavailable transport
is `unavailable`; uncertain/failed cleanup remains `cleanupIncomplete` or the
existing more-specific cleanup issue. Revocation is a typed admission state,
not a transport error or successful end. Storage failures remain observable errors,
never an empty successful result. Rejections must not change effect evidence.

## 4. Preflight and selection authority

Before the first end, the controller must verify **all** end-requiring owners,
their exact generations and maintenance capabilities, plus the target's usable
service/readiness, lifecycle capabilities and authenticated publication. Registration
or discovery alone is not readiness. Missing, malformed or unsupported capability
on any required owner or target refuses the whole maintenance attempt before an end.
Historical-only owners do not need a destructive request merely to prove history.

The review records the pinned identities; begin validates preflight against them,
the complete route set and relevant pending/unknown operations, then atomically
sets the allocation gate and stores the authority and effect identities. A changed
target generation or publication requires fresh review, not silent repinning.

The original directory revision is checked at begin. The transaction returns the
authorized post-begin revision. Each owner admission and final activation checks
that lineage and the pinned active/default/target fields. Maintenance evidence writes
must not masquerade as unrelated selection changes; any authorized directory-revision
transition is recorded with its predecessor and review identity. An unrelated revision
or selection change invalidates new admissions, even if selection later changes back.
No code may read a fresh revision and use it to activate an old review's target.
Final activation also requires the still-active review/driver and its gate, affirmative
end and cleanup evidence for every end-requiring effect, and no unresolved prerequisite.
Recovery revokes this finalization authority as well as new end admissions. Late
results may improve reporting but cannot activate the target after recovery.

Readiness is affirmative preflight evidence, not a promise that a service cannot
subsequently fail. Observed target failure or changed identity stops new submissions;
owner admission checks current persisted target authority atomically. The controller
revalidates readiness/publication before subsequent submissions and final activation.
These external checks supplement, never replace, the transactional authority fence.
An external failure after admission can yield a partial update, not permission for
fallback selection or a claim that preflight guarantees availability forever.

## 5. Durable driver and effect state

Beginning a new review grants one driver UUID to the winning caller, once. A duplicate
`updateAll` observes the stored review/results; it does not receive a driver grant or
start its own submission loop. Existing grants are not reissued on reconnect. The
UUID is an attribution/fencing identity under existing private-directory and local-RPC
trust boundaries, not a new authentication scheme.

Review authority is `active` or irreversibly `revoked`; gate ownership and accumulated
results are separate facts. Completion, explicit cancellation after begin, or recovery
revokes remaining admissions before releasing the gate. No review returns to active.
There is no time-based expiry, replacement driver or automatic continuation.

Per-effect admission is `notAdmitted`, `admitted` or `revokedBeforeAdmission`.
Only `notAdmitted` can become `admitted`, and only an executing exact owner can
perform that transition. Revocation freezes every unadmitted effect against future
admission. It never changes an admitted effect into a cancelled one.

PTY evidence is `unconfirmed` or positively `ended`. Owned-cleanup evidence is
`unconfirmed`, positively `confirmed`, or sticky failure/uncertainty according to the
existing attempt-cleanup contract. A successful effect requires both affirmative
PTY end and affirmative owned cleanup. PTY end with incomplete cleanup is a visible
partial effect, even when the existing capacity rules release its live charge.
Missing rows, quiet output, disconnects and new generations provide neither fact.

## 6. Final owner admission and execution lifetime

The owner first acquires an exact-attempt mutation/termination permit, preventing
conflicting maintenance or upgrade execution and route/attempt substitution while
validation suspends. It verifies the local record, terminal, original generation
and existing ownership/cleanup constraints. Failure releases the unadmitted permit.
Ordinary End remains independently authorized; a concurrent operation on the same
attempt is serialized by existing attempt safety, not by possession of the driver.

Immediately before the **first** destructive intent or owned-service cleanup, the
owner calls the directory's maintenance-admission transaction. In one transaction it:

1. Resolves and exactly matches the review, driver, effect, record and owner generation.
2. Requires active review authority, its allocation gate and authorized selection lineage.
3. Revalidates the full reviewed routes and relevant pending/unknown work, and pinned
   target/publication/default authority. Positive end facts on unchanged reviewed
   attempts do not expand the set or require new permission.
4. Inserts the durable admission and its executor identity only if absent.

The executor identity binds the owner generation and a unique invocation UUID minted
by that owner for this execution. Only the invocation receiving an affirmative
**new admission** result can execute. The durable row is the linearization point;
no SQLite transaction is held during process cleanup or termination.

The owner keeps its attempt permit across all subsequent awaits through end/cleanup
result publication or an explicitly recorded uncertain exit. Revocation after admission
does not invalidate this already-owned execution. The owner must not recheck revocation
and call the admitted effect cancelled, nor widen its terminal set. In-process permit
release does not erase the durable admission. If commit acknowledgement itself is
uncertain, the invocation must not assume it won and start effects; querying establishes
status, not a replacement execution grant. Conservative unresolved admission is allowed.

Recovery uses the same directory transaction serialization to revoke authority and
clear the gate atomically. A failed commit clears neither. Thus admission-before-recovery
permits that original execution to finish; recovery-before-admission rejects the delayed
request. No await gap between a caller check and an owner call can bypass this ordering.

## 7. Duplicates, crashes, cancellation and observation

An `endForMaintenance` duplicate may join the matching live invocation in the same
owner process or return its durable status. It never invokes termination again. After
owner crash, the stored admission cannot launch another invocation, including in a new
generation. There is no reboot/replay/reclaim path. At-most-one admitted execution
submission is guaranteed; exactly-once external outcome is **not** promised across
crashes. An admitted but never-started effect may remain unresolved indefinitely.

The RPC envelope still validates the current connection generation. An end request
whose embedded original owner differs is rejected. A read-only status query may ask
the same Host ID's current generation about an older effect: it returns only retained
durable evidence and cannot inherit execution authority. An unavailable/retired owner
can also be reconciled from directory evidence without starting that owner for history.

`maintenanceStatus` is nonmutating: no revocation, gate release, admission, cleanup,
resubmission, target activation or result synthesis from absence. Unknown identities
fail visibly rather than becoming new effects. Matching duplicates remain observable
after revocation, gate release and later reviews.

Cancellation before confirmation/begin has no effects. Cancellation after begin
explicitly revokes remaining admissions and releases the gate through the recovery
transaction. Cancellation or transport loss after admission is not proof of cancellation
of the effect. Existing owner execution must retain responsibility for its admitted
work rather than granting permission to a replacement caller.

Explicit GUI reconnect recovery first revokes new admissions and releases the gate,
then queries evidence and updates the aggregate result. It never resubmits destruction.
Owner evidence publication remains legal after gate release: it matches the immutable
admission/executor and appends monotonic facts, without requiring an active driver.
Late affirmative PTY/cleanup acknowledgements can improve an unresolved aggregate;
they cannot erase sticky failure or manufacture cleanup from generic operation-ended
state. Reordered results merge by evidence identity/revision, never last-writer-wins
replacement of stronger facts. Revocation does not finalize all outcomes permanently.

Uncertain admitted attempts retain their original ownership and existing capacity
charges until existing affirmative end/accounting rules allow release. Gate release
admits unrelated new work only within the global limit of 32; it does not free unknown
reservations, reset operations or authorize successors. Subsequent reviews cannot
mint a second maintenance executor for an attempt with unresolved prior admission.
Neither recovery nor a status query grants new cleanup or recreation authority.

## 8. Wire and storage compatibility

Keep `HostHello.version == 1`. Add optional integer `maintenanceRevision` to hello
and runtime information. Revision 1 is advertised only by a managed owner enforcing
this complete contract. This amendment supports exactly revision 1; absence, invalid
values and unrecognized revisions do not imply support. Both client and server check
maintenance support in addition to existing lifecycle/transfer prerequisites.

| Client / Host | Required behavior |
| --- | --- |
| New client / maintenance-capable Host | Negotiate before transmitting new operations; server validates capability, request generation, identity and durable authority. |
| New client / older or malformed-capability Host | Refuse maintenance before any end; send no unknown maintenance operation and never fall back to bare IDs. Compatible attach and ordinary controls remain available. |
| Older client / new Host | Existing wire-1 requests remain supported under their existing ownership checks; ordinary End is not reclassified as maintenance. |
| Mixed owner capabilities | Preflight refuses the all-at-once maintenance action before any end-requiring owner is submitted. |

Wire compatibility does not imply writable directory-schema compatibility. Use a
distinct private schema version **6** for the stronger review/driver/effect authority;
validate its exact required layout before writing. Reject schema 5 and other older
managed layouts intact, with an explicit unsupported-layout error. Do not migrate an
old `ending` row, silently create an empty replacement database, delete existing data,
or mint approval from phase history. Existing schema-5 writers must reject version 6
before writes; schema-6 readers must reject a forged/missing authority layout.

This relies on the managed directory being private and unreleased. The cost is an
explicit compatibility block for existing development directories, not a transparent
upgrade. Any future data migration requires separate approval. This document authorizes
no reset, personal Host replacement, service stop or installation. Already connected
compatible old Hosts can retain ordinary control paths, but no older binary gains
write access to the new authority layout merely because wire version remains 1.

## 9. Preserved domains and enforcement dependencies

Task8 `source_end_admissions` remain a separate nonrevocable authority domain. They
must not be reused as Task10 driver permission or revoked by maintenance recovery.
Unknown target reservations and sticky attempt cleanup retain their existing semantics.

Task9 authenticated historical imported routes may have no live operation. They are
validated as historical bindings, not rejected solely for that absence and not assigned
new live charges or invented cleanup acknowledgements. Interrupted/uncertain history
retains its existing classification. Adoption provenance is immutable and is not the
current default or target-selection authority.

Owner receipts prove owner facts only. Retirement still needs exact-generation and
original-instance authority before unregistration, successful unregistration, authenticated
publication and actual resource-unmapping proof valid at deletion; otherwise defer.
Inspection cannot authorize deletion, and a receipt cannot prove full retirement cleanup.
These are existing enforcement requirements, not redesigned by this amendment.
Production connection reconciliation and observable storage/error channels remain required;
defining this protocol does not establish that those integration paths are implemented.

## 10. Future safety validation and evidence gates

The separate implementation plan must cover these observable schedules, using controlled
directory/owner boundaries and external-boundary fakes, not personal services or inventory:

| Schedule | Required observable result |
| --- | --- |
| A awaits; B recovers and clears gate; A reaches owner admission | A rejected without new destructive intent; unrelated allocations may proceed. |
| Owner admission commits; recovery follows before cleanup starts | Original invocation may finish; status remains admitted/unresolved until affirmative evidence, never cancelled. |
| Concurrent duplicate `updateAll` and duplicate end requests | One driver and one executor per effect; others observe/join only. Conflicting identities fail closed. |
| Lost admission/reply, owner crash, reordered results, new generation | No replay or new executor; old authority remains attributable; only positive monotonic facts improve results. |
| Selection changes away and back, or target/publication changes during awaits | New admissions and stale activation fail; no fresh-revision laundering. |
| PTY ends but owned cleanup is unconfirmed/failed | Partial outcome; no successful effect or full-update claim; capacity follows existing accounting independently. |
| Task9 historical routes lack live operations | Valid history preserved without fabricated end/cleanup facts or new live charges. |
| Reconnect and late outcome after gate release | Status query stays read-only; explicit recovery revokes first; late evidence updates aggregation without destruction. |
| Missing/malformed capability anywhere required, or unusable target | No maintenance end is submitted; ordinary End/attach retain compatibility. |
| Old/invalid schema or storage commit failure | Data preserved; authority not minted; failed revocation cannot falsely release the gate. |

Future implementation requires genuine behavioral regression evidence and applicable
repository checks, followed by independent review of all open findings. Fake boundary
results do not establish native mapping, service, GUI, provider or physical-crash
acceptance. No tests, builds or runtime acceptance are claimed by this document.

## 11. Draft self-review and approval gate

Inline self-review checked placeholders, contradictions, scope and ambiguity. Admission
and revocation share one transactional ordering point; executor identity is per invocation
and cannot be recovered as new permission; evidence remains writable after gate release
without changing authority; status is read-only; selection does not use a refreshed CAS;
and client preflight is explicitly not the owner fence. Conservative uncertainty after
crash is intentional, not an unspecified retry mechanism. No unresolved material design
question is deferred to implementation in this draft.

**STOP: written-spec approval authorizes the separate planning stage only.** The user
approved writing an implementation plan on 2026-11-03. Implementation-plan approval
and execution confirmation remain outstanding; Task10 fixround1 and Task11 have not
been authorized by this amendment.
