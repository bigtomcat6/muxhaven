# Persistent terminals and OpenCode conversation recovery

Date: 2026-10-24, Australia/Sydney.

Status: **Approved by the user on 2026-10-24. Implementation is authorized immediately after writing the plan.** The user approved the full retention direction and added quit-time termination choice plus consent-based OpenCode `-s` recovery after interruption. The subsequent user approval explicitly authorizes plan creation followed by direct implementation without another plan-review pause.

## 1. User outcome

MuxHaven must retain every workbench session until the user explicitly removes its record. Exiting the GUI must offer a choice between keeping its tasks running in the background and ending them while retaining their records. A GUI crash must not end tasks owned by a healthy background Host.

After a Mac restart, logout or Host crash, MuxHaven must show retained sessions and ask whether to restore eligible sessions. For OpenCode, restoration starts a new terminal using the recorded OpenCode conversation ID and the configuration file selected for that session. Restoration requires an explicit user choice; startup alone must not execute recovery commands.

Names, groups, pins, launch directory, selected OpenCode configuration and recovery information must survive application relaunch and Host generation changes. Existing saved configuration references remain references to their original files.

## 2. Architecture decision and prior-design amendments

Use one independent, per-user background Host. This follows the approved direction in [the local lifecycle design](2026-10-16-local-host-lifecycle-design.md) and implements Phase 3 of [phased delivery](2026-10-19-phased-delivery-design.md). A single Host can reuse the existing PTY, canonical screen, attachment and harness-monitoring implementation. Per-terminal daemons would isolate individual owner failures but require substantially more lifecycle and IPC coordination; they are not selected for this scope. No tmux dependency is introduced.

This specification proposes the following explicit amendments:

- GUI quit no longer calls `endAll`/`LocalTerminalHost.shutdown` unconditionally. It either disconnects or requests termination of the selected set of owned terminals before disconnecting.
- Lifecycle design §10's memory-only catalogue becomes a durable workbench catalogue. Runtime screen/scrollback and attachment grants remain memory-only.
- The current 100-ended-record cap applies to retained **runtime screen objects**, not durable session metadata. Older session records remain discoverable through a paginated catalogue; records are not silently removed by a retention count.
- A confirmed Host restart marks former live attempts interrupted. It does not reconstruct an old PTY or reuse its identity. Explicit recovery may create a new attempt for the same workbench entry.
- OpenCode recovery descriptors are allowed to persist as minimal typed metadata. Arbitrary command lines, prompts, full environments, credentials and terminal transcripts are not persisted for replay.

```mermaid
flowchart LR
    GUI[macOS interface] <-->|private local IPC| Host[Background Host]
    Host --> PTY[Owned terminals and live screens]
    Host --> Store[Durable session metadata]
    PTY --> OC[OpenCode]
    OC --> OCHistory[OpenCode-owned conversation storage]
```

`MuxHavenCore` stays Foundation-only. `MuxHavenHost` retains PTY/screen/monitor ownership and gains the durable catalogue and local service boundary. A thin executable starts the service. The Mac app becomes a client and renders Host-generated presentation data. Raw PTY output is never forwarded to the client.

## 3. Identities and record contents

Introduce a durable workbench `SessionRecordID`, distinct from each runtime `TerminalSessionID`. The sidebar selects a workbench record; that record may have several historical terminal attempts but at most one current live/recovering attempt. OpenCode's `HarnessSessionID` remains a third, independent identity.

Persist these fields, using a versioned schema:

| Category | Durable values |
| --- | --- |
| Workbench identity | Record ID, Host installation ID, created/updated timestamps |
| Presentation | User name, group/workspace assignment, pin, read/attention acknowledgement, stable ordering information |
| Launch context | Original launch kind, last confirmed active harness and whether it ended, launch directory and verified OpenCode project/worktree directory when available |
| Configuration | Default versus selected original-file reference; selected reference ID, name and absolute path snapshot for this record |
| Runtime history | Attempt ID, Host generation, observed lifecycle/end reason and last explicitly observed agent result with observation time |
| OpenCode recovery | Conversation ID, evidence source/time, identity confidence, project/storage scope needed to locate it, and the configuration reference used for that launch |
| Recovery operation | Idempotency ID and state sufficient to prevent a repeated click or lost reply from launching a second attempt |

Do not persist a PID as authority. Do not persist full command arguments, shell environments, file contents, credentials, prompts or terminal output. Record names and paths are deliberately retained application metadata and must not appear in routine diagnostic logs.

A recreated terminal always gets a new `TerminalSessionID`; the original attempt remains ended/interrupted under the same sidebar record. Recovery must not create duplicate sidebar entries.

## 4. Durable storage and crash behavior

The Host is the single writer for the durable catalogue, including record rename, group and pin changes. The GUI's presentation store becomes a projection of committed records. Existing general preferences and the saved configuration library remain in their existing store.

Use system SQLite in protected per-user Application Support storage, with schema migrations, transactions, WAL and full synchronous durability. No third-party database package is required. The database, WAL/SHM and parent directories must retain owner-only permissions; reject unsafe files or links. Keep the existing race-safe filesystem discipline for directory/instance ownership.

Commit creation intent before process allocation and commit structural changes, verified conversation IDs, configuration changes and end reasons before acknowledging their durable success. Coalesce nonessential activity timestamps; do not write on every PTY byte or timer tick. A startup reconciliation marks old-generation in-progress attempts interrupted, never successful and never automatically replayed.

An I/O failure must be visible. A failed save must not be presented as safely retained; already-running tasks need not be terminated because storage is temporarily unavailable. Durability claims cover acknowledged commits, not uncommitted edits or arbitrary storage failure. Database migration/corruption failure must preserve the original files and show an actionable error rather than start an empty replacement catalogue.

On the first upgrade, import the current GUI's known sessions/presentation metadata transactionally if any exist. In-process PTYs cannot be transferred to the new Host. Their entries are retained for explicit restart/recovery after a controlled transition; no live task is silently killed to migrate. Previous process sessions already lost before this feature cannot be reconstructed from the current preferences.

## 5. Quit, crash and background lifetime

When there are live tasks, Quit presents three actions:

1. **Keep tasks running and quit** — detach the GUI, release its attachments/control, and leave the Host, PTYs, canonical screens and monitoring alive.
2. **End running tasks and quit** — name/count the current target records, request their bounded, ownership-checked termination, persist each observed result, and retain the records.
3. **Cancel** — remain in the app.

The first action is the default. Closing a view/window continues to detach only. No implicit command cancellation, record deletion or service unregistration occurs on GUI disconnect/crash. If no tasks are live, Quit simply closes the GUI.

The termination request names Host generation and terminal IDs from the reviewed set. A changed generation or invalid target is an error; it must not broaden the operation to unrelated or newly discovered processes. Incomplete cleanup is reported before the GUI exits or the user explicitly accepts leaving remaining tasks running. Existing safe PTY termination rules remain in force.

The idle Host may remain registered after tasks end. Normal quit does not change background-service permissions. Logout/reboot/Host failure can end runtime attempts; launchd restarting the service restores availability, not those old processes.

## 6. Launch and recovery flow

On every GUI start:

1. Load the retained catalogue for display and connect to the Host through a versioned handshake.
2. Reconcile Host installation/generation and actual live attempts. Mere unreachability is **unknown**, not proof that tasks ended.
3. Reattach healthy live attempts without relaunching OpenCode or rereading their configuration files.
4. For confirmed interrupted attempts and attempts ended by the quit-time termination action, present one recovery sheet with eligible records, last confirmed OpenCode conversation, working directory and selected configuration. Offer **Restore selected**, **Later**, and per-record configuration/session correction. Ordinary naturally ended records stay in history and can be reopened manually.
5. Only after explicit selection, validate the recovery context and ask the Host to create the new attempt. Serialize recovery per workbench record and suppress duplicate requests. Reopening or repeatedly clicking Restore cannot start a second live terminal for that record.

Recovery eligibility uses the last confirmed active harness, not only the original launch kind or the existence of an old conversation ID. If OpenCode had already exited and the shell continued, the default recovery reopens a shell; resuming that earlier OpenCode conversation requires an explicit selection.

Dismissal never deletes records and never schedules delayed automatic recovery. The sidebar retains a Restore action. A transient connection loss must not trigger a recovery prompt or a replacement process.

Restoration of a conversation opens its history; it is not evidence that an interrupted tool operation continued or succeeded. Do not send an automatic prompt, replay the last shell command, add `--auto`, fork the conversation, or substitute `--continue` for an unavailable exact ID.

## 7. OpenCode recovery and configuration fidelity

The installed OpenCode **1.19.3** reports `-s, --session` as the session ID to continue. The [official CLI documentation](https://opencode.ai/docs/cli/) describes the same flag. This was checked through local help, not a completed recovery experiment.

Recovery builds typed executable/argv/environment values, equivalent to:

```text
workingDirectory = recorded OpenCode project directory
OPENCODE_CONFIG = recorded selected original file path   # omit for native default
argv = [opencode, -s, recordedConversationID, <Host-owned monitoring arguments>]
```

Pass the ID as one validated argument. Keep the existing safe startup encoding; never interpolate it into shell source. Both integrated zsh and direct-startup paths must apply the same resume target and configuration scope.

- Preserve the session's original selected-file snapshot even if its saved-library entry is subsequently renamed, reselected or removed. Show the actual recovery path in the preview. Do not silently follow a changed library entry to another file.
- Revalidate that the recorded original file is readable and regular before launch. If unavailable, block that record and offer explicit reselection/default choice; never silently fall back.
- Read the file's latest contents at this **new launch**, consistent with the user's existing preference. Reattaching a still-live process does not hot-reload it.
- Preserve native merging: project configuration may override the selected file. This is documented in the [official configuration precedence](https://opencode.ai/docs/config/) and already selected by the user.
- Do not copy the selected file, print resolved secrets or store its contents. Native parse/provider failures remain visible and do not erase recovery metadata.
- Validate that the recorded conversation is available in the matching OpenCode project/storage context before treating the launch as restored. Missing IDs, deleted history, changed data roots, inaccessible directories and incompatible installed versions keep the record available with a specific error. Do not silently open a new conversation under the requested old ID.
- Store only minimal nonsecret project/storage-scope identity needed for lookup. The implementation probe must establish a supported source for this identity; do not copy the full shell environment as a shortcut. If that scope cannot be verified, require explicit context correction before restoration.

### Reliable conversation identity

A new field records **recovery identity and its evidence**, separately from the last agent-status observation. Current prompt binding is evidence of the last submitted-message session, not a universal getter for the currently selected TUI conversation.

Accept a managed `-s` target only after native lookup and launch selection are verified, or a validated user-prompt event as confirmed evidence. Commit the ID, verified project/storage context and per-launch configuration reference together; a partial descriptor is not ready for recovery. Capture initial conversation creation and TUI selection only after installed-version structural/runtime tests prove their meaning and terminal scope. Ignore child/subagent sessions and other server traffic as automatic recovery candidates.

The installed OpenAPI includes `tui.session.select`, but its description is an instruction to navigate; schema presence alone does not prove that a user changing sessions emits an observable selection notification. Do not claim this integration until tested.

If selection cannot be observed authoritatively, the recovery sheet must label the value **Last confirmed conversation**, show its observation time, and require confirmation of that target or explicit selection from OpenCode's session list for the matching context. Never guess from latest timestamps or silently claim to restore the currently selected conversation. A blank TUI without a confirmed conversation can be reopened as a new TUI, labelled accordingly.

## 8. Local service, IPC and compatibility

Package a per-user LaunchAgent using the supported macOS service mechanism. Registration/approval failures are visible; do not fall back to an in-GUI Host with different lifetime behavior. Do not use a root daemon, public TCP or automatic remote-control exposure.

Use a private Unix socket, validate peer UID on both sides, serialize single-Host ownership, and verify stale endpoint cleanup. Namespace development/test builds so they cannot connect to, replace or terminate the user's production Host. The Host installation ID is durable; generation and attachment/control grants are ephemeral.

The wire protocol covers catalogue and metadata operations, create/recover idempotency, attach/snapshot/subscribe, detach/focus, control/input/resize, terminate/forget and appearance. Validate frame sizes, generation/record/terminal references and controller authority. Disconnect releases grants and subscribers only. Slow GUI clients cannot block PTY draining or grow unbounded buffers; sequence gaps require a fresh Host-generated resynchronization before input resumes.

A service/client protocol mismatch must show an update/reconnect error without spawning a second owner or killing tasks. In this first implementation, replacing a bundle that supplies an active Host is refused, just as replacing the running GUI is currently refused. An explicit update workflow can end tasks while retaining recoverable records; transparent live-Host upgrades are outside scope.

## 9. Retention and other harnesses

Persist all workbench records until explicit removal, with pagination rather than loading unlimited historical screen objects. Removing a MuxHaven record does not delete OpenCode's conversation database or its configuration file. Forgetting a live record remains unavailable; ending a task and deleting its record remain distinct actions.

All MuxHaven-created terminal kinds benefit from background lifetime and retained metadata. This phase implements conversation recovery specifically for OpenCode. A plain shell may be reopened at its recorded directory after user action; arbitrary shell jobs and unverified Claude/Codex resume commands are not replayed. OpenCode history remains owned by OpenCode; terminal output/scrollback remains in the healthy Host's bounded memory and does not survive Host loss by default.

## 10. Acceptance requirements

Use a failing regression before each behavior change and retain current dirty work. Run the full Swift suite and both builds after the final Swift changes. Keep source/build tests separate from actual service and GUI evidence.

Required runtime checks, using isolated application identities/data and synthetic providers:

- Create multiple shells/OpenCode terminals; quit with Keep running, reopen, and observe identical terminal IDs, continuing marker/PID ownership, screens and monitoring.
- Crash only the disposable GUI; reopen and reattach without a replacement task.
- Quit with End tasks; verify safe process termination, retained records and a consent-based recovery prompt on reopening.
- Kill only the disposable Host; verify a new generation, interrupted records, rejection of old grants/IDs and no automatic relaunch.
- Test logout/reboot with a disposable environment or a separately authorized real Mac restart. Fault injection alone is not a real reboot pass.
- Recover two OpenCode conversations with different selected files using `-s`; verify conversation identity/history and independently loaded configuration through nonsecret fixture markers. Test external file edits, native project overrides, missing sources and deleted native sessions.
- Establish whether native TUI selection without a prompt can be captured. If not, demonstrate the Last confirmed conversation confirmation/selection flow and truthful labels.
- Verify the actual OpenCode working directory/storage context, including a shell that changed directories before starting it, subagent traffic and nondefault data roots.
- Verify recovery does not submit a new prompt, automatically rerun tools, or cause model requests in the synthetic provider fixture merely by opening history. Report any incompatible native behavior before claiming this property.
- Exercise double clicks, lost replies, simultaneous clients, shutdown/recovery races, incomplete termination, slow attachments, malformed/oversized IPC, incompatible protocols and unsafe runtime/database paths.
- Reopen after a committed metadata save and abrupt owned-process termination; verify all record fields, pins, groups, read state and selected references. Test database migration/write failure without destroying retained data.
- Retain more than 100 ended metadata records without losing sidebar history while enforcing the runtime screen cache limit.
- Verify the signed local bundle, service registration/background lifetime, saved configuration library and original files. Do not overwrite a running bundle or disturb user-owned terminal processes.

## 11. Review boundary

This document was reviewed and approved by the user. It does not register a service, change quit behavior, migrate preferences, launch a recovery command or authorize a machine restart. The user explicitly waived the subsequent plan-review pause and authorized implementation after the plan is written. No commit, push, install or release is included in this design step.
