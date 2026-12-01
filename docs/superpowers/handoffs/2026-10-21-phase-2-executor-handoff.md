# Executor Handoff — Phase 2 (V0.1 preview)

- **Date:** 2026-10-21
- **From:** design agent (owns design decisions, contracts and the macOS UI)
- **To:** executor agent (owns the Host, the hook, the ingress code, scripts and evidence tooling)
- **Branch:** `feat/ui-shell`, local commits only; never push or open a pull request.

## 1. Read first

1. [AGENTS.md](../../../AGENTS.md).
2. [Phase 2 spec](../specs/2026-10-21-phase-2-v0-1-preview-design.md) — approved by the user on 2026-10-21.
3. [Phase 2 plan](../plans/2026-10-21-phase-2-v0-1-preview.md) — your tasks are marked **[E]**.
4. For background: the [phased delivery spec](../specs/2026-10-19-phased-delivery-design.md) §4, §5 and §9, the [UI spec](../specs/2026-10-20-ui-information-architecture-design.md), and the [Phase 0–1 handoff](2026-10-20-executor-handoff.md) (history of decisions, rounds 1–6).

## 2. State

- Phase 1B is complete: G1-R **PASS WITH ACCEPTED RISK** (2026-10-21).
- Plan Task 1 (contract) is done by the design agent: `HarnessActivity`, `HarnessStartup` and `AdapterCapabilities` (moved) in Core; `TerminalStatus` is `Codable` with a public initializer; `TerminalSession.status` is replaced by `activity`; `StatusSource.shellIntegration`; the environment names `MUXHAVEN_HOOK`, `MUXHAVEN_USER_ZDOTDIR`, `MUXHAVEN_RUNTIME` and `MUXHAVEN_STARTUP`; `TerminalLaunchSpec.startup`. `swift test`: 287 tests in 34 suites, no failures.
- `LocalTerminalHost` publishes `activity == nil` for every terminal until Task 6.

## 3. Ownership

- **Yours:** everything in the plan marked **[E]** — `Packages/MuxHavenHost` (except the contract below), `Packages/MuxHavenIngress`, `Apps/MuxHavenHook`, `Package.swift`, `scripts/`, README and reports, plus Host wiring in `Apps/MuxHavenMac/AppDelegate.swift`.
- **The design agent's:** the contract (`TerminalHost.swift`, `TerminalLaunchSpec.swift`, `Core/HarnessActivity.swift`, `TerminalSession`, `TerminalStatus`), every other file under `Apps/MuxHavenMac/`, `Packages/MuxHavenHost/Sources/MuxHavenHost/Client/` and its tests, specs, plans and handoffs. If one of these must change, record it under **Needs a decision**.
- New public Host types your tasks introduce (`HostConfiguration`, `HostRuntime`, `HarnessLocator`, `TerminalStatusRouter`, `ShellIntegrationEvent`, `Preferences`) are yours to create with the signatures the plan gives.

## 4. Standing authority

Work without stopping. When a plan step cannot be done as written, choose the more conservative option (reject, cap or disable), keep tests honest, and record the problem, choice, risk and revisit trigger under **Decisions taken under standing authority** in that task's report. Record under **Needs a decision**, and move on to work that does not depend on it, anything that would:

- change the design agent's files (§3) or a spec decision;
- add, upgrade, patch or fork a dependency;
- weaken an invariant: clients get raw PTY bytes, a network listener other than OpenCode's loopback appears, any user configuration file is written, a status is inferred from silence, output or exit codes, or a limit is raised;
- run a real Claude Code, Codex or OpenCode session (never; the user runs captures).

## 5. Your tasks

Plan Tasks 2 → 3 → 4 → 5 → 6, then 7, 8, 9 and 15, in that order, test-first, one local commit per task. After each task that changes `Package.swift` or Host, ingress or hook code, run the Linux check (Phase 0–1 plan, Task 8 Step 4). After Task 6 the design agent can build the status UI; after Task 8 the launch panel; after Task 9 workspaces; after Task 15 notifications.

Evidence (Task 7): the capture directories the user produced are private; read them only to derive structure, commit structure with synthetic values, never copy raw files into the repository.

## 6. Reporting

When you stop, give the user one summary in Simplified Chinese: tasks completed with commit hashes; test counts and known issues; what you could not verify; **Decisions taken under standing authority**; **Needs a decision**; and, if Task 7 is done, the exact capture commands the user should run next.

## 7. Prompt for the executor agent

```text
You are the executor agent for MuxHaven, continuing in muxhaven/ on branch feat/ui-shell.
Phase 1B is complete (G1-R passed); this is Phase 2, the V0.1 preview.

Read docs/superpowers/handoffs/2026-10-21-phase-2-executor-handoff.md in full first, then
the Phase 2 spec and plan it lists. Your tasks are the plan's [E] tasks, in the order in
handoff §5. Plan Task 1 (the contract) is already done by the design agent and should be
committed on feat/ui-shell; if `git status` shows changes you did not make, leave them
unstaged and mention them in your summary, and never stage files you did not change.

Work without stopping under the standing authority in handoff §4: decide conservatively,
record each choice under "Decisions taken under standing authority", record anything that
needs the user or the design agent under "Needs a decision", and move on to work that does
not depend on it.

Rules: test-first, one local commit per task on feat/ui-shell; run swift build and
swift test after each task, and the Linux check after each task that changes Package.swift
or Host, ingress or hook code; one independent review of everything after the design agent's
Task 1 commit before you stop. Never run Claude Code, Codex or OpenCode yourself; never edit
~/.claude, ~/.codex, ~/.config/opencode, shell startup files or any other user
configuration; never push or open a pull request; do not modify or delete the probe worktree;
do not change the design agent's files (handoff §3). Talk to the user in Simplified Chinese;
write code, comments, commit messages and documents in English (AGENTS.md); never claim a
check you did not run and read.

When you stop, give the user the summary described in handoff §6.
```

## 8. Round 2 (2026-10-22)

Round 1 delivered Tasks 2–9 and a partial Task 15 (`883d26a`; 416 tests in 43 suites). Decisions on its two blockers:

| # | Question | Decision | Work |
| --- | --- | --- | --- |
| K1 | Task 15: SwiftPM's generated `Bundle.module` looks for resources at the app root, which strict code signing rejects | Done by the design agent: `Strings` no longer uses `Bundle.module`; it opens `MuxHaven_MuxHavenMac.bundle` from `Contents/Resources` (signed app) or next to the executable (`swift build`). Checked: localized strings load in both layouts, with nothing at the app root. | Remove the root link from `scripts/build-app.sh` and make the bundle check pass |
| K2 | A repeated identical attention hint is not distinguishable as new | Done by the design agent: `TerminalStatus.attentionSequence` counts hints for the terminal's lifetime (+1 per hint, even with identical text); `TerminalStatusTracker(monitoring:attentionSequence:)` seeds it. Clients store the sequence they have shown. | `TerminalStatusRouter` must seed every new tracker with the previous tracker's `attentionSequence`, so it never goes back |

`swift test` after these changes: 418 tests in 43 suites, no failures.

### Your tasks in round 2

1. **Task 15 completion:** remove the root-link workaround; `scripts/app/test-build-app.sh` must pass with strict `codesign --verify`; do not run `--install`.
2. **Attention sequence continuity:** seed new trackers in `TerminalStatusRouter` (on `start` and on any other reset) with the previous `attentionSequence`; test that a `start` after two hints keeps the sequence at 2 and the next hint makes it 3.
3. **Shell-integration preference:** in `AppDelegate`, load `Preferences` and pass `shellIntegration` into `HostConfiguration` at launch (the Settings switch is the design agent's Task 14; a change applies to new terminals).
4. **Evidence:** if the user has given capture directories in the prompt, derive first-prompt forms, the Codex approval signal and OpenCode findings from them, then update adapters, `HarnessLocator`/launch support and the surfaces report only on that evidence. Without them, skip this item.
5. Full verification and one independent review of everything after the design agent's round-2 commit, then stop.

## 9. Prompt for the executor agent (round 2)

```text
You are the executor agent for MuxHaven, continuing in muxhaven/ on branch feat/ui-shell.
This is Phase 2, round 2: the design agent decided your two blockers.

Read docs/superpowers/handoffs/2026-10-21-phase-2-executor-handoff.md §8 first; §3–§6 still
apply. The design agent's round-2 changes should already be committed on feat/ui-shell; if
`git status` shows changes you did not make, leave them unstaged and mention them in your
summary, and never stage files you did not change.

Do the five items in §8 in order, test-first, one local commit per item. Work without
stopping under the standing authority in §4. Never run Claude Code, Codex or OpenCode
yourself, never run build-app.sh with --install, never edit user configuration, never push or
open a pull request. Talk to the user in Simplified Chinese; write code, comments, commit
messages and documents in English; never claim a check you did not run and read.

When you stop, give the user the summary described in §6.

Capture directories from the user (item 4), if any:
```
