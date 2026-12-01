# OpenCode recovery in the conversation's original directory

Date: 2026-11-04
Status: Approved 2026-11-04 with all three recommended decisions. Product implementation has not started.
Base: `origin/main` at `3bdb4bc`.

## Problem and evidence

Restoring an interrupted OpenCode terminal fails with "This OpenCode conversation
belongs to a different directory. Select its original project directory before
restoring." The form gives no hint which directory that is.

Observed on 2026-11-04 with OpenCode 2.2.5:

- The interrupted terminal launched OpenCode in the main checkout `<repo>`.
- Its saved `openCodeResume` pairs a conversation ID with that launch directory.
- In `session_v2`, that conversation's `directory` is a linked Git worktree,
  `<repo>/.claude/worktrees/<name>`. The main checkout and every worktree share one
  OpenCode `project_id`, so the TUI in the main checkout can list and select
  conversations that belong to worktrees.
- Entering the worktree path manually in the form's directory field is the only
  current way to restore it.

## Cause

1. Recording: `HostedTerminal.statusChanged()` combines the bridge's
   `boundSession` with `statusRouter.openCodeLaunchContext`. The launch context
   carries the TUI's launch directory, not the bound conversation's directory.
   The record truthfully describes the launch but not the conversation.
2. Restore: `OpenCodeRecoveryMetadata.root` requires every ancestry row's
   canonical `directory` to equal the requested directory and otherwise throws
   `directoryMismatch`. This is the approved fail-closed rule from the legacy
   recovery design, and it is correct for the Host. The GUI review, however, stops
   at the error even though it has already read the correct directory.

## Chosen approach

Handle a different directory as a recovery **proposal**, in the same way as the
existing child-to-main-conversation and runtime-transition proposals:

- During GUI review, if the conversation's recorded directory differs from the
  entered directory and still exists, propose restoring in the recorded directory.
  Restore only after explicit confirmation.
- The Host's validation remains strict. After confirmation, the target that the
  Host receives already names the recorded directory, so both older and updated
  Hosts accept it.
- If the recorded directory no longer exists, fail with a dedicated message
  instead of `directoryMismatch`.

No Host RPC, wire message, bridge payload or PTY ownership change is needed.

### Alternatives not selected

- **Record the conversation's directory at binding time.** This requires both
  bridges (v1/v2) to report a directory, Host decoding, and compatibility with
  older Hosts. It does not repair records that have already been saved. It can be
  reconsidered separately if the proposal step proves insufficient.
- **Relax the Host check to any directory in the same project.** This would run
  OpenCode outside the directory that owns the conversation, which is unverified
  behavior, and it breaks the fail-closed rule. Rejected.
- **Switch directories silently.** This would launch a login shell and OpenCode
  in a directory that the user never saw. Rejected; confirmation is required.

## Behavior

### 1. Metadata returns the conversation's directory

Change `OpenCodeRecoveryMetadata.root(for:databasePath:directory:profile:)` so
that it no longer compares against a requested directory. It returns the root ID
plus the saved conversation's directory as stored by OpenCode (the first row's
`directory`, not canonicalized). The method name and its exact shape are the
implementer's choice.

The ancestry rules are unchanged except for the directory reference. Every row
must have the same `project_id` and the same canonical directory **as the first
row**. A chain that crosses directories still throws `directoryMismatch`. All
other failures (missing, cycle, depth, metadata, timeout) are unchanged. Keep
the canonical comparison helper (`standardizedFileURL.resolvingSymlinksInPath()`)
as the single definition of "same directory", shared by the callers below.

### 2. Callers decide what a different directory means

| Caller | Directory differs from requested |
| --- | --- |
| `OpenCodeRecovery.proposal` (v1 and v2) | If the recorded directory exists, is a directory and is readable, set `resolved.launch.workingDirectory` to it. Otherwise throw `originalDirectoryUnavailable`. |
| `OpenCodeRecovery.validate` (Host recovery validator) | Throw `directoryMismatch` when the proposal changed the directory. Check this before the existing child-ID and runtime guards. |
| `OpenCodeRecovery.validateManagedResume` | Throw `directoryMismatch` (strict, unchanged). |
| Legacy `OpenCodeRecovery.resolve` | Throw `directoryMismatch` (strict, unchanged). |

In `proposal`, the version probe and `debug paths db` still run in the entered
directory. Before confirmation, nothing executes in the proposed directory, and
the only access to it is the existence/readability check. After confirmation, the
re-review runs in the confirmed directory, as it would for a manually entered one.

### 3. The proposal reports a directory change

In `OpenCodeRecoveryProposal`:

- Add `changesDirectory`, which compares `original` and `resolved`
  `launch.workingDirectory`. Only `proposal` changes the directory, and only when
  the canonical forms differ, so a raw string comparison is sufficient.
- `requiresConfirmation` also becomes true when `changesDirectory` is true.

### 4. Recovery form confirmation

- `RecoveryFormModel.Proposal` carries the entered directory alongside the target,
  so the alert can show both.
- Alert title precedence: runtime transition, then directory change, then main
  conversation. The help text follows the same precedence.
- The message keeps the existing saved and main ID lines. When the directory
  changes, it adds two lines: "Entered directory: …" and "Conversation directory: …".
- Confirming uses the existing `confirmProposal()` path. That path re-reviews the
  target with the proposed directory, so it no longer differs, and then submits.
  Cancelling submits nothing.

### 5. Copy (`en.lproj` and `zh-Hans.lproj`, through `Strings`)

| Key purpose | English | 简体中文 |
| --- | --- | --- |
| Alert title | Restore in the conversation's original directory? | 在对话原来的目录恢复？ |
| Help | This conversation belongs to a different directory, such as a Git worktree. It will be restored in its original directory with the selected configuration. | 这个对话属于另一个目录（例如 Git worktree）。将在它原来的目录中用所选配置恢复。 |
| Line label | Entered directory | 填写的目录 |
| Line label | Conversation directory | 对话所在目录 |
| New issue `originalDirectoryUnavailable` | This OpenCode conversation's original directory no longer exists or cannot be read, for example a removed worktree. Recreate it or start a new conversation. | 这个 OpenCode 对话原来的目录已不存在或无法读取（例如 worktree 已删除）。请恢复该目录，或开启新对话。 |

The existing `directoryMismatch` copy is kept. It remains reachable for
cross-directory ancestry, Host validation and managed resume.

### 6. Compatibility

- The proposal runs in the GUI process (`RecoveryFormModel` →
  `PersistentTerminalHost.proposeNativeRecovery`). An older running Host performs
  its strict validation against the confirmed target, which matches.
- The new `OpenCodeRecoveryIssue` case is produced only by GUI review, or by an
  updated Host whose recorded directory is missing. An older GUI shows its generic
  recovery failure for an unknown reason. This is acceptable because the GUI is
  updated before the Host.
- After a successful restore, `performRecovery` launches in the confirmed directory
  and saves the created terminal's launch context. A later restore of that terminal
  needs no proposal.

## Affected files

- `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeRecoveryMetadata.swift`
- `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeRecovery.swift`
- `Packages/MuxHavenCore/Sources/MuxHavenCore/OpenCodeRecoveryProposal.swift`
- `Packages/MuxHavenCore/Sources/MuxHavenCore/OpenCodeResumeContext.swift` (new issue case)
- `Apps/MuxHavenMac/RecoveryFormModel.swift`, `Apps/MuxHavenMac/Views/RecoveryForm.swift`
- `Apps/MuxHavenMac/Strings.swift`, `Apps/MuxHavenMac/Resources/{en,zh-Hans}.lproj/Localizable.strings`
- Tests: `OpenCodeRecoveryTests.swift`, `OpenCodeLegacyRecoveryTests.swift`
  (`RecoveryHistoryFixture` needs a second existing directory placeholder),
  `Tests/MuxHavenMacTests/RecoveryFormModelTests.swift`

## Tests (write first, observe failure)

1. v1 proposal: the root row's directory is a second existing temporary directory.
   The proposal keeps the ID, changes the directory, sets
   `requiresConfirmation == true` and leaves `requiresRuntimeConfirmation == false`.
2. Child in another existing directory: one proposal changes both the ID and the
   directory.
3. Recorded directory missing (`/synthetic/foreign`): `proposal` throws
   `originalDirectoryUnavailable`.
4. `validate` with a mismatched entered directory still throws `directoryMismatch`.
   The existing `nativeMetadataValidationRejectsMissingOrWrongProjectSession`
   stays green.
5. Cross-directory ancestry (child and root in different directories) throws
   `directoryMismatch` from both `resolve` and `proposal`. The existing legacy
   argument rows stay green.
6. v2 schema: a metadata-level test with a `session_v2` fixture returns the
   recorded directory. No such fixture exists yet; add a minimal one.
7. `RecoveryFormModelTests`: a directory-changing proposal sets `proposal` with
   both directories and submits nothing. `cancelProposal()` submits nothing.
   `confirmProposal()` submits a target whose `launch.workingDirectory` is the
   proposed one.
8. Core: `requiresConfirmation` is true when only the directory differs.

Required checks: `swift test`, `swift build`, `swift build --product MuxHavenMac`.

## Acceptance

- Automated: the tests above and the full suite pass.
- App (new GUI; existing Host may be older): in the restore form, enter the ID of
  a conversation that belongs to a worktree, with the main checkout as the
  directory. A confirmation shows both directories. Confirming opens that
  conversation in the worktree; cancelling launches nothing.
- With a removed worktree's conversation, the form shows the new
  "original directory unavailable" message and launches nothing.
- Record, without changing it, which sidebar group the restored terminal appears
  in and which branch its title bar shows.

## Not in scope

- Bridge or Host changes to record the conversation's directory at binding time.
- Restoring a worktree conversation in a different directory (such as the main
  checkout).
- Recreating deleted worktrees, or showing the missing directory's path in the
  error.
- Sidebar regrouping, managed-resume behavior and Host wire messages.

## Approved decisions (2026-11-04)

1. A different directory requires explicit confirmation rather than switching
   silently.
2. A missing original directory gets its own message rather than the generic
   mismatch.
3. The restored terminal runs in the conversation's directory (the worktree), not
   in the terminal's previous directory.
