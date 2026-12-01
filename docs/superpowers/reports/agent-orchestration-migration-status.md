# Agent orchestration migration status

Date: 2026-12-02. Status: **source implemented and focused tests passing; no
acceptance claimed**.

This branch ports the approved agent-orchestration work into the public
repository. Production source, tests, the helper/CLI, packaging integration and
the synthetic GUI acceptance fixture are implemented locally. Focused Swift
tests pass, but the full suite, macOS app build, GUI/provider behavior, packaging
and real runtime acceptance are not established here.

## Implemented in this change (source and focused tests only)

- Core wire values and Host capabilities: `AgentCommand`, `AgentFamilySnapshot`,
  `AgentOrchestratingHost`, `HostHello`/`HostRuntimeInfo` revision 1.
- Host orchestration: credential-scoped main control, managed OpenCode children,
  family/member persistence, durable events and notices, restore/rebind, Shell
  refusal and child isolation.
- App UI and model: main creation, child cards, drill-in/back, Return to Main,
  approvals/permissions, notices and notifications.
- `muxhaven-agent` helper/CLI and its launch-scoped environment.
- Packaging integration: agent helper embedding/signing, ingress prompt resource,
  archive validation, local app assembly and the eight-Mach-O inventory.
- `scripts/app/agent-orchestration-gui/` synthetic Claude/OpenCode
  providers, disposable XCUITest project writer, guest driver and fixture README.
- `scripts/app/test-agent-orchestration-gui.sh` host-side Tart entry point.
- `docs/superpowers/specs/2026-12-01-agent-orchestration-design.md` public
  design contract.

This is source-complete scope, not acceptance evidence. The fixture reports
`BLOCKED` when required source integration is absent; an integration result is
not a GUI failure.

## Verification evidence

- Focused Swift tests under the shared build lock: 259 passed.
- Independent repository-root run under `lockf` with `swift test --no-parallel
  --filter
  'directGUIConversationSendTakesControlBeforeDispatchButKeepsOtherActionsDirect|managedAgentChildRoleIsPublishedAtomicallyWithItsRecord|sameHostRecoveryRefusesShellAndKeepsManagedAgentChildIsolation'`:
  3 passed. The atomic-role test contains two cases.
- An earlier full local suite was not green: 11 conversation localization
  failures are known. The latest full local suite is pending.

Not checked in this packet: full-suite green, macOS app build, GUI interaction,
real provider behavior, archive/DMG packaging, or Tart execution. Tart doctor
could not run because available space was below its threshold (51.5 GB free;
100 GB required); no disk cleanup was performed.

## Checklist

- [x] Port Claude main-session control and OpenCode managed child control (source and focused tests; not accepted).
- [x] Port the UI, notifications, hard gate and persistent events (source and focused tests; not accepted).
- [x] Preserve existing peer messaging and child isolation across restore and Shell refusal (source and focused tests). Public `main` already contains peer messaging; it was not ported twice.
- [x] Preserve Stop/wait coexistence and Xcode/packaging behavior (source and focused tests; packaging not exercised).
- [x] Port the synthetic GUI acceptance fixture and Tart runner.
- [ ] Reach a green full Swift suite (the previous full run had 11 known conversation localization failures).
- [ ] Build the macOS app and exercise the affected GUI interaction.
- [ ] Run real runtime GUI, provider and packaging acceptance.
- [ ] Run the V2 trial after implementation (not begun).

## Guardrails

- Keep Host/service and client paths compatible, including older-Host behavior and protocol/version differences, when the port lands.
- Preserve the GUI/probe gates and the safe short socket path. Use the manual Tart VNC fallback when the XCUITest cache path blocker appears; do not weaken production socket or path checks to make the automated check pass.
- Do not import private histories or Git objects, and do not add private links, logs, credentials or user data here.
- Treat this list as scope, not evidence: every item remains open until its own change and verification are reviewed.
