# Claude Write/Edit permission capture

Date: 2026-10-24, Australia/Sydney.

**Write/Edit request capture completed; application integration remains unverified.** The installed Claude Code UI displayed version **2.1.309**. The existing private capture wrapper ran against disposable files and exited with code 0. No raw payloads, session identifiers, transcripts or machine-specific paths are included here.

## Authorization and conditions

The user authorized the operator to perform the capture, then explicitly authorized two narrow exceptions to the older RC2 procedure: trust this run's exact temporary `work/` directory, and switch only this running session from automatic mode to manual mode. The trust decision is recorded by Claude in its own state. No permanent tool authorization, permission rule, settings edit, login or upgrade was performed by the operator.

The initial automatic-mode Write and Edit each executed without a permission prompt. These are execution observations, not approval evidence. After the authorized mode switch, the UI displayed manual mode and the captured requests reported `permission_mode: "default"`.

## Observed cases

| Tool | Decision | Pending observation | Result |
| --- | --- | --- | --- |
| Write | Ordinary Yes, once | Create-file prompt; target absent | Target created; matching PostToolUse and Stop |
| Write | No | Separate create-file prompt | UI reported rejection; target remained absent |
| Edit | Ordinary Yes, once | Edit prompt; previous contents unchanged | Target changed; matching PostToolUse and Stop |
| Edit | No | Separate edit prompt | UI reported rejection; prior contents preserved |

There were **four complete PermissionRequest frames**, two per tool, with four distinct prompt IDs and one shared session ID. Each request was 1,014–1,057 bytes, below the adapter's 65,536-byte payload bound. All four prompts were observed before a decision; the session-wide accept-edits option was never selected.

No PermissionDenied or PostToolUseFailure frames were emitted in this capture. The rejected prompts also had no matching Stop or PostToolUse. UI rejection and unchanged files prove the operator's decisions, but do not establish an authoritative rejection/completion hook. Do not map missing events or stopped output to success.

## Privately verified request schema

All four requests had exactly these top-level fields:

```text
session_id: String
transcript_path: String
cwd: String
scratchpad_dir: String
prompt_id: String
permission_mode: String
effort: { level: String }
hook_event_name: String (PermissionRequest)
tool_name: String (Write or Edit)
tool_input: Object
permission_suggestions: Array
```

Write input had exactly `file_path: String` and `content: String`. Edit input had exactly `file_path: String`, `old_string: String`, `new_string: String`, and `replace_all: Bool`.

Each suggestions array contained exactly one object, with the observed public protocol values:

```json
[{"type":"setMode","mode":"acceptEdits","destination":"session"}]
```

This describes a suggestion in the request, not a permission decision made by the operator. These observations cover only this installed version and these shapes; they do not justify accepting arbitrary additional fields or other tool names.

## Evidence and boundaries

Raw frames remain in the private capture directory returned to the user. Its root permissions were verified as `0700`; the wrapper writes raw frames privately. `operator-observations.json` in that directory records case outcomes, frame hashes and final counts without copying raw payloads into Git.

The wrapper's final checksum comparison reported `.claude/settings.json` and `.codex/config.toml` unchanged. This is a limited comparison, not proof that all HOME files stayed unchanged; Claude's trust/session state is outside that claim.

This run completes the requested Write/Edit allow-once and deny capture. Other file tools, Escape cancellation and clear-session scenarios from the broader RC2 checklist were not tested. It does not establish MuxHaven waiting-state recovery, notification delivery, real app acceptance, other provider behavior or release readiness. The strict adapter still requires implementation and regression verification against these observed file-tool shapes.
