# Preview readiness fixes

Date: 2026-10-24 (Australia/Sydney).
Authority: the user requested completion of the readiness audit's six preview work packages, then deferred Claude file-tool capture until other fixes are complete.
Baseline: `0e0a29a`; clean feature checkout; 484 tests / 50 suites and both builds passed in this conversation.
Spec: [Phase 2 preview](../specs/2026-10-21-phase-2-v0-1-preview-design.md), especially status identity, attention, and acceptance.

## Scope and decisions

- Repair existing preview behavior; do not start the background Host or deferred visual redesign.
- Reuse this clean non-main checkout. Leave changes uncommitted for review; preserve the probe checkout and existing installed app/sessions.
- Preserve capture-derived provider schemas. Claude file tools and real provider delivery remain pending user evidence; do not run provider sessions or change user configuration.
- Completion identities use Claude prompt IDs, Codex turn IDs, OpenCode completed-message IDs, and OpenCode error event IDs. Namespace identities by kind. No heuristic success inference or capability expansion.
- Cancel dismisses its own launch panel. Before creation it prevents a launch; if creation has already returned a new owned terminal, end that terminal without selecting it or saving launch preferences. Never close a newer panel or affect an earlier session. Cancellation cannot undo provider side effects already performed during startup.
- Cmd-W returns Home only from the main session window with no attached sheet/modal. Settings and sheets retain native handling.

## Task 1: Adapter outcome identity

Write failing adapter-to-tracker/read-state/notification regressions for duplicate delivery after input, new outcome identities, and OpenCode message updates with different envelope IDs. Wire identities using existing validated fields. Run focused adapter/status tests, then the full Swift suite and build.

## Task 2: Window routing and launch cancellation

Use macOS-only model/AppKit unit tests with a controlled asynchronous Host boundary (no real providers). Prove Settings/sheet close does not change the main route, cancellation before and after creation, replacement panel protection, and normal launch. Add minimal model/view fixes; verify native shortcuts in a separate review bundle where possible.

## Task 3: Integrated validation

Run the full Swift suite, builds, packaging checks, capture-tool tests, and Linux compile/link where the local runtime is available. Use a separate locally staged review bundle for native checks, without replacing the user's installed app. Preserve evidence boundaries: a fake provider is not a real provider; notification policy tests are not OS banner evidence.

## Task 4: Acceptance handoff and documentation

Replace stale README progress with a concise current status. Write a fresh readiness report and a concrete in-person checklist, including one-week daily-use tracking; retain historical failures unchanged. Record Claude capture as user-deferred. Obtain one fresh-context read-only review of the complete diff and fix material findings with regressions.

## Review focus

- Replay must not generate a new unread result or notification; a different turn must still notify.
- Missing/invalid provider identity must not cause unrelated turns to collapse.
- Late launch results must not select a session, change preferences, or dismiss a newer panel after cancellation.
- Cmd-W must retain the session PTY and respect modal/Settings focus.
- Synthetic checks must not be reported as real provider, OS notification, macOS 14, or daily-use acceptance.
