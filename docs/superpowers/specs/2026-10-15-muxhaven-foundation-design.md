# MuxHaven Foundation Design

**Date:** 2026-10-15  
**Status:** Initial architecture baseline; implementation of the full product requires separate reviewed feature designs.  
**Repository:** `bigtomcat6/muxhaven`

## 1. Intent and success criteria

MuxHaven is a native macOS workspace consolidating several command-line coding harnesses (starting with OpenCode; eventually Claude Code/Codex CLI) under one tab/attention system. Users should know which agent is working, completed, failed or awaiting action without switching repeatedly between terminal windows.

Release **MuxHaven 1.x** focuses on local macOS terminal hosting and stable agent state. Release **MuxHaven 2.x** may add cross-device clients to the same host. These product versions are **not** OpenCode's TUI v1/v2 protocols, both of which must be treated as compatibility targets for MuxHaven 1.x.

**Bootstrap acceptance:** repository builds with SwiftPM, contains an actual (but non-functional) macOS SwiftUI window shell, has separately testable Core/Host modules, has a normalized status tracker and session identity model, and documents unfinished work truthfully. The bootstrap does not claim to run real TUI processes.

## 2. Options evaluated

- **Recommended — lightweight SwiftPM monorepo:** one repository, shared Foundation-only Core, macOS Host and SwiftUI client, local module boundaries now; add network transport/packages only when needed. Testable without requiring Xcode for the shared models.
- **Single macOS app target:** fastest first screen but couples terminal processes to view lifetimes; difficult to add remote viewers without refactoring.
- **Separate repositories/services from day one:** premature API/versioning/CI overhead before a working PTY renderer exists.

The initial implementation chooses the first option. No external terminal renderer or RPC transport is pinned until an isolated compatibility probe is conducted.

## 3. Boundaries and responsibility

- **`MuxHavenCore`** — typed `TerminalSessionID` and `HarnessSessionID`, `TerminalSession`, `HarnessKind`, `AgentStatus`, and event-driven `AgentStatusTracker`. No AppKit, SwiftUI or network/PTY dependencies.
- **`MuxHavenHost`** — owns a thread-safe `SessionRegistry` today, will later own local PTY child processes, resize policy, terminal-screen snapshots and harness adapters. A terminated view must not implicitly mean a terminated agent.
- **`MuxHavenMac`** — SwiftUI/AppKit window, sidebar, future terminal renderer attachment and notifications. In this bootstrap it presents a truthful empty state.
- **Future transport and clients** — require a separate design; do not create empty network APIs, unsupported iOS targets or WebSocket stubs in the bootstrap.

A terminal tab may show a harness session. A harness can open/switch sessions independently of the tab. A single harness session may be watched by multiple tabs. Therefore `TerminalSessionID` and `HarnessSessionID` must never be interchangeable.

## 4. Agent state contract

Core statuses: `idle`, `working`, `retrying`, `waitingForInput`, `completed`, `failed`, `cancelled`, `disconnected`.

- `idle`: no known execution; never silently translated to `completed`.
- `working`: execution-start or resumed input event.
- `retrying`: a retry was explicitly scheduled.
- `waitingForInput`: an authorization/question request is pending.
- `completed` / `failed` / `cancelled`: only explicit terminal execution events or authoritative snapshots may set terminal outcome.
- `disconnected`: connection to monitoring transport lost; use a fresh authoritative snapshot to recover, not an inference from missing events.

`AgentStatusTracker` is an intentionally small reducer; event transports and provider-specific uncertainty logic belong in future adapters. It does not yet implement timestamped transitions, stale-event sequence handling or event persistence; these belong in the adapter design before production use.

## 5. Future terminal and remote design constraints

One authoritative host owns each PTY and its terminal dimensions. UI windows attach/detach independently of process lifecycle. For remote use, keep *input-control ownership* separate from *PTY resize ownership*. Default remote viewing will be read-only and keep a stable character-grid layout. Separate renderers may differ in glyph rendering, so character-grid fidelity is the initial guarantee, not pixel-identical screenshots.

PTY output is not the canonical source for harness completion status. OpenCode v1/v2 APIs must use separate adapters; if a TUI switches its own session, the host must reconcile the currently displayed `HarnessSessionID` before showing a status on the tab.

## 6. Safety and failures

- No externally bound listener or remote command execution in MuxHaven 1.x bootstrap.
- Host eventually needs explicit process shutdown vs detach vs agent cancellation, plus recovery after UI crashes.
- Never persist terminal output containing secrets unless a future opt-in design documents retention and redaction.
- A lost SSE/API stream means `disconnected` or `unknown`, not successful execution.
- Remote features require authentication, encryption, access revocation, a single-writer policy and an independently reviewed threat model.

## 7. Validation and compatibility

Initial tests verify identity separation, Codable persistence, status transitions, disconnection handling and actor-isolated registry behavior. Run `swift test` and `swift build` on the SwiftPM package. Linux Swift validates portable models only; the macOS window, AppKit/PTY compatibility, sandbox requirements, mouse/keyboard protocols, and native `.app` packaging must be tested on macOS before a functional release.

## 8. Milestone map

1. **Foundation (this bootstrap):** structure, pure models, tests, docs, empty SwiftUI shell.
2. **Local terminal spike:** compare terminal emulator options; verify OpenCode TUI v1/v2 rendering, resize, scrollback, shell startup and PTY teardown on macOS.
3. **V1 macOS MVP:** tabs, host-owned PTYs, user shells, OpenCode adapters, reliable states and attention UI, lifecycle recovery.
4. **V1 hardening:** limits, accessibility, performance, notifications, packaging, user settings, security tests.
5. **V2 groundwork:** separately reviewed authenticated host transport, screen snapshot/resync, read-only viewers and controlled input handoff.
6. **V2 clients:** iOS/web optional, after the host transport stabilizes.

## 9. Deliberately excluded from bootstrap

A working terminal renderer, PTY creation, OpenCode HTTP/SSE clients, a daemon, mobile app, network endpoints, model SDKs, shell theme modification, broad process-scanning heuristics, and signing/notarization. None is necessary to validate the initial repository boundaries.
