# OpenCode bridge acceptance

Run from the repository root. The embedded production script is tested through a
real Unix socket; fake SDK boundaries do not establish a real provider's behavior.

```sh
node --test scripts/opencode-bridge/bridge.test.mjs
python3 -B -m unittest discover -s scripts/opencode-bridge/tests -v
```

If the Node process-isolation runner stalls in an existing case, record the
original failure and rerun with `--test-isolation=none`. Do not claim the original
command passed. The smoke-tool unittest suite is import-safe: it never executes an
installed provider, reads real HOME, starts a Host or uses real account credentials.
It also executes generated disposable drivers in Node with fake SDKs and no HOME.

## Disposable native loader

Supply absolute paths to already available binaries. No version is downloaded,
installed or upgraded. The operator must select the expected version explicitly.
The native v1 regression baseline for this change is 1.19.4; the implementation
also recognizes normal 1.x releases without extending acceptance claims.

```sh
python3 -B scripts/opencode-bridge/real-smoke.py \
  --host "$MUXHAVEN_TEST_HOST" --opencode "$MUXHAVEN_TEST_OPENCODE" \
  --expect-version 1.19.4 --scenario selection
```

Use `--expect-version 2.1.4` or `--expect-version 2.2.0` only with that exact native binary. A missing binary is
missing acceptance evidence. Do not substitute another 2.x build or a fake setup
call. The version check runs before any seed/Host/model process, has no stdin,
and bounds time/output. An unexpected version refuses the run.

The tool creates a fresh 0700 directory under the system temporary directory,
private HOME/XDG/TMPDIR/project paths, 0600 files, a random Host namespace and a
throwaway catalogue. Its environment contains no inherited account/provider keys.
A seed server binds only IPv4 loopback with a generated fixture credential. The
v2 seed uses `/api/session`; v1 uses `/session`. The seed stops before the managed
TUI starts. Managed v2 now acquires a Host-owned shared service and uses `--server`;
compatible launches share one service. The smoke tool never discovers or extracts
its credential. No global service registration or command is used.
In the selection scenario, two independent real TUIs resume seeded identities
through the production Host.
The tool checks initial binding, idle without completion and private loader
artifact modes. Raw logs remain in the printed private directory. Return the
result path and blocked-step names, never raw transcripts or payloads.

`--scenario synthetic-turns` additionally uses a loopback-only fixture model,
throwaway prompts through a disposable TUI-only driver after the Host confirms
an idle, live binding to the seeded root. Its private gate is specific to one
terminal and session. The driver calls that TUI's native SDK prompt API with the
version-specific schema; it never discovers native service credentials, types
keys, dismisses dialogs or answers permission requests. V1 refuses an open dialog;
exact 2.2.0 also refuses every non-base native input mode.
No tools are requested. It verifies an attributed explicit turn result;
it does not establish human approval behavior, model quality or account access.
`--scenario first-turn` supports verified native **2.1.4** and **2.2.0**. It gates each disposable
TUI at the healthy home screen, then creates a fresh conversation, navigates to it
and submits the fixture prompt through the native SDK without first waiting for
a bound-session snapshot. Both conversations must record explicit completion.
This covers the first-turn transition excluded by the already-bound scenario.
It does not type keys, close dialogs or answer permission requests.
Do not send real repository contents. Cleanup addresses only retained child
handles and the catalogue in this run's random Host namespace, including failed
create rows, with bounded waits. A cleanup error
fails the run. A personal App, terminal or background Host is never updated,
terminated, rebound or used as a fixture.

## Official 2.2.0 window tabs

```sh
python3 -B scripts/opencode-bridge/real-smoke.py \
  --host "$MUXHAVEN_TEST_HOST" --opencode "$MUXHAVEN_TEST_OPENCODE" \
  --expect-version 2.2.0 --scenario native-window-tabs
```

This scenario refuses any other requested version before even probing a binary.
It seeds three empty conversations, stops the seed server, waits for a healthy
initial native route, then opens A/B/C inside one actual TUI. The production
launch-scoped bridge performs focus, stable-anchor move, close, native reopen and
new-session Home navigation. A fixed native next-tab command checks reverse
synchronization. No prompt, permission/form reply, trust/login answer or arbitrary
terminal key is submitted. A bounded private structural witness contains layout
geometry and parent links, without renderable text or conversation titles.

The RPC fixture drains the first canonical frame before acknowledging a complete
report; it does not render a macOS toolbar. External mode requires the production
plugin's computed hide proof and a matching in-band output token consumed by
the Host. A legacy client's first canonical frame requires both restored geometry
and canonical output consumption; a control-socket receipt alone is insufficient. Closing the last tab must leave the same terminal and
PTY, and empty sessions must never manufacture a turn result. These checks are
separate from physical shortcuts, GUI rendering, Chinese IME and real-provider
permission/form delivery. See the [integration report](../../docs/superpowers/reports/2026-10-28-opencode-native-tabs.md).

Official binaries are hashed before/after; cleanup failure fails the run. Existing
v1/2.1.4 compatibility fixtures remain historical. This feature requires no
2.1.4 installation, probe, downgrade or change to user-global settings.

## User-operated native cases

Use the same disposable products and isolation for these cases. Stop immediately
at every login, upgrade, trust or global-configuration gate. Do not automate or
accept permission decisions, change auto-approval settings, or bypass a gate to
obtain evidence. The existing [private capture instructions](../harness-capture/README.md)
remain unchanged; its account-backed entrypoints are user-operated only.

Record each case as passed, failed, blocked or unperformed, with version and code
revision. Screenshots/transcripts and IDs stay private.

1. Verify exact App and Host identities. Open two TUIs using different selected
   configuration files; verify both settings reach their respective runtimes.
2. Switch selected sessions A -> B -> A, pausing at each. Observe the UI and Host's
   explicit selected/root evidence; a server session list alone is insufficient.
3. Show the same root in two terminals; each must retain its own bridge authority.
   Open a nested child, switch roots, and verify child completion never concludes
   the root. Root completion with pending child work must retain current activity.
4. Leave naturally occurring permission and question/MCP forms pending, reply to
   one and cancel another. Verify independent request IDs and pre-plugin requests.
5. Exercise retries, a failed turn and user interruption. Shutdown/superseded/
   inactivity are not inferred cancellations. Idle alone is never success.
6. Disconnect/reconnect the owned upstream, reload the plugin and repeat A/B/A.
   A local heartbeat with dead upstream must show monitoring loss. Replayed
   conclusions must not create another result. Observe owned worker cleanup.
7. Detach/reconnect and close the GUI while the disposable Host owns the PTYs;
   verify their lifetime, presentation, input, resize and scrollback remain intact.
8. Exercise keyboard focus, Chinese IME, theme, notifications and window switching.
   Unit tests and simulated demo rendering do not establish physical acceptance.
9. Interrupt only an owned disposable runtime. Review recovery of a root and a
   child, cancel the proposal, then confirm it. A v1/unknown record with v2 requires
   runtime confirmation; a missing v2 identity and a v2 -> v1 downgrade must refuse.

A native loader run for each claimed version and these observations remain required before claiming
full v2 compatibility. Fixtures cannot replace unavailable native evidence.

## Shared services and resource comparison

The candidate scenarios `shared-services` and `configuration-isolation` keep the
same explicit binary/version flags. They use three real TUIs, a loopback fixture
model and disposable HOME/XDG/project directories. Configuration isolation also
checks two selected files in the same project, native project precedence and a
source edit while old clients remain live. The lifecycle checks include shared
conversation End, detach/focus/resize, Host crash with an unrelated child alive,
and retained recovery through a new Host generation. They do not answer native
permission, trust, login or upgrade dialogs; a blocked state fails the run.

For the matched ten-sample comparison, build the baseline privately from
`89aca21` and pass both Host products explicitly:

```sh
python3 -B scripts/opencode-bridge/shared-services.py \
  --baseline-host "$MUXHAVEN_BASELINE_HOST" \
  --candidate-host "$MUXHAVEN_TEST_HOST" \
  --opencode "$MUXHAVEN_TEST_OPENCODE" --expect-version 2.2.0
```

App bundles and personal Host namespaces are refused. The tool normalizes a
private temporary Host executable to its `/tmp` alias because Foundation's
canonical spelling must agree with the unchanged baseline helper locator.
Both products must have their matching `muxhaven-hook` beside them. The installed
App and background Host are never used, replaced or stopped.

Results contain service/client counts, ten one-second samples and median/range
for summed `ri_phys_footprint` across the complete owned Host process family and
its CPU time deltas converted with the native Mach timebase. Footprint is an additive process metric, not unique physical
pages or whole-machine memory pressure. Sampling precedes fixture turns and
lifecycle stress. No saving percentage is assumed. Sanitized results and private
logs are 0600 below a fresh 0700 external directory; return the result path and
blocked-step names without copying raw evidence into Git or chat.
