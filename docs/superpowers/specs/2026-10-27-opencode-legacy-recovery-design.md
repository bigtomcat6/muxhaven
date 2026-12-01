# OpenCode legacy recovery repair

The approved change repairs saved child-conversation IDs, explains recovery
failures in English and Simplified Chinese, and preserves the running Host and
all existing terminals. This is a bounded extension of the existing recovery
form, not a change to PTY ownership or the Host RPC protocol.

## Read-only identity check

Read the verified OpenCode 1.19.3/1.19.4 release database location directly:
`${XDG_DATA_HOME:-HOME/.local/share}/opencode/opencode.db`, using saved HOME/XDG
values. Honor an inherited native `OPENCODE_DB` override (absolute or relative to
the OpenCode data directory), as the previous recovery environment did. Do not
search other homes, storage locations or preview-channel databases if absent.
Open the selected database read-only, without creation or migrations. Read only
id, parent_id, project_id and directory; never read messages, titles, transcripts
or credentials. No OpenCode executable or login shell runs during GUI review.

Follow at most 32 ancestors in one read transaction. Every identity must be
valid, have the same project and canonical directory, and terminate in an
existing root. Missing parents, cycles, cross-project/directory chains,
unsupported schema and inaccessible storage fail closed. Bound SQLite work; cancellation releases owned resources.

Native `session list` and even path-query commands can load provider runtime
services. They are excluded from preflight. Executable discovery happens only in
the Host's explicit recovery path, with normalized unavailable/discovery errors.
This change does not expand the launch context to retain custom channel/DB flags
that were not captured by the old Host.

## Confirmation and compatibility

The GUI resolves identity locally through the Host library before invoking the
existing recover RPC. A child resolves to a proposal only. Show the original and
verified root IDs and require explicit confirmation before launching. Cancel
leaves records untouched. Recheck the proposal before submitting it; the Host
independently validates the explicit root before spawning. Persist the corrected
root only through the existing confirmed-recovery path.

Existing root validation still refuses direct child recovery. Shared typed
failure categories use the existing launchFailed string transport, so no new
wire variant or RPC capability is required. The GUI also translates known old
Host recovery errors; unknown failures use the existing localized recovery
message. No running Host update, app installation, global configuration change,
or real-account provider launch is part of this change.

## Verification

Synthetic SQLite and forbidden-command fixtures cover valid and nested children,
missing roots, cycles, project/directory mismatch, saved HOME/XDG and inherited native DB overrides,
unsupported/malformed metadata, cancellation and read-only behavior. A fixture
executable refuses every command, proving history checks do not execute it. A production
form model proves no launch before confirmation, cancellation without mutation,
revalidation and preservation of directory/storage/configuration. Test the actual
Strings resolver and both resource tables. Run the full Swift suite, Swift builds,
native source inventory and packaging checks without replacing a loaded bundle.

Source references:
- https://github.com/anomalyco/opencode/blob/v1.19.4/packages/opencode/src/cli/cmd/session.ts
- https://github.com/anomalyco/opencode/blob/v1.19.4/packages/opencode/src/cli/cmd/db.ts
- https://github.com/anomalyco/opencode/blob/v1.19.4/packages/core/src/database/database.ts
