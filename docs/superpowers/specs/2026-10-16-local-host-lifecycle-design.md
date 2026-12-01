# Local Host Lifecycle and Client Attachment

- **Date:** 2026-10-16
- **Status:** User-approved architecture (2026-10-16)—feasibility unverified; implementation not authorized.
- **Amended by:** [Phased delivery and G1 revision](2026-10-19-phased-delivery-design.md) — §8 presentation contract and budget, §12 G1 criteria and gate order.
- **Scope:** Local macOS Host lifetime and client attachment, with a future SSH boundary.
- **Baseline:** [Foundation design](2026-10-15-muxhaven-foundation-design.md), [AGENTS.md](../../../AGENTS.md), and [README.md](../../../README.md).

The user approved this architectural direction and its defaults on 2026-10-16. Approval is not runtime evidence or implementation authorization. Existing AGENTS.md, README, foundation guidance, and source/type contracts remain operational until separately authorized reconciliation; this document does not silently reinterpret source or supersede the entire foundation specification.

## 1. Intent and decision status

MuxHaven is a macOS multi-TUI workbench: several shells and coding harnesses share one terminal/session and attention interface. Tasks should continue when a user switches tabs, closes a terminal view, or quits the GUI.
Later, a client on either of two Macs should reach the owning Mac through the same ownership boundary, rather than relocating its processes.

- **Approved user constraint:** manage only PTYs that MuxHaven creates. Never adopt another terminal application's sessions or discover processes to take them over.
- **Existing invariants:** Host owns PTYs and screen state; views attach/detach; Core is Foundation-only; Host has no SwiftUI dependency.
- **Existing invariants:** terminal and harness identities are distinct; silence/disconnection is not success; OpenCode TUI v1/v2 need independent compatibility verification.
- **Existing security invariant:** remote writing requires explicit authorization; no publicly exposed control endpoint by default.
- **Approved architectural direction:** an independent local background Host in V1, Host-scoped terminal identity distinct from UI tabs, and the lifecycle/control defaults below; implementation reconciliation remains separate.

The repository currently has models, a status reducer, an in-memory registry, and an empty UI shell. It has no working PTY, canonical emulator, daemon, attachment transport, or OpenCode adapter; architecture approval does not change that status.

## 2. Alternatives and recommendation

| Approach | Benefit | Cost / limitation |
| --- | --- | --- |
| Host library inside the GUI process | Smallest initial deployment | GUI exit/crash ends the owner; does not meet the desired detach/exit lifetime. |
| Dedicated per-user launchd Host **(recommended)** | Independent GUI lifetime; one local owner; future SSH can reuse the boundary | Requires service registration, local IPC, and macOS lifecycle validation. |
| Delegate MuxHaven-created sessions to tmux | Existing detachment and multiplexing | Adds an external lifecycle/screen authority and compatibility dependency; does not remove renderer/status integration work. |

Recommend the dedicated Host, without a tmux requirement or takeover of existing tmux sessions.

## 3. Deployment and responsibility

- Run one per-user LaunchAgent in that user's macOS GUI login domain, not a root LaunchDaemon or system-wide service.
- The GUI requests service availability through the supported macOS registration/start mechanism; registration failure is visible, not an in-GUI fallback that changes lifetime semantics.
- The Host remains available after the last GUI connection closes. GUI quit must not unregister or stop it.
- Scope the promise to a healthy Host during the GUI login session. Logout, Host failure, OS termination, and reboot can end terminals.
- launchd restarting the Host restores service availability, **not** the original PTYs, screen state, or tasks. Never automatically rerun their commands.

| Component | Approved architectural responsibility |
| --- | --- |
| `MuxHavenCore` | Foundation-only identities, lifecycle/status values, and normalized contracts; no PTY, UI, or transport implementation. |
| `MuxHavenHost` | Session catalogue, PTY/process ownership, canonical terminal state, attachment grants, and harness monitoring. |
| Host service executable | Thin launchd entry point around Host functionality; target name and packaging are not selected here. |
| `Apps/MuxHavenMac` | Session list, client-local tabs, rendering/interaction, and explicit management actions. |

The local API boundary exposes list, create, attach/snapshot/subscribe, detach, request/release/take control, input, resize, terminate, and forget operations; the Host validates all of them.
Keep the current monorepo; do not create speculative Protocol/Transport packages or mobile targets now.
Service registration, application packaging, and sandbox compatibility must pass the macOS gate in section 12 before this deployment can ship.

## 4. Identity model and required reconciliation

| Identity | Approved architectural meaning |
| --- | --- |
| `HostID` | Durable random identity for one user's Host installation on one Mac; not a hostname, PID, connection, or liveness claim. |
| `TerminalSessionID` | UUID of one Host-created terminal lifetime, always addressed together with its `HostID`; never reused for a replacement process. |
| Client-local tab identity | One GUI presentation; closing/recreating it neither deletes nor recreates the terminal. |
| Attachment identity | Client/connection-scoped association between a view and a terminal; the Host tracks its grant, but the identity is not durable or reused after reconnect. |
| `HarnessSessionID` | Provider-supplied harness session identity, scoped by the owning Host/provider-instance context; not a terminal or attachment ID. |

Each Host start also has a fresh runtime generation, distinguishing current observations/grants from stale ones while keeping the same durable `HostID`. Neither a raw harness ID nor a PID is sufficient authority to address a terminal.
A shell may have no harness session; a TUI may change harness sessions; several terminals may refer to the same harness session.

**Approved direction; reconciliation not yet authorized:** current `SessionIdentifiers.swift` calls `TerminalSessionID` a tab ID, and `TerminalSession.swift` describes tab metadata rather than a PTY.
The current `SessionRegistry` indexes those tab models without PTY ownership. Architecture approval must not silently reinterpret those types; their current contracts remain operational.
A separately authorized follow-up must reconcile AGENTS.md, README, the foundation baseline, types, and tests: move presentation metadata to a client tab model and represent Host terminal records separately.
This document edits none of those files and claims no existing migration or persisted terminal catalogue to convert.

## 5. Lifecycle and discoverability

The Host catalogue, not the set of open tabs, is the source of terminal discoverability. The GUI always offers a Sessions list containing live detached terminals and retained ended records.

| Operation / event | Approved design behavior |
| --- | --- |
| Create | An explicit owner action creates a new terminal ID, PTY, and owned launch child. Report startup failures; never show a failed spawn as running. |
| Attach | Resolve an existing Host-qualified terminal, synchronize state, and grant the declared access mode. Attaching does not launch a command. |
| Detach / close tab | Remove that attachment only. Keep the terminal in Sessions; do not signal processes, delete its record, or cancel harness work. |
| Switch tab / hide window | Change presentation only. Keep process lifetime and control grant; do not send a hidden/zero-sized viewport as a resize. |
| Quit / GUI crash | Connections close and their grants are released; a healthy Host keeps running terminals and processing output. |
| Terminate | An explicitly confirmed, owner-authorized management action requests bounded shutdown of the owned terminal under the safety rules below. Not equivalent to detach or harness cancellation. |
| Natural exit | Observe the owned launch child's exit, record its exit result, reject further input, drain already available output for at most two seconds, and publish the ended state. |
| Forget record | Explicitly forget an ended record and its in-memory screen, or a client-local lost reference. Reject forgetting a live Host record; offer terminate separately. |
| Host restart | Begin a new generation with an empty live catalogue. Previously observed references become lost, not running or successfully completed. |

Creation needs duplicate suppression within one Host generation so a lost reply cannot create a second terminal on retry. After a Host restart, never replay an uncertain create automatically; report uncertainty instead of rerunning a command.
An ended terminal cannot resume under its old identity. Starting again is a separate explicit create.

### Termination safety

- Local socket authentication establishes the owner scope; destructive management also requires an explicit user action and confirmation naming the target terminal.
- A read-only attachment alone grants no termination authority. Detached terminals remain manageable through the authenticated owner's Sessions list.
- Resolve the current Host generation and owned launch record; never accept a client-supplied PID/process group as the target.
- Account for shell job control: the foreground job group can differ from the initial shell group. Signal only groups whose current identity and membership in the MuxHaven-created OS terminal session are verified.
- Request shutdown with TERM, allow a two-second grace, then use KILL only for still-verifiably-owned groups; close the PTY and reap the owned child as part of cleanup.
- Never signal a stale/reused PID or process-group ID, search by process name, or kill a broad descendant tree. If safe ownership cannot be proven, report incomplete cleanup rather than signal speculatively.
- Descendants that deliberately daemonize outside the owned terminal session are not a containment guarantee and are not chased into unrelated sessions.
- Shutdown/exit races are idempotent. Remaining owned jobs and incomplete cleanup must be visible; a shell exit alone is not proof that every descendant stopped.
- On natural launch-child exit, use the same verified-ownership cleanup for remaining terminal jobs; do not wait indefinitely for inherited PTY descriptors or widen the ownership boundary.

## 6. Attachment control and dimensions

Use **one controlling attachment per terminal**, holding both keyboard/paste input and PTY resize privileges.
These remain conceptually separate capabilities, coupled for this local release; a future change separating them needs its own review.

- Creating a terminal may grant the requesting attachment control. Additional attachments are read-only, with the mode and current owner shown explicitly.
- A normal control request succeeds only when the grant is vacant; return a visible denial otherwise, never a silent downgrade or takeover.
- An authenticated owner may explicitly confirm **Take Control** of a named terminal. The Host atomically revokes the previous grant, notifies both attachments, and rejects the old grant's subsequent input/resize before enabling the new one.
- A disconnected controller loses its grant when the Host detects connection loss. Reconnect creates a new attachment; input remains disabled until synchronization and a fresh control grant succeed.
- The Host starts at 80 columns by 24 rows, then accepts validated dimensions only from the controller's visible viewport.
- Keep the last canonical dimensions when no controller is attached. A hidden tab keeps its existing dimensions; foreground selection alone does not resize other terminals.
- Read-only views scroll or letterbox the canonical grid; their window sizes never reflow or resize the PTY.
- Exited/lost terminals have no input/resize controller. Session-list management permissions are distinct from terminal input grants.

Local V1 supports one GUI application instance per Host, with multiple local view attachments; a second GUI process must fail visibly rather than replace it. This is not a promise of multi-device collaboration or remote takeover authorization.

## 7. Orthogonal state and reconnection

Do not compress these independent observations into one success/failure indicator:

| State axis | Meaning |
| --- | --- |
| Host reachability | Whether this client can communicate with the owning Host, including whether its runtime generation changed. |
| Terminal process lifecycle | Starting, running, exited with an observed result, or lost after a confirmed runtime change/loss of Host ownership; mere unreachability does not establish loss. |
| Harness execution / monitoring | Explicit provider execution result and monitoring connectivity/freshness, if supported; otherwise unavailable. |

Host unreachable means process liveness is unknown to that client, not that the process exited. A zero shell exit code is not harness success; a user terminate request is not an authoritative harness cancellation event.
A harness may finish while its shell continues running. Retain the last known execution observation with freshness information rather than inventing a new result.
After reconnect, reconcile the current Host generation, terminal catalogue/process observations, screen, and authoritative harness snapshot when available.
The current `AgentStatusTracker` is only a small reducer; it does not already implement this multi-axis model or monitoring recovery.

## 8. Canonical screen and ordered synchronization

The Host is the sole PTY-output reader and owns the authoritative terminal emulator, including dimensions, screen buffers, cursor, terminal/input modes, and bounded scrollback.
It also owns terminal-generated device replies; clients must not duplicate replies by independently consuming output as another active emulator.
No renderer/parser/backend has been selected or validated.

The local attachment contract is semantic, not a frozen wire schema:

1. A Host-generation/terminal-scoped ordered sequence identifies state updates.
2. Attach obtains a coherent canonical snapshot at sequence N and then updates strictly after N; snapshot creation and stream registration must not leave a gap.
3. The snapshot includes the state needed for correct rendering and input encoding, not merely visible text or an arbitrary tail of PTY bytes.
4. Clients detect sequence gaps, incompatible state, or invalidation, mark the view stale, disable input, and obtain a fresh snapshot before continuing.
5. Slow clients never block PTY draining or canonical parsing. Use bounded per-attachment queues; invalidate queued deltas and require resync, or disconnect the client, when a queue exceeds its limit.
6. Never silently drop PTY bytes before canonical parsing or present a lossy client replay as synchronized. Repeatedly slow clients may be disconnected without terminating their terminals.

Initial caps are 32 live terminals, a 512-column by 256-row grid, 2,000 scrollback lines and 64 MiB of canonical/parser state per terminal, and 1 MiB of queued updates per attachment.
Cap each snapshot at 64 MiB and transfer it in bounded frames outside the delta queue; reject oversized requests/payloads and treat canonical resource exhaustion as a visible screen failure, not silent truncation of live output.
Do not keep an unbounded raw-output log as a substitute for snapshots.
The renderer/parser consistency proof in section 12 is a prerequisite, not an assertion that an existing library supports this model.

## 9. Local IPC and trust boundary

- Use a Unix domain socket in a private, OS-provided per-user runtime location; no public TCP/WebSocket endpoint in the local release.
- Require an owner-only runtime directory (0700) and socket (0600), owned by the expected UID. Reject symlink/untrusted path components and unexpected file types.
- Verify peer UID using OS peer credentials on both sides; filesystem permissions or a claimed user/Host ID alone are insufficient.
- Serialize Host startup with exclusive instance ownership. Connection failure alone does not prove an endpoint is stale.
- Remove only a proven stale socket in the verified private directory while holding exclusive ownership; use race-safe filesystem operations. Never blindly unlink an arbitrary path or another live Host's endpoint.
- If ownership or cleanup is uncertain, fail visibly rather than weaken permissions, switch to a public location, or replace the endpoint.
- Treat same-UID applications as inside the local trust boundary. UI confirmation prevents accidental destruction; it does not isolate the Host from malicious code already running as that user.
- Validate message sizes, session ownership/generation, attachment mode, and operation permissions before acting. Unknown/stale IDs return an error, not an implicit create.

MuxHaven must never inject credentials into process argv or persist credentials by default. Keep credentials, shell environments, command arguments, terminal content, and arbitrary user paths out of diagnostic logs by default; user-entered commands are not safe log content.
Choose shell startup/environment handling deliberately during the macOS probe; use normal user shell configuration without rewriting Oh My Zsh or other shell files.

## 10. Retention, persistence, and failure handling

- Persist only the random `HostID` in protected per-user application storage (0700 directory, 0600 file). No command replay journal or persisted PID authority.
- Keep the session catalogue, screen/scrollback, harness observations, and attachment state in Host memory; no transcript or terminal-content persistence by default.
- Retain at most the latest 100 ended records in the current Host lifetime, until explicit Forget or oldest-first eviction. Keep only identity/label, observed exit/status metadata, and the bounded final screen; discard ended scrollback. This is not transcript persistence and never evicts live detached terminals.
- Forget or retention eviction discards the ended record and its screen; an open viewer is told that the record expired, not left pretending it is live.
- Host restart clears that in-memory history. Any client-held tab references to the old generation become lost/unavailable; never reconstruct a live session from a PID or silently relaunch it.
- Present the catalogue as belonging to the current Host runtime, not as a durable history of all prior tasks. A new empty catalogue does not prove earlier work completed.
- Spawn/registration/socket failures are explicit errors. A failed attachment does not terminate an existing terminal; a failed create does not produce a running placeholder.
- If canonical parsing fails or exceeds a hard resource limit, stop consumption for that terminal, allow bounded OS PTY backpressure, and report an unusable/unsynchronized screen with input disabled. Require explicit termination/recreation rather than silent data loss, automatic rerun, or an independent client emulator; other terminals must remain unaffected.

Keeping processes alive across Host crash, preserving their final output, or restoring a catalogue after logout/reboot is outside this promise. OS PTY closure may end jobs; some descendants may outlive the Host. Neither survival nor complete cleanup is guaranteed across a Host crash.

## 11. Future SSH boundary and approved roadmap direction

A future SSH Bridge transports the same Host operations and attachment semantics to the remote Mac's Host; it does not create or own the managed PTYs itself.
Each Mac owns its own terminals, canonical screen, and provider monitoring. SSH loss only detaches the remote client; it is not a success signal or termination request.
SSH authentication is not implicit MuxHaven write authorization. A separately reviewed remote actor/consent policy is required before forwarding owner-privileged commands; do not expose the raw local socket as a supposedly read-only remote service.
No SSH wire schema, listener, remote provisioning, or browser API is specified here.

**Approved roadmap direction, pending operational documentation/source reconciliation:**

- **V1.0:** local background Host, macOS tabs, interactive shell/generic TUI, and verified OpenCode integration.
- **V1.x:** dual-Mac SSH attachment, remote creation, and reconnect using the same ownership boundary, after remote authorization/security review.
- **V2:** additional iPhone/iPad/browser clients after the Host contract proves stable.

Existing AGENTS.md/foundation wording keeps 1.x local and cross-device in 2.x; README also defers the background service to 2.x.
The approved direction above differs from those baselines; it does not silently amend them. Their operational wording remains in force until a separately authorized reconciliation records the approved direction consistently; unrelated foundation requirements are not superseded.

## 12. Validation gates and acceptance criteria

These are validation requirements, not instructions to run probes now; none has been performed through authoring or approving this architecture.
Before an implementation plan commits to backend-, snapshot-, or attachment-dependent tasks, a separately authorized compatibility probe must establish feasibility of the canonical Host emulator/GUI renderer boundary. No backend or renderer is selected or proven here; all gates must pass before shipping.

- **Headless terminal proof:** select a backend only after showing Host-side parsing and a consistent GUI renderer can restore primary/alternate buffers, cursor/modes, Unicode, scrollback, input encoding, mouse/paste behavior, resize, and device replies without duplicate parsing/replies.
- **macOS ownership proof:** verify launchd GUI-session registration, GUI-exit independence, shell/Oh My Zsh startup, PTY job control, safe process-group shutdown, bounded draining, and logout/Host-restart behavior on supported macOS.
- **Transport/snapshot proof:** demonstrate gap-free snapshot-plus-stream attachment, bounded snapshot transfer and client queues, invalidation/resync, and isolation of slow clients from PTY processing.
- **Packaging/security proof:** verify registration/permission UX, private socket setup and stale cleanup, peer credentials, filesystem races, and process-identity checks. Do not claim Linux model tests validate these properties.

If a gate fails, stop dependent work and request revision of the approved contract or a narrower release before choosing production dependencies; do not conceal the failure behind an unsupported library or speculative API.

| Acceptance scenario | Required observable result |
| --- | --- |
| Switch/close tabs; quit or crash GUI | Same live terminal remains discoverable and keeps running while its Host is healthy; reopening attaches without rerunning the command. |
| Last attachment disappears | No terminate/cancel event; Host keeps canonical state at the last dimensions. |
| Second local view attaches / requests takeover | Read-only by default; explicit authorized Take Control atomically revokes the old grant; stale input and resize are rejected. |
| Hidden/read-only viewport changes | No unintended PTY resize; canonical character-grid layout stays consistent. |
| Reconnect during output / slow consumer | Snapshot and ordered updates converge, or explicit stale/resync state; other clients and PTY processing continue within resource limits. |
| Natural process exit / harness disconnect | Process result, monitoring loss, and explicit harness outcome remain distinct; none invents success. |
| Terminate with shell job control / stale ID | Only verified owned groups are signalled; stale/unverifiable ownership causes a visible refusal or incomplete-cleanup result. |
| Host restarts / old client sends commands | Fresh generation; old references/grants rejected; no live reconstruction or automatic command execution. |
| Ended record is evicted or forgotten | Bounded memory is reclaimed; viewers see expiration; unrelated/live records remain untouched. |
| Socket collision, bad UID, or unsafe path | Refuse startup/access safely; do not unlink another endpoint or relax permissions. |

Future validation must combine model/contract tests with macOS process, IPC, and GUI integration tests; no runtime pass is claimed here.

## 13. Exclusions and approval boundary

Excluded: external-session takeover; Host-crash/reboot PTY recovery; automatic command reexecution; durable transcripts; distributed process migration; multi-writer or silent takeover; concurrent GUI processes; remote transport implementation; mobile/web APIs; renderer dependency selection without proof.

The background-Host lifetime, terminal/tab identity separation, one-controller policy, termination semantics, bounded in-memory retention/no Host-restart recovery, and roadmap direction are approved architectural decisions, not verified capabilities.
Compatibility validation planning is the next authorized stage; dependent product implementation planning must wait for the feasibility gate in section 12.
No approval here amends AGENTS.md, README, foundation text, or source contracts automatically, or authorizes product changes, dependency installation, probes, builds, or commits. A validation plan requires separate user review and an execution-method choice before execution.
