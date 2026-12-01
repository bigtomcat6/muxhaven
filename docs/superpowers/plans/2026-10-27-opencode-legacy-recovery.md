# OpenCode Legacy Recovery Implementation Plan

> **For agentic workers:** Use test-driven implementation in this session, followed by a fresh whole-change review.

**Goal:** Safely repair saved child-conversation recovery targets and localize precise failures.

**Architecture:** Extend existing native history validation with bounded read-only
ancestry lookup. A form model offers the verified root for explicit confirmation,
then uses the unchanged recover RPC.

**Tech Stack:** Swift 6, Foundation, SQLite, SwiftUI, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-10-27-opencode-legacy-recovery-design.md`

## Global Constraints

- Preserve the running Host and all existing terminals.
- No Host RPC, PTY ownership, installation or global configuration changes.
- Read identity metadata only; English identifiers and bilingual UI strings.
- No OpenCode process or login shell during GUI review; ancestry: 32 identities / 2 seconds.
- Use synthetic fixtures; no live account/provider launch in verification.

## Review Focus

- Root omitted by the native list's default limit must remain recoverable.
- Saved HOME/XDG and inherited OPENCODE_DB paths must be honored; missing databases must not be created.
- Broken, cyclic or cross-project/directory ancestry must not choose a replacement.
- Cancelling or changing a proposal must never start a terminal or rewrite a record.
- Old Host errors and unknown failures must have useful localized UI text.

### Task 1: Native identity resolution

**Files:** Core/OpenCodeResumeContext.swift; Host/Harness/OpenCodeRecovery.swift;
new Host/Harness/OpenCodeRecoveryMetadata.swift; Host/Persistence/PersistentTerminalHost+Recovery.swift;
new Host tests/OpenCodeLegacyRecoveryTests.swift.

**Interfaces:** `OpenCodeRecovery.resolve(_:configuration:) async throws -> OpenCodeResumeContext`;
`PersistentTerminalHost.resolveNativeRecovery(_:_:) async throws -> OpenCodeResumeContext`.

- [x] Write synthetic forbidden-command/SQLite regressions for the review-focus conditions.
- [x] Run `swift test --filter OpenCodeLegacyRecoveryTests`; observe missing resolver/behavior failure.
- [x] Implement shared failure categories, native release path resolution, bounded read-only ancestry and cancellation.
- [x] Run new tests plus OpenCodeRecoveryTests and existing binding tests; expect zero failures.

### Task 2: Confirmation and localization

**Files:** new Apps/MuxHavenMac/RecoveryFormModel.swift; Views/RecoveryForm.swift;
Strings.swift and both Localizable.strings; new Mac tests/RecoveryFormModelTests.swift;
release native source inventory and resource-check probe as needed.

**Interfaces:** form model owns proposal, busy/error state, resolution and confirmed submission;
`Strings.openCodeRecoveryIssue(_:)` resolves shared categories through existing resources.

- [x] Write model tests for no automatic launch, cancel, revalidation, changed ancestry, root/new/shell paths and localized failures.
- [x] Observe RED, implement the form/model and bilingual messages, then observe GREEN.
- [x] Update native source inventory and the owner Strings resource probe.

### Task 3: Verification and evidence

- [x] Run full Swift serial tests and both builds; record initial failures, baseline timing investigations, corrected regressions and the final complete Release pass in the verification report.
- [x] Exercise the production form through model tests and an isolated simulated native UI.
- [x] Run native source inventory and `bash scripts/app/test-build-app.sh`; obey running-bundle refusal.
- [x] Review the complete change, fix material findings with RED/GREEN regressions, and record limits.
- [x] Run `git diff --check`; preserve unrelated reports and the live Host.

## Review decisions and evidence

- Initial native/API and model tests failed before implementation; the existing
  localization test failed for all 17 missing Chinese entries. A non-directory
  regression then reproduced the wrong native-start error and was corrected.
- Independent review found that native CLI metadata listing can initialize or
  migrate provider storage. A forbidden-command fixture reproduced that defect.
  The final preflight executes no provider or shell; it queries identity-only
  SQLite metadata directly using the verified release path contract.
- The executable-discovery regression reproduced the generic old error. Both
  missing tools and failed shell initialization now have localized categories.
- The first default full-suite run overloaded concurrent PTY/timing fixtures and
  crashed. The release runbook requires `--no-parallel`; final verification uses it.
- The sandboxed release-tool test run could not inspect its own process groups;
  rerun with normal process access, without changing release code.
- No live app/Host was operated; the original running Host retained its start time. An isolated synthetic native form passed actual confirm/cancel and Chinese-error interaction checks.
- Final: the unchanged catalogue-timing regression failed once in the full serial
  suite and passed alone; no timing threshold or unrelated terminal code was changed.
- Final: native resource-layout compatibility and the missing-ancestor wording were
  verified by actual packaged Strings probes in both languages.
