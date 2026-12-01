# Private harness capture kit (Task 10c, S1)

This is a **user-operated**, interactive evidence kit, not a status adapter. The
executor has tested only synthetic, non-interactive parts. No real harness launch,
login, permission flow, hook merge, notify delivery or OpenCode API compatibility
has been verified by this kit's tests. S2 is not a dependency and is not implemented
here: this kit uses Python's standard-library `tomllib` to read Codex notify.

## Before running

- Use macOS, Python **3.11+**, an interactive terminal, the installed harness on
  `PATH`, and your existing login. OpenCode also requires `curl` on `PATH`.
- Run from the repository root. Use your ordinary HOME and default configuration
  locations. Custom `CODEX_HOME`, `CLAUDE_CONFIG_DIR`, `OPENCODE_CONFIG`,
  `OPENCODE_CONFIG_DIR` and `OPENCODE_CONFIG_CONTENT` cause a refusal, not a guessed
  configuration override. The kit never reads global configuration during tests.
- Use only trivial prompts and files created inside the printed `work/` directory.
  Do not open a real repository, paste secrets, or ask the agent to read real files.
  Each run uses a **fresh**, randomly named 0700 directory in the system temporary
  directory, outside Git working trees and the repository/probe sibling area.
- If the harness asks to log in, upgrade, or write global configuration, **stop that
  harness**. Do not accept these gates to get a capture. The sole trust exception is
  **Claude Code's folder-trust prompt for this run's fresh throwaway `work/`
  directory**: you may accept it manually. Claude records the answer in its own
  `~/.claude.json` state file (rewritten by Claude on every run), **not** in
  `~/.claude/settings.json`. The kit never reads or writes `~/.claude.json` and does
  not include it in the configuration comparison. Do not trust any other folder.
  **Codex and OpenCode keep the stop rule for every startup trust prompt.**
  Codex trust is supplied only for this run's throwaway working directory via `-c`.
  No login/trust responses, prompts or permission decisions are automated.

**RAW PRIVACY WARNING:** captures may contain prompts, source, tool inputs and
outputs, credentials, account names, filesystem paths and session identifiers.
Raw/generated files are created 0600; the kit does not upload anything, print raw
payloads, or put raw files in Git. Do not copy raw files into the repository, paste
their contents into chat, or send them without private review and sanitization.
The tool prints **a directory path to return**, not a request to dump its contents.
Harness-created files may have their own permissions, but remain inside the private
0700 capture directory. Anyone running as your user can still access this data.

## Claude Code — one command

```sh
python3 scripts/harness-capture/claude.py
```

The interactive child is `claude --settings <private-launch-settings.json>` with
its working directory set to the fresh `work/`. Existing settings are not edited.
The settings add stdin collectors for the candidate events below; merely configuring
them does **not** establish that the installed version supports or emits them:

`SessionStart`, `SessionEnd`, `UserPromptSubmit`, `PreToolUse`, `PermissionRequest`,
`PermissionDenied`, `PostToolUse`, `PostToolUseFailure`, `Stop`, `StopFailure`,
`Notification`, `Elicitation`, `ElicitationResult`, `SubagentStart`, `SubagentStop`,
`PreCompact`.

The **fresh project** `work/.claude/settings.json` also adds marker collectors for
`UserPromptSubmit` and `Stop`. Compare `raw/UserPromptSubmit.jsonl` and
`raw/Stop.jsonl` with their `raw/project-*.jsonl` counterparts privately to observe
co-firing/merging. No global hooks are installed or overwritten. This is an
observation mechanism, not a promise that every user/policy hook is preserved.

### RC2 file-tool permission capture — Claude Code 2.1.30x

The approved RC2 run uses the **same command above, from the repository root**,
your existing account/quota and private capture storage. Only the user runs it;
the executor must not launch a provider, even for help/version checks. Manually
confirm the release **if already displayed** by the installed tool; otherwise
report version confirmation as blocked. Do not upgrade or run a new version probe.

**RC2's stricter gate rule overrides the general Claude trust exception above
and the wrapper's generic trust message:** stop at every login, upgrade, trust
(including this fresh `work/`) or global-configuration gate. Do not accept it to
obtain evidence. The kit does not edit existing settings, but the provider or
existing hooks may act automatically; the limited checksum comparison does not
establish whole-HOME/global immutability.

`PermissionRequest` is already registered without a tool matcher. Its collector
stores opaque stdin bytes, not a Bash-only parsed shape. The fresh project hooks
only mark `UserPromptSubmit` and `Stop`; they do not return permission decisions
or add auto-allow rules. No parser or permission override is needed for this run.
Write/Edit payload fields, suggestions and other file-tool shapes remain
**unknown until observed**, not inferred from UI labels or synthetic fixtures.

Checklist (also printed before launch; use only throwaway files in printed `work/`):

1. For RC2, stop at every login/upgrade/trust/global-config gate, including `work/`
   trust; do not use the generic trust exception.
2. Submit a trivial prompt.
3. Request **Write (Create file)**. Leave its approval visibly **pending**, then
   manually **allow once**.
4. Request a separate Write/Create-file approval; leave it pending, then **deny**.
5. Request **Edit** on an existing throwaway file from the allowed step; leave its
   approval pending, then **allow once**. Request another Edit, pause pending, then
   **deny**.
6. Repeat pending → allow once and a separate pending → deny for **each other
   available file tool** that can safely use only throwaway work files. If a tool
   is unavailable, auto-allows, or never asks, report that tool/step as blocked;
   do not substitute Bash evidence or invent a tool name/payload. Never select
   always-allow, bypass permissions, change permission mode, or write permission
   configuration to force a prompt.
7. Press Esc during a long answer.
8. Use `/clear` or start a new session.
9. Exit and wait for the wrapper's final report.

RC2 remains **BLOCKED pending new raw capture and private review**, not fixed by
this preparation. Raw hooks can include file contents, prompts, paths and account
details: keep them private; do not paste payloads or copy them into the repository.

**Return:** only the printed capture directory path. If a gate prevented a step,
mention which step/gate without pasting raw contents.

## Codex — one command

```sh
python3 scripts/harness-capture/codex.py
```

The child receives two **argv elements** following separate `-c` flags:
`projects."<absolute throwaway work directory>".trust_level="trusted"` and
`notify=[<Python>, <private collector>, "--event", "CodexNotify", "--"]`.
The TOML project key is a quoted string, not an unquoted dotted path. Spaces,
single quotes, backslashes and Unicode are retained without shell evaluation.

The top-level `notify` array in `~/.codex/config.toml` is read **only** using
Python 3.11's standard-library TOML parser. Missing config/key or an empty array
means no existing chain. Malformed/unreadable/unsafe config, a symlink/hardlink, or
a notify value other than an array of nonempty strings without NUL **refuses the
launch**. No fallback silently replaces the user's notify. Profile-nested notify
is not treated as the top-level notify; nonstandard configuration mechanisms are
not supported by this kit.

On notification, the private collector first saves argv and any available stdin.
It then starts the original notify argv plus **all the same notification arguments**
(including the final opaque payload), without waiting, with disconnected stdio.
Once the original command is safely known, it is still attempted if capture storage
fails; a capture failure must not suppress the user's own notification.
No shell interprets this command. Thus the user's existing notify program **will
run**, with whatever effects it normally has; review your own configuration first.
Its stdout/stderr are not captured. A launch failure creates a private
`raw/notify-chain-error.txt` marker; there is no automatic retry or fabricated
success. Relative commands resolve in the capture working directory, as they do
for the child harness. No production Swift hook/parser or adapter changes are made.

Checklist:

1. Submit a trivial prompt.
2. Request a throwaway command requiring approval; approve it.
3. Request another approval; deny it.
4. Press Esc during a turn.
5. Exit. Never accept a startup trust prompt as a workaround.

**Return:** only the printed capture directory path, plus the name of any blocked
step/gate (no raw payload/configuration contents).

## OpenCode — one command

```sh
python3 scripts/harness-capture/opencode.py
```

The child is `opencode --port <p> --hostname 127.0.0.1`. The port comes from an
ephemeral IPv4 loopback bind that is released before launch. `endpoint.json`
records it. A bind race is possible; no remote bind or automatic harness retry is
attempted. Do not enable a remote listener or change authentication to make this work.

An owned background supervisor polls **only** `http://127.0.0.1:<p>/doc` for up to
30 seconds. Each request has a 2-second total deadline and a 2 MiB read limit.
The raw document is saved as `raw/doc.json`; the kit parses an OpenAPI JSON `paths`
object. For **every GET path** advertising response content `text/event-stream`,
it starts a separate `curl -q -N` capture. `streams.json` records accepted/refused
paths, file mapping, limits, EOF and collector results, not harness status.

Only literal relative paths beginning with one slash, with ASCII letters, digits,
underscores, hyphens and slashes, are accepted. Double slashes, dots/traversal,
percent escapes, query/fragment strings, URL templates and absolute/off-host URLs
are refused and recorded; `servers`, command-like document fields and links are
never executed or fetched. No remote commands or requests are derived from `/doc`.
Proxies, redirects and `.curlrc` are disabled. A non-JSON/incompatible document,
no SSE paths, a refused path or a failure is **missing evidence**, not success.

Collectors are bounded to 16 streams, **32 MiB per stream**, and 15 minutes; more
than 16 discovered valid paths refuses collection instead of silently selecting a
subset. Limit/EOF/stopped reasons are recorded. Exiting/interruption stops and
reaps only retained child-process handles (terminate, bounded wait, then kill and
bounded wait). No PIDs are persisted, read back or used for later cleanup. A
cleanup failure is explicitly recorded, not converted into a success signal.
Leave enough time for readiness before performing scenarios; if `streams.json`
reports a readiness/document problem, return that limitation instead of retrying
with a different bind or configuration.

### V3 read-only session evidence

The previously captured OpenAPI document has **no documented GET for the TUI's
current/selected session**. The following inventory is documentation structure,
not observed HTTP responses or a promise of installed-version compatibility:

| Documented GET | GET summary | 200 JSON response type | Capture action |
| --- | --- | --- | --- |
| `/session` | List sessions | `Session[]` | Poll if documented in this run |
| `/session/status` | Get session status | ID-keyed map of `SessionStatus` | Poll if documented in this run |
| `/experimental/session` | List sessions | `GlobalSession[]` | Poll if documented in this run |
| `/api/session` | List sessions | `SessionsResponse` (`data` array, `cursor` object) | Poll if documented in this run |
| `/api/session/active` | List active sessions | Object with `data` object | Poll if documented in this run |
| `/session/{sessionID}` | Get session | `Session` | Record refusal: needs an explicit ID contract |
| `/api/session/{sessionID}` | Get session | Object with `data: SessionV2Info` | Record refusal: needs an explicit ID contract |

All five literal GETs have no required parameters in the inspected document.
Optional query parameters are **never supplied**. `SessionStatus` is an object
union; one variant also has integer `attempt`, string `message`, object `action`
and integer `next`. This is schema knowledge, **not captured response semantics**.
Other dynamic session children, todo, diff, message, history, context, permission,
question and session-event routes do not establish TUI selection and are not
polled. `/project/current` means current **project**, not selected session.
`/tui/control/next` ("Get next TUI request") is a control/request-queue GET and
is explicitly **excluded**, not a read-only selected-session endpoint. No guessed
`/session/current`, off-document target, long-poll queue, control or write request
is made. An active list, a server list with only one ID, or an idle/missing status
entry never establishes selection, completion, binding or resynchronization.

After `/doc` readiness, the kit checks this fixed reviewed inventory against the
**new run's** document. Only inline GET/200 `application/json` definitions with no
required/unresolved parameters qualify. Missing routes are not requested; documented
but incompatible routes and dynamic IDs are individually refused in
`session-polls.json`. No references, servers, credentials or links are followed.
Future/new current-session routes require a reviewed contract, not a heuristic.

Each of at most **five** independent workers issues a GET once per second from
its start (skipping missed ticks, never catching up), with at most one request per
worker. Polling and **all normal SSE collectors continue independently**: a
candidate's HTTP/auth/storage/cleanup failure does not cancel the other collectors.
No authentication is added or changed; 401/403 is recorded as **auth unsupported**.
Redirects, proxies and `.curlrc` are disabled, as for SSE. Each request has a
**0.8-second** total deadline and **256 KiB** response cap. Each candidate is
bounded to **900 requests**, **15 minutes** and **8 MiB including JSON framing and
base64** (at most 4,500 requests and 40 MiB across five files). File budget is
reserved before issuing a request; a near-full file stops without a partial frame.
Owned-process cleanup has bounded waits in addition to collection deadlines.

`raw/session-poll-<n>.jsonl` stores private 0600 frames with candidate path,
documentation provenance, wall-clock request time, HTTP status (or null when
unavailable), error, truncation, auth-unsupported and cleanup fields, plus base64
response bytes. Status may be unavailable if a response was stopped/truncated
before curl's status trailer; that is explicit missing evidence. Headers and curl
stderr/exception text are not saved. `session-polls.json` records per-candidate
eligibility, files, counts, limits and stop reasons, **not harness outcomes**.
Cleanup stops and joins owned workers, closes files/pipes, and reaps only retained
process handles. A failed reap stops that candidate and retains its handle in
memory with an explicit failure count; no PID is saved or used for later cleanup.
Interrupted readiness/document/storage failure means incomplete evidence, not a
fallback to another endpoint, ID, bind or authentication configuration.

Checklist:

1. Submit a trivial prompt.
2. Request a throwaway permission; approve it, then deny another.
3. Select an invalid model to cause an error.
4. Press Esc during a turn.
5. Observe the initial TUI session, then **switch to another session TWICE**
   (three observations total). Pause at least three seconds at each observation.
   Do not treat sessions appearing in a server list as proof of what the TUI shows.
6. Exit. If a step is blocked, report the step/gate without raw contents.

**Return:** only the printed **capture directory path**, plus any blocked step/gate.
The `raw/` directory and all response/stream files remain **private**. Do **not**
paste payloads, session IDs, prompts, account details, tokens or file contents.
The closest safe alternative is list/status-only evidence. **Needs a decision:**
an authoritative TUI-selected-session/switch source is still required; no adapter
binding or reconnect-resync guarantee is weakened by this capture mechanism.

## Phase 2 evidence modes (user-operated only)

These are opt-in evidence tools, **not production launch arguments or new adapter
capabilities**. Agents must never execute these entry points, including help/version
probes. Tests import helpers and inject synthetic process/PTY peers only.

### First-prompt help evidence — three separate user commands

```sh
python3 scripts/harness-capture/help_evidence.py claude
python3 scripts/harness-capture/help_evidence.py codex
python3 scripts/harness-capture/help_evidence.py opencode
```

Each command creates a fresh private capture and invokes only `<harness> --help`,
in `work/`, with stdin disconnected. It sends no prompt, adds no session/hook/notify
or permission arguments, and starts no HTTP/SSE collectors (including for OpenCode).
The intended operation is help only; installed-program behavior is not yet observed.
Combined stdout/stderr is saved to **0600 `raw/help.bin`**, never printed. Collection
is capped at **256 KiB / 5 seconds** after spawn, with owned-process cleanup below.
`help.json` records bytes, EOF/limit/interruption/failure, exit and cleanup failure.
An exit 0 means only the help command/collection finished, not first-prompt support.
No help parser automatically enables a launch form.

Checklist:

1. Use the prerequisites/privacy rules above and the normal existing configuration.
2. Run the three commands separately. Do not type prompts, accept login/trust/upgrade
   gates, change configuration, or rerun a different command to bypass a refusal.
3. Wait for each final checksum report. An absent/bounded/failed help capture is
   incomplete evidence; report the blocked command by harness name only.
4. Return only each printed directory path. Do not paste help output: even help can
   contain local paths, identifiers or unexpected sensitive diagnostics.

**Evidence boundary:** no complete user-provided help artifact with a known private
path was available for this task. Historical report references to help/options and
headless `-p` use do not prove the interactive first-prompt forms. All three forms
remain **unverified**. Task 8 must disable `firstPrompt` for all three kinds until
private review of actual user-produced help confirms each form. Web documentation
alone is not observed installed help. No contract/UI/adapter was changed here.

### Codex approval / OSC 9 evidence

```sh
python3 scripts/harness-capture/codex_approvals.py
```

This preserves the normal Codex capture's throwaway-directory trust override,
read-only notify discovery, replacing-notify chain and callback collectors, then
adds exactly **`-c tui.notifications=true`** for this child only. It supplies a copied
environment to the child, never edits or exports global configuration. Custom config
locations are still refused. Normal `codex.py` remains unchanged (no notification
flag or PTY recording added to that mode).

The child runs in an owned PTY with an initial terminal-size snapshot and controlling
terminal. Keyboard input and terminal output are forwarded with **64 KiB per-direction
queues** and nonblocking I/O; only **program output**, not a separate keyboard log,
is recorded. Echoed keyboard input may of course appear in output. Use a stable-size
terminal: live resize propagation is not implemented. The single-threaded PTY launch
uses a minimal controlling-terminal pre-exec hook; do not embed this helper in a
multithreaded runner. No new network listener is created by the kit.

- `raw/pty.bin`: private program output, capped at **32 MiB**; **900 seconds** total
  relay time after spawn. A full file stops the owned child, not an unbounded session.
- `raw/osc9.jsonl`: complete `ESC ] 9 ; … BEL` or ST-terminated OSC 9 candidates,
  each with wall time and base64 sequence, including terminators. Split chunks work.
  Maximum **65,536 bytes per sequence**, **1 MiB per framed file**. Oversized and
  incomplete candidates and a full event file are reported; no partial frame is
  written. A full OSC file stops event recording, while bounded PTY capture continues.
  This is byte evidence, not a full terminal-protocol/status parser; OSC 9;4 and any
  other OSC 9 variant are not automatically classified as approval notifications.
- `pty.json`: bytes, reason, exit, cleanup failure and OSC candidate counts/limits.
  EOF/disconnect/exit/no candidate is never success, completion, or approval proof.
  A candidate becomes approval evidence only after correlation with the user's
  pending-approval observation. Focus/terminal settings may suppress notifications.
  macOS can discard unread tail bytes when the last PTY slave closes; a capture is
  not a guarantee of complete output. Absence is not proof of no notification.

Checklist (all decisions remain manual):

1. Submit a trivial throwaway prompt in the printed `work/` directory.
2. Request a harmless throwaway command requiring approval. While it is pending,
   **unfocus this terminal for at least three seconds**, return, then approve **once**.
3. Request a second approval, unfocus again, then reject it. Never select always,
   auto-approve, global permission changes, or a startup trust/login/upgrade gate.
4. Press Esc during a turn; note which steps did not produce a prompt or notification.
   Do not weaken sandbox/approval policy or add extra flags to force evidence.
5. Exit Codex normally and wait for the wrapper's final report. Normal keypresses,
   including Ctrl-C, go to the child; the wrapper also cleans up on SIGTERM, relay
   deadline, storage/display failure or input disconnect. Closing/killing the entire
   terminal can prevent final reports; no automatic retry or stale-PID cleanup exists.
6. Return only the printed directory path and blocked-step names. Raw OSC/PTY text,
   notify arguments, prompts, IDs, config and account details stay private.

Cleanup retains only live `Popen` handles: EOF gets one one-second exit wait;
otherwise terminate, wait one second, kill if needed, and wait one second. No PID
is persisted/reloaded or process group searched/signalled. Files, pipes, selectors
and owned PTY descriptors are closed; original terminal attributes and stdin/stdout
flags are restored, even when both share a file description. Failed reap/restore
is recorded as failure, never retried later by PID. The wrapper does not own every
descendant a harness or the user's notify program may start. Collection deadlines
do not promise a hard real-time bound on OS spawn, filesystem latency or cleanup.
SIGKILL/power loss still cannot guarantee restoration or the final checksum report.

### OpenCode permission-ask mode — deliberately not available

Read-only official documentation reviewed on 2026-10-21:
[configuration precedence/merge](https://opencode.ai/docs/config/#precedence-order)
and [permissions](https://opencode.ai/docs/permissions/). The config page documents
`OPENCODE_CONFIG_CONTENT` as runtime inline configuration, merged with earlier
sources, with conflicting keys overridden and unrelated settings preserved. Managed
settings have higher priority. The permissions page documents `ask`, last-match
rules and agent-specific permissions taking precedence. These are current public
documentation claims, not captured installed-version behavior.

The existing captured-doc inventories in the surfaces/V3 reports prove API paths
and response shapes, **not the Config permission schema or how a scalar/object
override interacts with nested existing deny/allow rules and agent permissions**.
Those reports supply no user-designated private doc path that can safely be read
again here. Thus the joint documentation-plus-captured-structure proof required
for a permission override is missing. No speculative env value, global/project
permission file, permission-ask entry point or production permission change is added.

**Needs a decision:** obtain a user-designated captured Config structure and a
documented, installed-version-compatible merge/replacement rule that forces the
intended ask without silently weakening existing restrictions. Revisit only with
that evidence. **Closest safe alternative:** the existing normal capture:

```sh
python3 scripts/harness-capture/opencode.py
```

Use its full checklist above (permission approve/deny only if naturally offered,
error, Esc, initial session and two switches with three-second pauses). If commands
auto-allow, report the permission step as blocked; do not change configuration to
force it. This is not a promised permission-ask capture. Existing capabilities and
all historical fixtures remain unchanged until actual new evidence is reviewed.

## Files, integrity and cleanup

- `checksums-before.json` retains size/SHA-256 metadata for **both**
  `~/.claude/settings.json` and `~/.codex/config.toml`; `checksums.json` retains the
  before/after metadata, plus the final
  `unchanged`, `missing` (absent both times), `changed` (including creation/deletion)
  or explicitly unreadable result. Its `changes` field and the terminal summary
  list **added, removed and modified top-level JSON key / TOML key or table names
  only**, once each, sorted, never values or nested paths. A nested change names
  only its top-level container (for example, `projects` or `notice`). Per-key typed
  value digests and raw names are compared only in memory, never saved. Formatting
  or object-order-only changes can change the whole-file hash with empty name lists.
  Creation lists added names; deletion lists removed names; empty/missing files can
  have no names. Only explicitly allowlisted public configuration names are printed;
  unknown/dynamic names, including paths, secrets disguised as identifiers, escaped
  or control-character names and oversized names, collapse to **`<redacted>`** once
  per category, not an escaped or truncated copy. Each category is capped at 64
  names including the redaction marker. Future legitimate fields may be redacted
  until their public names are added to the allowlist.
  Invalid JSON/TOML (including non-object JSON, duplicate JSON keys and non-JSON
  constants), decode/read/ownership/no-follow/size failures report **unreadable**
  with no invented changed names or parser exception text. Size/SHA-256 is retained
  when bytes were safely read, even if parsing failed. Contents are never printed
  or copied into the report. The final comparison also runs after generation errors,
  failed launches and ordinary Ctrl-C/SIGTERM cleanup. An unreadable before-check
  refuses launch, but still retains metadata/results for both files.
  A changed checksum detects a change, not who made it; nothing is auto-restored.
- `launch.json` records private launch argv, working directory and checklist.
  Claude settings, the Codex notify chain and copied collectors are private too.
- `raw/<event>.jsonl` has one locked, append-only JSON frame per hook invocation,
  timestamp, argv and **base64 stdin** (binary-safe, including newlines/NUL).
  Concurrent hooks do not truncate or interleave frames. Per-event hook order
  follows lock acquisition, not necessarily causality between harness events.
  Stdin is capped at 4 MiB and 0.5 seconds; a boolean marks truncation/timeout.
  Interactive TTY stdin is never consumed. Hook commands have a 3-second Claude
  timeout. Hook storage itself has no total byte cap; keep these sessions short.
- Symlink path components, nonregular/multiply-linked files and nonprivate capture
  destinations are rejected, never followed or overwritten. These guards are not
  a sandbox against your own harness running as your user. Raw evidence is retained
  locally for review; there is no automatic deletion, upload or stale-PID cleanup.
- SIGKILL, power loss or a forcibly closed terminal cannot guarantee a final
  checksum/cleanup report. Keep the wrapper running until the child exits; an
  absent final report is missing evidence. Inspect private captures locally, and
  delete the printed directory yourself when no longer needed.

## Repeatable validation — no harness execution

From the repository root, these commands compile source in memory and run stdlib
`unittest` fixtures. They never run any of the three entry points, harness binaries,
help/version commands, real notify commands, or read real global configurations.
The only subprocesses in tests are **our copied Python collector**, with synthetic
input. Launch/notify/curl assembly uses recording callbacks and in-memory pipe
fixtures; evidence tests additionally use owned synthetic PTY peers. No installed
or fake harness executable or network server is started by the Python tests. Supply
a disposable synthetic HOME (the directory must already exist) for the suite:

```sh
python3 -B -c 'from pathlib import Path; paths = sorted(Path("scripts/harness-capture").rglob("*.py")); [compile(p.read_bytes(), str(p), "exec") for p in paths]; print("Syntax OK:", len(paths), "Python files")'
test_home="$(mktemp -d)"
HOME="$test_home" PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s scripts/harness-capture/tests -v
rmdir "$test_home"
```

No external Python package, Swift target or S2 parser is required. Full `swift build`
and `swift test` remain repository validation, not live-harness acceptance.
