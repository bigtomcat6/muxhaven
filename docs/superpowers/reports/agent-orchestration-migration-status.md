# Agent orchestration migration status

Date: 2026-12-02. Status: **tracking only; implementation not started**.

This document tracks migration of the approved agent-orchestration work into this
public repository. This draft adds documentation only; no product code is ported,
and no acceptance is claimed.

## Checklist

- [ ] Port Claude main-session control and OpenCode managed child control.
- [ ] Port the UI, notifications, hard gate and persistent events.
- [ ] Preserve existing peer messaging and child isolation across restore and Shell refusal. Public `main` already contains peer messaging; do not port it twice.
- [ ] Preserve Stop/wait coexistence and Xcode/packaging behavior.
- [ ] Rerun the Swift/package checks and real runtime GUI acceptance after implementation (not done in this tracking draft).
- [ ] Run the V2 trial after implementation (not begun).

## Guardrails

- Keep Host/service and client paths compatible, including older-Host behavior and protocol/version differences, when the port lands.
- Do not import private histories or Git objects, and do not add private links, logs, credentials or user data here.
- Treat this list as scope, not evidence: every item remains open until its own change and verification are reviewed.
