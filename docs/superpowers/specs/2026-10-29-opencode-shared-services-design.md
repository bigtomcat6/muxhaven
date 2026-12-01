# OpenCode v2 services shared by configuration

Date: 2026-10-29 (Australia/Sydney).
Status: approved by the user on 2026-10-29; implementation-plan review is pending. No implementation or resource-saving claim.

## Intent and accepted requirements

The user requested that MuxHaven stop adding `--standalone` to OpenCode v2 launches to reduce resource use. The user also selected: keep the ability to choose a different configuration file for each window, and share a service between windows using the same configuration.

Success means two managed v2 TUIs with compatible configuration and environment use one OpenCode server. Different configurations stay isolated. Terminal/session attribution, original configuration files, native project merging and existing active terminals remain intact. Resource savings must be measured; fewer server processes alone is not a memory acceptance result.

This changes service ownership and lifecycle. It supersedes the per-TUI service decision in section 5 of `2026-10-27-opencode-v2-compatibility-design.md` only after implementation and validation. It does not implement the separate native-tab roadmap.

## Evidence and options

The current v2 launch generator emits `["--standalone"]`. Both direct Host launches and the hook-assisted zsh path consume it. The TUI plugin is independently installed through `OPENCODE_CLI_CONFIG_CONTENT`, with a launch-specific bridge ID and owner PID.

Official OpenCode 2.2.0 source establishes:

- `Standalone.start()` runs `serve --stdio --port 0` with an authenticated endpoint. Closing its stdin ends its ownership lease.
- Without an explicit server or standalone selection, `ServerConnection.resolve()` uses the native background service. A disabled native service instead selects standalone behavior.
- `ServerProcess` reads `OPENCODE_CONFIG` and `OPENCODE_CONFIG_CONTENT` in the server process. Attaching another client does not replace that server's environment/configuration.
- A TUI accepts `--server <URL>` and uses `OPENCODE_PASSWORD` for authentication. Its explicit-server path does not forward `Env.session()` as a per-client environment.
- The v2 API exposes `session.interrupt` for ending active execution. Disconnecting a TUI is not evidence that its server-side execution ended.

Options considered:

| Approach | Outcome |
| --- | --- |
| Remove the flag and use the native default service | Lowest code cost, but cannot preserve independently selected configuration files; rejected for the accepted requirement. |
| Have the Host own one server per compatible configuration/environment | Selected. Preserves configuration isolation while reducing duplicate servers. |
| Change native global service registrations or fork OpenCode | Unnecessary global changes and maintenance; rejected. |

MuxHaven will use native explicit-server support. It will not implement an OpenCode server or modify the upstream executable.

## Ownership and boundaries

`MuxHavenHost` owns the registry, child processes, pipe leases, readiness checks and client lifetime accounting. The registry belongs to the background Host lifetime, not the GUI or any renderer attachment. The in-process Host uses the same implementation.

`MuxHavenCore` contains only the small versioned request/response and lease/error value contracts needed by both Host and Ingress. `MuxHavenIngress` owns private artifact handling and the hook-side transport client. `muxhaven-hook` continues to depend only on Core/Ingress. App UI receives capabilities and actionable errors; it owns no OpenCode service processes.

Use one dedicated private Unix socket under the existing Host runtime for launch acquisition. Reuse existing private-directory, framing and peer-check primitives; do not turn the status-event socket into a request/response protocol or move Host RPC implementation into lower layers.

No remote endpoint, plugin framework, global configuration setting, periodic restart policy or persistent service cache is introduced.

## Sharing identity and configuration freshness

A group key is an in-memory identity derived from:

1. The verified executable identity and exact supported provider version.
2. Native storage identity: effective HOME, XDG locations and OpenCode database overrides.
3. The selected original configuration's canonical path and a stable-read content fingerprint, or an explicit default-configuration identity.
4. The effective environment supplied to the server, including inherited inline server configuration and variables used by providers or tools.

The key is not a user-visible preference ID or configuration display name. Distinct original configuration paths remain distinct even if their current bytes match. Different working directories can share because OpenCode's native location/project handling remains authoritative.

Normalize only known client-specific values: MuxHaven terminal/bridge/runtime markers, generated CLI plugin overlays, TUI owner PID and nonsemantic shell/terminal presentation values. Preserve unknown environment variables conservatively in the key. Do not broaden sharing by discarding potentially meaningful provider/tool variables. The implementation plan must name the exact exclusion set and cover it with tests.

Resolve relative server inputs against their original launch context before key construction. Pass the original selected configuration path to the server; do not copy/rewrite user files or reimplement JSONC merging, file substitution or project precedence. Stream any required fingerprint from a regular file with a deadline and recheck identity against replacement/change races. Never log or persist configuration contents, environment values, passwords or digests of secrets.

Editing the selected source or native global configuration files creates a new generation for subsequent launches. Existing clients keep their service; no busy server is silently reloaded or restarted. The fingerprint set includes the effective top-level global JSON/JSONC sources used by the supported runtime, not only the explicitly selected file. Project configuration and referenced dependencies remain governed by native reload behavior; do not claim a transitive configuration snapshot.

Deletion or unreadability fails the new launch. There is no fallback to a different configuration, the default service or a per-TUI server.

## Service and launch flow

Each registry entry moves through `starting`, `ready`, `stopping` and `failed`. It has a unique service generation and a set of pending or bound client leases. Concurrent acquisitions of the same key join one startup. Cancellation removes only that caller's lease; it cannot cancel another caller's startup or live service.

The Host starts the verified executable with:

```text
opencode serve --stdio --hostname 127.0.0.1 --port 0
```

The child receives the group's server environment and selected `OPENCODE_CONFIG`. Remove all launch-specific integration markers and generated TUI plugin overlays from that environment. Use a randomly generated password supplied privately to the child. OpenCode's stdio path removes the password from the environment inherited by server tools.

Keep the child's stdin pipe open for the group lifetime and mark all Host-side handles close-on-exec. Continuously drain bounded stdout/stderr; parse only the expected readiness record, require an authenticated v2 health response and verify the exact version. Treat unexpected exit, invalid readiness and a startup deadline as explicit launch failures. Never dump raw provider logs into public diagnostics.

Managed clients receive:

```text
opencode --server http://127.0.0.1:<group-port> <original supported TUI arguments>
```

They retain a distinct bridge ID, owner PID and CLI plugin overlay. Authentication is scoped to the client environment; it is never placed in argv, persisted terminal metadata, settings, status events or debug output. Host-held secrets and identity-pinned private execution receipts are the only credential stores, and receipts are removed with their owning launch.

The existing three-second preparation/probe contract must not be silently stretched to include a potentially slow server startup. Add a versioned acquisition/await phase with a bounded 30-second startup deadline, explicit cancellation and local progress/error reporting. Existing 250 ms ingress commands keep their deadlines. Perform waits off the MainActor and terminal processing queues. No provider login, trust or upgrade gate is answered automatically.

## GUI, shell and recovery integration

Direct launches, explicit recovery and the integrated zsh wrapper use the same registry. The hook must never independently start a service: doing so would fragment sharing and leave ownership outside the Host.

A lease progresses from `reserved` to `bound` to `released`. Bind it to the Host generation, terminal ID, bridge ID, service generation and verified TUI process identity at the final exec boundary. Use the authenticated local peer PID rather than trusting a supplied PID. Watch that process's exit without reaping an unrelated process. Release abandoned preparation leases on their deadline; make release/cancellation idempotent.

No service endpoint or credential is restored from saved terminal records after Host loss. Explicit recovery revalidates the executable, original configuration, directory and saved conversation identity, then acquires a current service. Existing native session metadata validation remains in place.

Add an optional shared-service capability to the Host hello and runtime identity. A new client refuses managed v2 creation/recovery against an older Host before PTY allocation and directs the user to the existing Update Background Host flow. Old terminals remain live. The new shell receipt revision is explicit; an old helper/Host pair must not be mistaken for shared-service support.

MuxHaven never injects `--standalone` into a managed v2 launch. A user explicitly typing `--standalone`, `--server`, a utility command or unsupported syntax keeps ownership of that command through unmanaged pass-through. Do not remove user arguments to force integration. Existing v1 launch semantics stay unchanged. Do not expand the supported version set during this task; retain 2.1.4/2.2.0 only after their affected paths are verified.

## Ending clients and server-side work

GUI attachment/detachment and GUI exit release no healthy TUI leases. A surviving background Host keeps both TUIs and their shared service alive.

Ending one TUI releases that TUI's lease, not the whole group. Preserve the existing End-task contract: use only verified root/child ownership evidence to interrupt work belonging exclusively to the ending client. Never interrupt a root still claimed by another live client, choose a session by title, or treat an idle/absent snapshot as a completed result.

Track verified roots for each live launch, including still-active roots after route switches; the selected root alone is insufficient. A stale/foreign bridge, PID, service generation or session cannot authorize cancellation. If attribution is incomplete while other clients remain, report the inability to establish cleanup and retain the service; do not guess which work to stop or claim successful task termination.

When the last client lease ends, the group is no longer reused. Close its stdin to end the owned server and its remaining work, wait/reap the owned child off terminal queues, then remove its private artifacts. Escalation after a bounded grace period may target only the retained owned child handle. A new acquisition during stopping creates a fresh generation. No idle cache or delayed retention worker is needed.

A service failure marks its affected launches as monitoring lost/failed using existing rules; it invents no result and does not terminate unrelated groups. No automatic restart is added. A later explicit launch/recovery may start a fresh generation.

## Validation and acceptance

Write production-behavior regression tests before implementation:

- Two concurrent compatible acquisitions start exactly one server; different configuration paths, changed source generations, versions, storage roots or meaningful environments do not share.
- Distinct projects share when compatible while keeping native project configuration; two different configurations in the same project retain distinct effective model/provider settings.
- Both GUI and real hook/zsh paths generate `--server`, no injected `--standalone` and no legacy root `--port/--hostname`. The bridge/owner identity remains per client.
- Cancellation, startup failure, partial receipts, mismatched peers, replay, reordered events and PID/service-generation substitution cannot leak a lease or operate on another group.
- Ending one client preserves another client's TUI/work; ending exclusive work interrupts it; the same conversation in two clients is not cancelled by ending one. Cover unbound first turns and route changes.
- GUI detach/exit retains services; last-client exit and Host shutdown close/reap owned services; Host crash closes all pipe leases without inherited writer handles keeping services alive.
- Older Hosts fail clearly before launch, existing terminals remain usable, and v1/provider status/recovery regressions stay covered.
- Synthetic native checks with isolated HOME/XDG/runtime and a loopback fixture provider verify actual loader/status attribution, configuration isolation, process counts and owned cleanup. Stop at trust/login/global-setting gates.

Required implementation checks: full `swift test`, `swift build`, `swift build --product MuxHavenMac`, embedded bridge Node tests, affected offline native-smoke tests, and `bash scripts/app/test-build-app.sh` when app/helper assembly changes. Observe the running-bundle safeguards.

Measure a controlled three-TUI workload with the same runtime/configuration both before and after: service count, complete owned process-family footprint, idle CPU and fixture-turn behavior. Expected topology changes from three services to one, with three TUIs in both cases. Report actual measurements and limitations; no percentage saving is promised in advance.

Record automated, native fixture, real-provider and physical UI acceptance separately. Installed App/background Host replacement and release publishing are separate from implementing this candidate; do not stop the busy personal Host to validate it.

## Review and implementation handoff

The user approved this written ownership/protocol design on 2026-10-29. The subsequent test-first implementation plan in `../plans/2026-10-29-opencode-shared-services.md` was also approved for Native execution. At design approval, no product source had changed. Implementation and bounded evidence are now recorded in the [acceptance report](../reports/2026-10-29-opencode-shared-services-acceptance.md).

Primary upstream evidence, pinned to OpenCode 2.2.0:

- [Connection resolution](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/cli/src/services/server-connection.ts)
- [Standalone process and stdin lease](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/cli/src/services/standalone.ts)
- [Server configuration and lifecycle](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/cli/src/server-process.ts)
- [TUI explicit-server behavior](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/cli/src/commands/handlers/default.ts)
- [Session interruption API](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/protocol/src/groups/session.ts)
