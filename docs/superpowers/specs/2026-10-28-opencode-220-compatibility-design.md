# OpenCode 2.2.0 compatibility

The bounded compatibility design was approved in chat. This note records its
version and Host capability contract; PTY ownership and presentation are unchanged.

## Scope

Support the exact native OpenCode releases 2.1.4 and 2.2.0 through the existing v2
standalone TUI integration. Keep v1 unchanged and reject unverified v2 releases.
Preserve existing configuration/plugin chains, selected-session attribution,
structured outcomes, freshness checks, replay limits and explicit recovery review.

Upstream comparison found the public [plugin API](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/plugin/api.tsx),
[client context](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/context/client.tsx)
and [data context](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/context/data.tsx)
byte-identical to 2.1.4. Plugin context changes only the local entry metadata path.
The bridge imports no OpenTUI rendering APIs affected by the 0.7 migration.
Native verification is still required; source similarity is not acceptance.

## Version identity and compatibility

- Retain the historical `v2_1_4` Codable transport value for both verified v2
  releases. Introducing a new raw case would break older GUI/Host decoders.
- Keep exact native identity separately in `reportedVersion`. Runtime discovery,
  Hook announcement and router admission accept only the two reviewed releases.
- Capture that expected version in each bridge authority. A report from 2.1.4
  cannot update a 2.2.0 launch, or vice versa, even though the transport is shared.
- Advertise OpenCode launch capability revision 3. A new client rejects a
  2.2.0 recovery target locally against a revision-2 Host, preserving its existing
  connection and attachments. Revision 2 remains sufficient for 2.1.4 operations.
  No new wire fields or enum values are introduced.

## Recovery and final execution

Read only native v2 identity columns from the exact reported database. A change
between 2.1.4 and 2.2.0 requires runtime confirmation. A v2-to-v1 downgrade remains
refused. After validation, carry both the expected recovery transport and exact
version into the final launch probe; a changed binary must fail before allocation.
The existing inode/mtime/size receipt checks continue through the final exec.

Older clients can decode new Host session records. Their own version probe may
refuse an installed 2.2.0, while existing terminal presentation remains usable.
Compatibility cannot retrofit transition checks into an older GUI and older Host
that have both been rolled back.

## Public event sequence semantics

The native first-turn check also exercises automatic title generation. Upstream
durable sequence numbers include internal title/accounting events that the public
SSE filters out. Require strictly increasing public cursors, rather than adjacency.
Retain execution correlation, stale/replay rejection, schema validation and loss
on actual stream failure. No replay API, retry worker or second transport is added.
The disposable first-turn driver must not preassign a title and suppress this path.

## Verification

Use failing regressions for exact discovery, old-client decoding, version-scoped
reports, revision-2 rejection, both recovery transitions and final-probe mismatch.
Run the full Swift, bridge, smoke-tool and package checks. Verify native 2.2.0 and
retained 2.1.4 independently in disposable namespaces. Then test the candidate GUI
with the existing configuration and real provider, leaving human permission
choices and physical IME acceptance to the user. Preserve the installed personal
Host and existing terminals while gathering candidate evidence.
