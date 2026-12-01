# OpenCode v2.1.4 compatibility design

Date: 2026-10-27 (Australia/Sydney).

Status: implementation candidate in an isolated worktree. Automated and v1 native
evidence are tracked in the linked acceptance report; native 2.1.4 acceptance is open.

## 1. Intent, baseline and scope

Support OpenCode **2.1.4** in MuxHaven's existing terminal workspace while retaining
the v1 integration. Keep per-terminal configuration selection, trustworthy current
activity, independent turn results and explicit conversation recovery. Preserve
every existing terminal and the running background Host throughout development.

The source baseline inspected is `f261989`. The working checkout also contains
separate, uncommitted legacy-recovery work. Integrate against its eventual reviewed
version; do not overwrite, stage or claim that work as part of this design.

The upstream reference is tag `v2.1.4`, commit
`68bc26b7da1990ce10ffecfbc1e09eb13aa5d824`. The first acceptance targets are the
macOS Apple Silicon native CLI at 2.1.4 and the v1.19.4 regression baseline.
The user selected installed v1.19.4 in place of requiring a separate v1.19.3 binary. Recognizing another 1.x release preserves the existing v1 path but does
not establish acceptance for that release. Other v2 releases, prereleases and
unidentified launchers are unverified; they must not silently select the 2.1.4 path.

First delivery covers the full-screen local TUI launched from the launch panel,
direct Host startup, and an intercepted foreground `opencode` command in a new
MuxHaven zsh terminal. Keep the first-prompt UI hidden. Mini, headless run, ACP,
remote/shared-service integration, automatic database migration, permission reply
buttons, transcript ingestion and new terminal renderers are outside this change.

## 2. Constraints

- Swift 6 language mode, SwiftPM tools 6.2, macOS 26.0 minimum, Apple Silicon.
- Core remains Foundation-only; Host remains free of SwiftUI/AppKit.
- No new third-party dependencies or global user configuration writes.
- Host owns PTYs and canonical screens; clients consume existing presentation data.
- TerminalSessionID identifies a terminal lifetime; HarnessSessionID identifies an OpenCode conversation.
- Existing terminals, launch scripts and running Host executables are never migrated or hot-replaced.
- Success requires an observed, attributed root conclusion; idle, silence, disconnect and process exit are not success.
- Current activity, monitoring health, pending requests and the previous turn result remain distinct.
- Source identifiers, comments and committed documentation are English; GUI copy uses Strings and both localizations.
- This work does not authorize installation, Host replacement, global OpenCode service changes or release.

## 3. Evidence and selected approach

The current launch generator always supplies `--port` and `--hostname`, generates a
flat `.mjs` plugin, and selects it through `OPENCODE_TUI_CONFIG`. The existing v2
JavaScript branch has useful route/family/request handling, but its fixtures do not
exercise the actual v2 loader, CLI flags, event envelope or service lifecycle.

At 2.1.4, the root TUI command accepts `--standalone` and `--server`; port/hostname
belong to `serve`. CLI-only plugins use `cli.json` / `OPENCODE_CLI_CONFIG_CONTENT`,
the `plugins` key, and local directories containing a `tui.js` entry. Configuration
arrays supplied by the environment replace the corresponding global arrays.

Three approaches were considered:

| Approach | Benefit | Cost / decision |
| --- | --- | --- |
| Retain v1 launch/SSE assumptions and extend payload parsing | Small apparent patch | Does not address CLI, loader or shared-service attribution; rejected. |
| Native CLI with a version-specific TUI bridge and private v2 server | Preserves terminal UX and per-launch configuration; reuses Host reducers | Selected. Requires launch, private-directory and lifecycle work. |
| Own an SDK-driven OpenCode UI or a managed shared service | More direct control | Adds a separate client/service product and ownership model; deferred. |

herdr informs route, ancestry and blocker reconciliation. ccmux demonstrates v2
TUI-local attribution, request-cache hydration and the same-session/multiple-TUI
case. cmux informs lifecycle and delayed-route handling. MuxHaven retains its own
launch IDs, bounded snapshots and stricter result rules. Shared persisted tabs and
a server PID do not prove ownership by this terminal.

## 4. Runtime selection and command semantics

Introduce the small Core enum `OpenCodeLaunchProfile` with `v1` and `v2_1_4` cases.
Ingress owns a bounded `OpenCodeVersionProbe`, returning an `OpenCodeRuntime`
containing the resolved executable URL, reported version and optional profile.
Classify exact 2.1.4 and normal 1.x version strings; `0.0.0-*`, malformed output,
unknown majors and other 2.x versions have no verified profile.

Resolve and probe the actual executable used for this invocation, then execute
that same path. The shell wrapper uses executable lookup that excludes its own
function; it does not use an unrelated GUI PATH. Probe only `--version`, without a
shell interpolation of paths, with stdin closed, output capped at 16 KiB and a
2-second deadline. Recheck executable identity before launch. Cancellation must
terminate and reap only the owned probe. Do not add a persistent probe cache.

Probe outside the MainActor and before terminal allocation or a terminal's serial
state initialization. The hook's existing `launch-args` and `startup-argv` paths
retain their 250 ms deadlines. A separate `opencode-launch-v2` command has a
3-second total deadline, including the probe, artifact preparation and bounded
receipt output. Its file-writing phase retains a maximum 250 ms budget.

| Invocation | New candidate behavior |
| --- | --- |
| Managed v1 full TUI | Existing port/SSE and v1 TUI overlay path. |
| Managed 2.1.4 full TUI | Exactly one `--standalone`, v2 CLI overlay, no port/hostname injection. |
| Direct managed launch with unknown profile | Explain unsupported runtime before spawning a PTY. |
| Shell help/version/subcommands, Mini, run, serve, explicit `--server`, or unknown options | Execute original argv unchanged; no automatic integration or standalone flag. |
| Shell full TUI with explicit `--standalone` | Preserve it once and enable the supported v2 integration. |

The shell classifier recognizes only directory, continue/session/prompt options
supported by the pinned root command and their documented aliases. It must consume
option values correctly; a directory or prompt named `serve` is not a subcommand.
Ambiguous syntax passes through unchanged. Existing background/subshell exclusions
remain. User aliases/functions remain user-owned and are not replaced to force
integration. Unknown-profile shell commands also pass through unchanged.
An old helper or an unverified profile may yield only unmanaged pass-through,
never a fallback that injects v1 flags. Preparation failure for a recognized
managed runtime aborts that invocation with its reason; it must not silently run
against the default service/configuration.

## 5. Private server, configuration and artifacts

Use native `--standalone` for managed 2.1.4 launches. OpenCode starts and owns its
private authenticated loopback service, inheriting this launch's `OPENCODE_CONFIG`;
its stdin lease ends with the TUI. MuxHaven does not spawn, discover credentials for,
or separately supervise this service. GUI detach/exit leaves the Host-owned TUI
alive. Ending that terminal ends the private service through native lifecycle.

This trades one service process per TUI for reliable per-terminal configuration.
It does not provide OpenCode's shared-service survival after TUI exit. Keep native
storage and credentials; private service does not mean private database. Do not run
`service set`, stop/restart the user's OpenCode service, or change its registration.

Preserve the original selected configuration file and native precedence. Pass its
path through `OPENCODE_CONFIG`; do not translate provider config or mutate the
source. Configuration errors remain visible. Global/project plugins continue to
load under OpenCode's normal rules.

For v2, read the CLI configuration's effective `plugins` list: an inherited inline
list wins over the global list, including an explicit empty list; otherwise use the
global list. Preserve order, options and disable directives, resolve relative local
entries against their owning config base, then append the launch-local bridge
directory. Preserve other inherited inline fields. Validate JSONC/global and JSON/
inline shapes and the existing 64 KiB envelope budget. If the effective list cannot
be preserved, fail a managed launch with a reason; never silently replace it.
This freezes only the launch's plugin list; other CLI settings keep native merging.

The pinned v2 CLI accepts plugin strings or `{ package, options }` declarations;
legacy tuples are rejected at this boundary. If `cli.json` is absent and native
2.1.4 would migrate plugins from `tui.json`, managed preparation refuses with a
localized instruction to initialize the native CLI in a normal shell. MuxHaven
never writes or clones that global migration. An explicit inline `plugins` array,
including `[]`, still defines the effective list. This preserves existing plugins
instead of freezing an empty array over the native first-run migration.

Generate one UUID-named immediate child directory in the terminal runtime, mode
0700, with only `tui.js`, mode 0600. It exports `{ id, setup }`; no `index.js` or
server entry is installed. The v1 flat module/overlay remains unchanged.
`OpenCodePluginDirectory` describes this one artifact, and an Ingress writer adds
only this fixed directory shape. Retain no-follow, owner/mode/link checks, atomic
file writes, directory identity rechecks and identity-pinned cleanup. Do not relax
the existing flat-file writer to accept arbitrary recursive paths.

A fresh bridge ID remains specific to the invocation. For v2, both launch paths
use a non-login `/bin/sh` exec trampoline that exports
`MUXHAVEN_OPENCODE_TUI_PID=$$` and then execs the final helper, which execs the resolved CLI with argv preserved.
The version probe retains device/inode, ownership/mode, size and modification/change
timestamps. Preparation writes a fixed `opencode-exec-<bridge UUID>.json` identity
receipt (0600) beside the plugin artifact, never inside its directory. It contains
no credentials, config or user argv. Both launch paths use `opencode-exec-v2` to
read it with no-follow/owner/link/size/deadline and directory identity checks, then
recheck the probed executable immediately before exec. Replacement aborts the
managed invocation. Legacy helper receipt bytes remain unchanged.
The plugin requires its PID to match. Descendant tools inheriting the overlay must
not report under the parent's bridge identity. First acceptance covers the native
binary; launchers that introduce an extra TUI child require separate evidence and
fail closed for status rather than dropping the PID check.

## 6. Launch contracts and older Hosts

The new hook receipt is NUL-delimited with fixed fields, in order:
`revision=2`, `executable=...`, `profile=...`, `version=...`, `port=...`, `bridge=...`,
`configuration-key=...`, `configuration-value=...`, `--`, followed by argv and a
trailing NUL. Only `OPENCODE_TUI_CONFIG`, `OPENCODE_CLI_CONFIG_CONTENT` or an empty
configuration key is accepted. Unknown fields/revisions, missing delimiters, NULs
inside fields and oversized receipts are rejected. Never evaluate receipt text as
shell code. Legacy helper queries retain their existing byte format.

Add `ShellIntegrationEvent.openCodeStartV2(context:)` without changing the v1 event.
The v2 start contains a launch context and bridge ID, with no invented port.
`TerminalStatusRouter` starts bridge-only monitoring for this event and never
connects the v1 `/event` observer to a v2 service. Direct startup and zsh must emit
equivalent contexts. A failed v2 bridge reports unavailable/lost monitoring; it
does not fall back to the v1 parser.

Add optional `openCodeLaunchRevision` to Host hello and Host runtime information;
the candidate advertises **2**, missing means legacy. Keep wire protocol version
1 and all existing session operations. Before new managed OpenCode create/recover
operations, a new client requires this revision. With an older Host, explain the
limit and preserve the connection, catalogue, attachments, input, resize and other
launches. This conservative gate also covers a new managed v1 request through that
new client, since an old Host cannot classify the installed executable safely.
The candidate Host supports new v1 starts normally; existing old-Host v1 terminals
and their installed shell functions keep their previous behavior.

Do not auto-update a Host to satisfy this gate. The existing explicit Update
Background Host flow remains the only replacement route, outside this work's
authorization. Increment the status implementation revision to **3** when the v2
state contract is implemented, independently of the launch capability.

## 7. v2 observations, health and results

Reuse the embedded bridge's normalized state and `OpenCodeBridgeState`. Keep v1
report revision **1**. v2 uses report revision **2** and adds optional
`providerVersion`; accept it for a v2 launch only when it is exactly `2.1.4` and the
required `setup` context APIs exist. Validate terminal/bridge/profile/selection
before allowing a report to control state. Preserve the 128-session/request bounds,
512-delta bound, 100 ms route poll, 5-second bridge heartbeat and 15-second Host
bridge lease. Two terminals showing the same conversation have independent launch
authorities; neither overwrites the other's report identity.

Use `ui.router.current()` for the selected session and its verified ancestry for
the root. Ignore the native `dummy` continue placeholder until a real identity is
available. Aggregate only that root's family. On initial selection, new family
membership and reconnect, read fresh public SDK snapshots: exact `session.get`,
paginated recursive `session.list(parentID:)`, `session.active`, location-scoped
`permission.request.list`, and per-session `session.form.list`. Native UI `sync`
is memoized; its family contains loaded entries and its active map loads separately.
Those caches cannot prove completeness or initial idle. Subscribe before hydration,
retain bounded deltas and merge them over snapshots. The entire read is bounded
and cancellable; missing pages, malformed data or unresolved family hints are
incomplete. A reply must not be undone by a late snapshot;
removing one request must not clear another. A -> B -> A invalidates the first A's
asynchronous work. Missing/deleted parents and foreign traffic cannot establish idle.

Own one cancellable native `client.event.subscribe({ signal, onActivity })`
subscription for v2, rather than treating `data.listen` traffic as transport proof.
The 2.1.4 client exposes `onActivity` for SSE chunks including comment keepalives;
the server sends them every 15 seconds. Require a real activity callback before
initial authority, expire upstream freshness after **45 seconds**, and mark loss
immediately on stream error/end. The local bridge heartbeat does not renew upstream
freshness. Reconnect uses the existing bounded 500 ms -> 8-second backoff pattern,
resets selection hydration, and releases its subscription on disposal. No extra
polling server or parallel SSE parser is introduced.

Read the actual event envelope's `id`, `data`, and durable `{ aggregateID, seq,
version }`. Execution events have no `executionID`. A start establishes
`turnID = v2:execution:<start-event-id>`; an accepted conclusion uses
`outcome.id = v2:event:<conclusion-event-id>`. Deduplicate by stable event identity
and increasing durable sequence per owned session; advance the cursor for all
durable session events, including ones with no state mapping. A sequence gap or
unsupported required envelope invalidates completeness and triggers hydration,
without inferring the missing result. Do not use counters as provider identities.
Keep replay cursors outside the disposable selection context so a route change or
reconnect does not admit the same start/conclusion again. Use at most 128 session
cursors and 512 remembered execution-event IDs, matching the existing scope/delta
budgets. If replay tracking exhausts its bound, report incomplete evidence instead
of evicting a cursor and admitting old outcomes as new; only a new invocation resets
this fail-closed condition.

| Evidence | Normalized behavior |
| --- | --- |
| `session.execution.started` | Working; establish an observed execution start. |
| `session.retry.scheduled` | Retrying while active; `session.step.started` returns to working. |
| `permission.asked/replied` | Add/remove that permission request only. |
| `form.created/replied/cancelled` | Add/remove that form only; this includes question/MCP input forms. |
| Root execution succeeded/failed | Record its explicit result; blockers/active children still govern current activity. |
| Execution interrupted, reason `user` | Explicit cancelled result for that owned execution. |
| Interruption `shutdown`, `superseded`, `inactivity` or an unknown reason | No guessed cancellation/success; refresh activity, invalidate uncertain evidence. |
| Child execution conclusion | Update child activity only; never conclude the root. |
| Fresh complete idle snapshot | Idle activity only; no new result or completion notification. |

After a monitoring gap, retain historical results, recover current activity from
fresh SDK snapshots, and require a newly observed start/conclusion pair for a
new result. Cached `outcome`/`time.idle` is history, not a live conclusion. Invalid
data fails closed while preserving the user's running terminal.

## 8. Recovery and persistence

Extend `OpenCodeLaunchContext` with optional profile, reported version and native
`OPENCODE_DB` override fields; absent fields decode as legacy unknown provenance. Keep
only nonsecret paths/version identifiers. Preserve HOME/XDG and selected config;
never persist the inline config, credentials, bridge files or temporary service auth.
An override may be an absolute or relative native path, bounded to 8192 UTF-8 bytes
without NUL; let `debug paths db` resolve it under the saved storage environment.
Its final result must be an absolute filesystem path for read-only recovery.

Dispatch recovery validation by the currently resolved native runtime, not by the
shape of an old record. Retain v1 native list/legacy ancestry behavior. For 2.1.4,
use `debug paths db` under the saved environment to identify storage, and validate
the exact ID through read-only `session_v2` identity columns. Reuse the existing
bounded, cancellation-aware metadata reader, with a fixed allowlisted schema per
profile. On macOS, v2 `directoryColumn` stores a TEXT absolute POSIX path. Reject
an empty legacy value or a foreign-platform path rather than guessing a directory;
include a native-generated fixture before acceptance.

Do not treat absence from the default 100-entry session list as absence from
storage. Do not consult a leftover v1 `session` row as proof of a v2 identity.
Every managed v2 create carrying a resume ID also performs this exact proof before
PTY allocation; it cannot bypass the recovery form's validation. Such resumes use
direct Host startup so login shell files cannot switch the validated database.
Raw user-entered shell commands retain native CLI semantics. A saved absent
OPENCODE_DB remains absent in the effective spawn environment, even when the Host
inherited an override. Validation and launch use the same saved configuration scope. Reject
missing IDs, inaccessible/non-filesystem databases, cross-project/directory chains,
cycles and missing parents. Never allow v2 `--session` to create a missing target
under the label of recovery. No messages or transcript columns are read.

Preserve the legacy-recovery root proposal/confirmation flow. A verified child
proposes its root and requires confirmation; no launch occurs on cancellation.
An old/v1 record reopened with v2 also requires a confirmation identifying the
runtime transition after the exact root is proven in v2 storage. Do not invoke an
import/migration command. Revalidate before spawning and persist the updated
descriptor only after successful explicit recovery. Refuse recovery of a live
retained terminal, retaining existing transaction/cancellation guarantees.
A record positively attributed to v2 cannot fall back to v1 storage after a CLI
downgrade; report the runtime mismatch and leave the record unchanged.

## 9. Verification and safe delivery

Every implementation task uses red-green-refactor and tests the production boundary.
Fixtures must include real 2.1.4 envelope fields and loader directory layout;
directly calling `setup(fake)` alone cannot establish loader compatibility.

| Layer | Required evidence |
| --- | --- |
| Swift/JS fixtures | Version/output limits; both launch paths; CLI array preservation; directory races; owner PID; no-port routing; hydration races; retry; duplicate/sequence gaps; independent same-session terminals; stream loss and cleanup. |
| Recovery | v1 roots/legacy children; v2 identity encoding; target older than 100 entries; leftover v1 tables; missing IDs never created; migration confirmation; cancellation/read-only behavior. |
| Host compatibility | Old hello decoding and explicit launch refusal; existing attach/input/resize/detach and v1 sessions survive; new service/client paths agree. |
| Native disposable runtime | Exact v1/v2 binaries, real plugin loading, selected route A -> B -> A, two different selected configs, same-session reporting, GUI detach/reconnect and owned cleanup. |
| Synthetic model in native TUI | Working, question/form/permission, retry, success/failure/interruption and child activity using throwaway files and loopback-only fixtures. |
| Human macOS acceptance | Physical Chinese IME, focus, resize, scrollback, theme/background and notifications; label each unperformed case open. |

Run `swift test`, `swift build`, `swift build --product MuxHavenMac`,
`node --test scripts/opencode-bridge/bridge.test.mjs`, native source inventory,
runtime provenance and applicable packaging checks. Package in a separate checkout
whose `build/MuxHaven.app` is not running. Respect the packaging refusal guards;
do not quit or stop a personal Host to obtain a passing check.

New probes use explicit binary paths and a disposable HOME/XDG/project, Host
namespace/catalogue/socket, and app bundle. Read the private capture runbook first;
its user-operated trust/login/permission stop rules remain in force. Native smoke
automation is limited to an isolated synthetic environment without account login or
real permission decisions. Raw evidence stays private; reports contain sanitized
structure, paths, versions, commands and acceptance limits.

Documentation preparation runs only `git diff --check`, reference checks and a
spec/plan coverage review. It does not run product builds or touch live processes.
Implementation, installation and release acceptance remain separate milestones.

## 10. Source references

Pinned OpenCode 2.1.4 sources:

- [CLI flags](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/cli/src/commands/commands.ts)
- [CLI configuration merge](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/cli/src/config/config.ts)
- [CLI plugin layout](https://github.com/anomalyco/opencode/blob/v2.1.4/services/www/src/docs/content/cli/plugins.mdx)
- [Service selection](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/cli/src/services/server-connection.ts)
- [Standalone ownership](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/cli/src/services/standalone.ts)
- [Server-side configuration environment](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/cli/src/server-process.ts)
- [TUI plugin context](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/plugin/src/tui/context.ts)
- [Event envelope](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/schema/src/event.ts)
- [Execution/retry events](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/schema/src/session-event.ts)
- [Forms](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/schema/src/form.ts)
- [Shared client subscription](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/client/src/shared-events.ts)
- [SSE activity callbacks](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/client/src/promise/generated/client.ts)
- [Server keepalive](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/server/src/handlers/event.ts)
- [Session list limit](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/cli/src/commands/handlers/session/list.ts)
- [Database path command](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/cli/src/commands/handlers/debug/paths.ts)
- [v2 identity table](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/core/src/session/sql.ts)
- [Directory encoding](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/core/src/database/path.ts)

Comparison projects (observed 2026-10-27; references, not acceptance evidence):

- [herdr TUI bridge](https://github.com/herdrdev/herdr/blob/master/src/integration/assets/opencode/herdr-tui-session.js)
- [ccmux v2 TUI bridge](https://github.com/epilande/ccmux/blob/main/src/plugins/opencode/tui.js)
- [cmux v2 TUI bridge](https://github.com/manaflow-ai/cmux/blob/18183feaf3d45cb4732ffbc77b4d7dedefdff767/Resources/opencode-tui-plugin.js)

Local design dependencies:

- [Status model and attribution](2026-10-27-agent-status-reliability-design.md)
- [Per-terminal configuration](2026-10-24-opencode-session-config-design.md)
- [Persistent terminals](2026-10-24-persistent-terminals-and-opencode-resume-design.md)
- [Concurrent legacy recovery design](2026-10-27-opencode-legacy-recovery-design.md)
- [Implementation plan](../plans/2026-10-27-opencode-v2-compatibility.md)

Additional pinned configuration references: [v2 CLI plugin schema](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/tui/src/config/index.tsx), [native CLI migration](https://github.com/anomalyco/opencode/blob/v2.1.4/packages/cli/src/config/migrate.ts).

## Execution evidence clarification

Native v1.19.4 emitted the startup user prompt while the route was still home.
The conservative v1 bridge correctly did not turn that unbound prompt into an
attributed completion. The final synthetic acceptance driver therefore waits for
the disposable Host's live idle binding before invoking the TUI's native SDK prompt
method. It uses only a private per-terminal/session gate, no keystrokes, dialog
answers, credentials or global configuration. V1 production observation rules and
the hidden startup-prompt UI remain unchanged. The generated v1/v2 drivers are
exercised against fake SDKs; only v1 has native evidence locally.
