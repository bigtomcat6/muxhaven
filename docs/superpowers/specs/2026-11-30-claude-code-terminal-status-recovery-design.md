# Claude Code terminal status and recovery (implementation note)

Date: 2026-11-30

## Scope

This note records the contracts implemented for the Claude Code terminal feature
in PR #109. It covers Core/Host ownership and does not change the separate
OpenCode or Codex adapters.

## Launch boundary

- A Claude Code launch is a Host-created dedicated PTY program (`claude`), not a
  command typed into a MuxHaven shell. The Host writes a private, hooks-only
  `claude-settings.json` and passes `--settings <path>`.
- A fresh launch adds a generated `--session-id <UUID>`. A reviewed restore
  passes the validated existing UUID as `--resume <UUID>` and does not add a new
  session ID.
- Exactly seven hooks are installed: `SessionStart`, `UserPromptSubmit`,
  `PostToolUse`, `PermissionRequest`, `Notification`, `Stop`, `SessionEnd`.
  Five of the seven remain fail-open and silent. `PermissionRequest` is the
  only hook allowed to emit a permission decision, and only the exact schema
  below; when no eligible local viewer answers it, Claude still asks in the TUI.
  `Stop` may emit one bounded peer-message continuation under the agent
  messaging exception below.
- User/project Claude configuration is never edited. The shell integration does
  not wrap `claude`, so ordinary-shell Claude is never adopted.

## Status and evidence

- `SessionStart` binds a managed session and keeps its transcript path. A
  `UserPromptSubmit` supplies the first-prompt title. A later same-session
  `SessionStart` preserves the title and current state.
- `PermissionRequest` maps to `needsConfirmation` as the dialog opens, unless it
  names a different prompt than the active one. It also identifies the request
  and its exact summary for the local permission bridge below. `Notification`
  `permission_prompt` also maps to `needsConfirmation`; Claude sends it only
  after the dialog has stayed open for several seconds. `idle_prompt` maps to
  idle. `PostToolUse` returns an active confirmation to running. Unknown
  notification categories change nothing.
- `Stop` and idle notifications are not completion evidence. A verified result
  requires a structured harness outcome; Claude's managed hook wire does not
  publish one.
- `SessionStart` `clear`/`resume` may race the previous `SessionEnd`. An explicit
  successor start is accepted without waiting for the old end; once the new
  session is bound, delayed previous-session prompts, notifications, stops and
  ends are ignored. `clear`/`resume` ends never mark the successor
  idle/unavailable.
- A managed Claude payload with an unknown event, or with a missing or malformed
  field the parser reads, is dropped. It never falls back to the legacy adapter,
  which would otherwise treat `Stop` as success. Fields the parser does not read
  are ignored, because Claude Code adds hook fields in ordinary releases and
  rejecting them would stop all status updates.

## PermissionRequest

Observed with Claude Code v2.1.332:

- The real permission dialog opens about 30–58 ms before the hook marker is
  observed, so the TUI is already asking while the helper starts.
- The helper gets about five seconds to answer. A TUI **Yes** during that wait
  is accepted; a later `deny` from the still-pending hook is ignored. A TUI
  **No** cancels the request.
- A hook `timeout: 4` returned after a measured 3984 ms. Claude's TUI stayed
  usable throughout.
- Only the exact permission hook output is honored.
  `hookSpecificOutput.hookEventName` must be `PermissionRequest`;
  `decision.behavior` is `allow` or `deny`; `decision.message` is an optional
  deny message. No other event may emit a decision.

The hook stays silent and fail-open when the private bridge cannot answer.
Permission answers never use simulated TUI keystrokes (`y`/`n`) and never write
permission rules.

Product design: the helper uses the terminal's existing private sibling socket,
not a new listener. It allows 250 ms for admission and, when no viewer is
admitted, leaves the dialog to the TUI. An admitted viewer has 30 s of human
decision time inside a 35 s outer helper deadline. The request summary is
limited to an exact Bash command or an absolute Read path. Any `tool_input`
field outside that shape falls back to the TUI, while unknown top-level hook
fields are ignored so a routine Claude release does not remove the GUI path
without notice. The viewer is a
signed, same-machine attachment; degraded remote or older GUIs do not receive
answer controls and fall back to the TUI. The other five status hooks are
unchanged here; Stop's messaging exception is below.

The App watches only from the selected, visible, synchronized, writable local
PTY attachment. Hiding, minimizing, deactivating or switching away cancels the
watch and clears the panel. Allow/Deny is sent through the attachment; the App
does not clear the question or change the waiting status optimistically.

### Deployment trust limit

The GUI permission path exists only for the local desktop application that
installed and can vouch for this exact Host. The shipping namespace requires the
Developer ID-signed desktop identity with a matching Team ID. The development
namespace accepts only an ad-hoc desktop bundle that contains this exact Host
build. A standalone, staged ad-hoc development Host has no trusted enclosing
desktop anchor, so it deliberately exposes no GUI permission control and leaves
the prompt in the TUI. This is the existing deployment trust rule, not a
separate release or weakened trust mode. A native GUI trial in that staged
configuration remains blocked/untested; no fallback trust path was added.

## Agent messaging Stop exception

The launch-scoped settings may add exactly one narrow permission rule,
`Bash(<absolute muxhaven-hook> agents:*)`, with the executable path quoted for
the shell only when it needs quoting. A launch may also load one private
`--plugin-dir` tree with a `skills/muxhaven-agents/SKILL.md`; the tree lives in
the terminal's private runtime directory and no user, project or global plugin
configuration is edited. The probe on Claude Code 2.1.332 used a skills-only
tree: no manifest is required, the tree loads without a prompt, and the skill
body stays lazy until the skill is activated.

A bounded, launch/session-scoped FIFO holds peer messages for a busy managed
session. An item is accepted while the target is positively busy or is waiting on
a verified pending permission/question. The agent messaging integration routes
Stop through the `claude-stop` helper: it first forwards the same status envelope
as the other status hooks, then may return at most one queued message as a Stop
continuation, and only when `stop_hook_active` is explicitly `false` and the
event matches the current live launch and session. When that exact Stop also
matches the current prompt's permission or question wait, it reconciles that one
wait—even if the status frame arrives later—and then may drain the queue; an
unrelated or stale wait stays untouched. The item is removed before the reason is
returned; a repeated, active or unidentified-replay Stop stays silent. The continuation uses the
standard Stop decision shape `{"decision":"block","reason":<message>}`. A queue
receipt is not delivery. Idle and unknown-draft targets neither queue nor receive
a write; a permission-waiting target may accept a bounded queue receipt, but the
wait is never answered or dismissed by this path, and this exception adds no idle
delivery.

The seven hook events and the exact `PermissionRequest` decision contract are
unchanged.

## Durable recovery

- A retained Claude record stores `ClaudeCodeSession`: harness session UUID,
  sanitized transcript path, bounded title and coarse state.
- `HostRestoration.claudeCode` carries that verified snapshot to the target. The
  target must advertise `claudeRecoveryRevision == 1` together with the existing
  lifecycle and record-transfer revisions; older Hosts reject the transfer
  before any source end.
- The reviewed UUID and directory are compared with the retained record, not a
  mutable title/state/transcript snapshot. Source termination may change those
  fields after review.
- A replacement import is provisional until a fresh managed
  `SessionStart(source: resume)` names the requested UUID. Until then no target
  catalogue row is persisted and the old route/record remains. On a missing or
  rejected resume, the provisional PTY is terminated and the route stays on the
  retained record. Attach and input never wait for this evidence.
