# OpenCode Session Configuration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deliver the approved OpenCode-first workflow with independently selected references to original configuration files for each terminal session.

**Architecture:** Core carries reference metadata; preferences save registered references and the last successful selection. Host validates the source and scopes `OPENCODE_CONFIG` to the owning OpenCode invocation, through both the zsh wrapper and direct launch. Native macOS views manage references and select/display the session's choice; OpenCode owns parsing and merging.

**Tech Stack:** Swift 6, SwiftPM tools 6.2, Foundation, SwiftUI/AppKit, existing zsh integration and Swift Testing; macOS 14 deployment floor. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-10-24-opencode-session-config-design.md` (approved 2026-10-24).

## Global Constraints

- The user explicitly selected references to original files instead of importing copies, and OpenCode's native merge order instead of forcing the selected file to override a project's configuration.
- Use OpenCode's native `OPENCODE_CONFIG` mechanism with the original absolute file path.
- Do not copy, rewrite, normalize, expand secrets or invent a configuration merge implementation.
- Configuration bodies, expanded variables and credentials are never saved in preferences or logs.
- A missing or unreadable selected file produces a useful error in the launch panel with a reselect action. It never silently falls back to default.
- Direct commands that bypass the wrapper remain ordinary shell commands.
- MuxHaven continues to own the loopback monitoring address and per-session port.
- Swift behavioral changes follow test-first implementation.
- Existing readiness repairs remain uncommitted and are preserved. No staging, commits, push or installation is part of this plan.
- Required repository checks are `swift test`, `swift build` and `swift build --product MuxHavenMac`.

## Review Focus

1. Shell startup files, an unavailable hook, or another harness must not redirect/leak the selected OpenCode override (Task 2).
2. A moved source, FIFO, or file deleted after registration must fail visibly without blocking launch validation or falling back (Tasks 2–3).
3. A removed/renamed reference and cancelled concurrent launch must not change a running session or save a failed choice (Tasks 1 and 3).
4. A default choice must preserve inherited OpenCode environment; it must not be confused with a removed selection ID (Tasks 2–3).
5. Native merge order, relative file substitutions, custom server settings and external edits must behave correctly with the installed OpenCode version (Task 5).

## File and responsibility map

| Area | Files |
| --- | --- |
| Reference metadata and persistence | New `Packages/MuxHavenCore/Sources/MuxHavenCore/OpenCodeConfigurationReference.swift`; existing `Preferences.swift`, `LaunchRequest.swift`, `TerminalSession.swift` in that directory |
| Launch ownership and validation | New `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/OpenCodeConfigurationFile.swift`; existing `Terminal/TerminalLaunchSpec.swift`, `Terminal/HostedTerminal.swift`, `LocalTerminalHost.swift`, `ShellIntegration/ZshIntegration.swift` |
| App coordination | New `Apps/MuxHavenMac/AppModel+OpenCodeConfigurations.swift`; existing `AppModel.swift`, `AppModel+Organization.swift` |
| Native UI | New `Apps/MuxHavenMac/Views/OpenCodeConfigurationPicker.swift`, `OpenCodeConfigurationSettings.swift`, `OpenCodeConfigurationFilePicker.swift`; existing `SettingsView.swift`, `LaunchPanel.swift`, `SessionPageView.swift`, `SessionVisuals.swift` |
| Copy | `Apps/MuxHavenMac/Strings.swift`, `Resources/en.lproj/Localizable.strings`, `Resources/zh-Hans.lproj/Localizable.strings` |
| Tests | Core `PreferencesTests.swift`, `LaunchRequestTests.swift`, `TerminalSessionContractTests.swift`; new Host `OpenCodeConfigurationTests.swift`; existing Host `ZshIntegrationTests.swift`, `LaunchPreferencesTests.swift`; new app `Tests/MuxHavenMacTests/OpenCodeConfigurationModelTests.swift` |
| Evidence | Ignored `.superpowers/sdd/2026-10-24-opencode-session-config/` for this plan only; tracked `docs/superpowers/reports/2026-10-24-opencode-session-config-acceptance.md` |

All directory shorthand in the tasks below refers to this map. Keep supporting test fixtures beside their owning suite. Reuse the current feature checkout and inspect the initial diff; do not mix a review of previous readiness repairs with new changes.

### Task 1: Persist reference metadata and carry the launch choice

**Interfaces:**
- Produce `public struct OpenCodeConfigurationReference: Identifiable, Codable, Equatable, Sendable` with `id: UUID`, `name: String`, `path: String`, and `init(id: UUID = UUID(), name: String, path: String)`.
- Add `Preferences.openCodeConfigurations: [OpenCodeConfigurationReference] = []` and `lastOpenCodeConfigurationID: UUID? = nil`, including initializer parameters and backward-compatible coding.
- Add optional `openCodeConfiguration: OpenCodeConfigurationReference? = nil` to `LaunchRequest`, `ValidatedLaunch`, `TerminalLaunchSpec`, and `TerminalSession`, including their relevant initializers. Request validation retains it only when launching `.opencode`; other harnesses receive nil.
- TerminalSession metadata is a value snapshot, not a live lookup into preferences. Keep the existing lastLaunch prompt-exclusion contract intact.

- [x] Write RED cases in the existing Core suites: `legacyPreferencesDefaultConfigurationReferences` asserts decoding `{}` yields an empty list/nil; `configurationReferencesRoundTripWithoutContents` asserts two references and last ID survive encoding and that no configuration-body field is encoded; `configurationOnlyAppliesToOpenCode` parameterizes all harness kinds; `sessionRetainsConfigurationSnapshot` asserts changing the source metadata value leaves the session snapshot unchanged; `legacySessionDecodesWithoutConfiguration` asserts older catalogue JSON decodes nil.

  Assertion contracts (each named test owns its own disposable fixtures):
  ```swift
  // legacyPreferencesDefaultConfigurationReferences
  let old = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
  #expect(old.openCodeConfigurations.isEmpty && old.lastOpenCodeConfigurationID == nil)
  // configurationReferencesRoundTripWithoutContents: reference files contain a synthetic sentinel.
  #expect(decoded.openCodeConfigurations == [referenceA, referenceB])
  #expect(decoded.lastOpenCodeConfigurationID == referenceB.id)
  #expect(!String(decoding: encodedPreferences, as: UTF8.self).contains(syntheticBodySentinel))
  // configurationOnlyAppliesToOpenCode: same reference supplied for every HarnessKind.
  #expect(validated.openCodeConfiguration == (kind == .opencode ? referenceA : nil))
  // sessionRetainsConfigurationSnapshot; legacySessionDecodesWithoutConfiguration
  #expect(session.openCodeConfiguration?.name == originalName)
  #expect(legacySession.openCodeConfiguration == nil)
  ```
- [x] Run `swift test --filter 'PreferencesTests|LaunchRequestTests|TerminalSessionContractTests'`; inspect failures for the missing new interfaces/behavior.
- [x] Implement the declared Core interfaces, preference coding and the Host spec field. Preserve reference IDs and field values through persistence; do not probe files in Core. Decode absent new keys with defaults.
- [x] Rerun the focused suites to GREEN. Inspect the diff for accidental firstPrompt persistence and unrelated schema changes.

### Task 2: Validate and isolate OpenCode file references in the Host

**Interfaces:**
- Consume `TerminalLaunchSpec.openCodeConfiguration` and publish its value as `TerminalSession.openCodeConfiguration` in HostedTerminal initialization.
- Produce internal `enum OpenCodeConfigurationFile` with `static func validate(path: String) throws` in the new Host file. Require an absolute, NUL-free path referring to a readable regular file. Use nonblocking descriptor-based inspection so special files cannot stall validation; follow ordinary symlinks to readable regular files. Close descriptors without reading or logging the body.
- Add `TerminalHostError.openCodeConfigurationUnavailable` for selected-file validation failure. Validate before allocating a terminal and again after any executable lookup suspension, directly before spawn preparation.
- Use the terminal-local carrier `MUXHAVEN_OPENCODE_CONFIG` only when `spec.openCodeConfiguration != nil`. Strip an inherited carrier before populating the terminal environment. Do not set the app process environment.
- In generated `opencode` functions, use a function-local exported `OPENCODE_CONFIG` from that carrier, verify `-f`/`-r` before every invocation, and print a fixed diagnostic plus return nonzero when the source is unavailable. Perform this before all fallback branches, so a missing hook does not lose the selection. Do not inject it into Claude, Codex or the surrounding interactive shell's `OPENCODE_CONFIG`.
- On the direct `.opencode` launch branch, set `OPENCODE_CONFIG` only in that child environment. With no selection, preserve inherited `OPENCODE_CONFIG`, `OPENCODE_CONFIG_CONTENT` and `OPENCODE_CONFIG_DIR`. CLI loopback/port arguments remain unchanged.

- [x] Write Host RED cases: `invalidSourcesDoNotCreateTerminal` covers missing path, directory, FIFO and unreadable regular file; `selectedPathIsPassedWithoutCopying` uses spaces, apostrophes and non-ASCII characters; `selectionSurvivesUserRCAndMissingHook` observes actual child environment using the ZshIntegrationTests executable fakes; `otherHarnessesAndParentKeepOriginalEnvironment` asserts the selected override only reaches OpenCode; `defaultChoicePreservesInheritedConfiguration` asserts no selection preserves all three native variables; `typedRestartRereadsOriginalSource` modifies a disposable source between two wrapper calls; `parallelTerminalsKeepDifferentReferences` asserts two Host terminals receive independent paths and snapshots. Use gates/markers rather than timing sleeps for child coordination.

  Assertion contracts for collected fake-executable observations:
  ```swift
  // invalidSourcesDoNotCreateTerminal: each failure is .openCodeConfigurationUnavailable.
  #expect(await host.sessions().isEmpty)
  // selectedPathIsPassedWithoutCopying; selectionSurvivesUserRCAndMissingHook
  #expect(openCodeEnvironment["OPENCODE_CONFIG"] == referenceA.path)
  #expect(originalFileBytes == sourceBytesAfterLaunch)
  // otherHarnessesAndParentKeepOriginalEnvironment: user RC sets the native variable.
  #expect(parentEnvironment["OPENCODE_CONFIG"] == inheritedPath)
  #expect(claudeEnvironment["OPENCODE_CONFIG"] == inheritedPath)
  #expect(codexEnvironment["OPENCODE_CONFIG"] == inheritedPath)
  // defaultChoicePreservesInheritedConfiguration: assert each native variable individually.
  #expect(defaultEnvironment["OPENCODE_CONFIG"] == inheritedPath)
  #expect(defaultEnvironment["OPENCODE_CONFIG_CONTENT"] == inheritedContent)
  #expect(defaultEnvironment["OPENCODE_CONFIG_DIR"] == inheritedDirectory)
  // typedRestartRereadsOriginalSource: fakes read only the disposable file's sentinel.
  #expect(firstObservedSentinel == "before" && secondObservedSentinel == "after")
  // parallelTerminalsKeepDifferentReferences
  #expect(environmentA["OPENCODE_CONFIG"] == referenceA.path)
  #expect(environmentB["OPENCODE_CONFIG"] == referenceB.path)
  #expect(sessionA.openCodeConfiguration == referenceA)
  #expect(sessionB.openCodeConfiguration == referenceB)
  ```
- [x] Run `swift test --filter 'OpenCodeConfigurationTests|ZshIntegrationTests|LaunchPreferencesTests'` and inspect RED evidence.
- [x] Implement the Host interfaces and wrapper scoping above. Extend the existing private ZshIntegrationTests fixture to accept a selected reference without replacing its actual shell/ingress observations. Keep selected configuration active even in wrapper fallback/subshell execution; retain existing status-protocol limitations for those branches.
- [x] Rerun the same suites to GREEN; retain the existing cancellation/startup and hook-unavailable tests. Verify no referenced config bytes were modified or copied into runtime files.

### Task 3: Coordinate saved references, launch errors and session snapshots

**Files:** New app model extension; existing AppModel+Organization; new app test suite and existing LaunchCancellationTests.

**Interfaces:**
- Add `LaunchPanelContext.openCodeConfiguration: OpenCodeConfigurationReference? = nil`.
- Produce `AppModel.registerOpenCodeConfiguration(name: String, file: URL) throws -> OpenCodeConfigurationReference`, `renameOpenCodeConfiguration(id: UUID, name: String) throws`, `reselectOpenCodeConfiguration(id: UUID, file: URL) throws`, `removeOpenCodeConfiguration(id: UUID)`, and `showOpenCodeLaunchPanel(from session: TerminalSession)`.
- Produce `AppModel.commitOpenCodeConfigurationPreferences(_ proposed: Preferences) throws` in AppModel.swift, where the private store is accessible: save first, then publish the proposed preferences. Use the existing atomic PreferencesStore.save; explicitly allow store-less synthetic/demo models without claiming disk persistence. Never use the silent best-effort `updatePreferences` path for configuration-list edits.
- Registration/reselection standardizes the file URL without resolving away its symlink path, checks a nonempty display name and absolute file URL, and stores only metadata through the new commit method. New IDs are UUIDs; reselection preserves ID and name. Duplicate paths may have different named entries. The Host remains authoritative for file access at launch. Change `removeOpenCodeConfiguration(id: UUID)` to throwing so failed removals are visible too; all list-edit UI catches these errors and retains the previous list.
- `showLaunchPanel` prefills the last successfully selected live reference; a stale last ID prefills default. A launch-panel selection removed after the panel opened remains visibly unavailable until reselected or explicitly changed to default; it is never silently replaced with default at submission.
- After successful create/adoption only, persist the chosen ID (or nil for OpenCode default) through the commit method. Failed/cancelled creates preserve the previous last ID. If saving this last choice fails after a successful launch, keep the live terminal, retain the last committed selection and show a nonfatal save error. A cancelled late result retains existing termination ownership behavior.
- Removing a saved entry clears its matching last ID; it does not edit Host session snapshots. `showOpenCodeLaunchPanel` uses the source session's working directory and metadata, including snapshots whose saved entry was removed, so a user can explicitly register/reselect or choose default before launching.
- Map `.openCodeConfigurationUnavailable` to localized actionable text and a visible reselect control. Do not expose raw filesystem errors or config contents.

- [x] Write RED app-model tests: `registerRenameReselectRemoveReferences` asserts ID stability and only metadata persistence; `removedReferenceDoesNotAlterRunningSnapshot` asserts Host session metadata stays intact; `removedPanelChoiceRequiresExplicitResolution` asserts no host.create until the user resolves it; `lastChoiceUpdatesOnlyAfterSuccessfulAdoption` covers success/default/failure/cancellation/replacement panel; `newConfiguredSessionPreservesOriginalProcess` asserts the original session stays live and the new panel has its directory/reference. Reuse a synthetic TerminalHost, never a real provider.

  Assertion contracts:
  ```swift
  // registerRenameReselectRemoveReferences: inspect preferences after each operation.
  #expect(reselected.id == registered.id && reselected.path == replacementURL.path)
  #expect(model.preferences.lastOpenCodeConfigurationID == nil) // matching entry removed
  // removedReferenceDoesNotAlterRunningSnapshot
  #expect(runningSession.openCodeConfiguration == launchSnapshot)
  // removedPanelChoiceRequiresExplicitResolution
  #expect(problem != nil && model.launchPanel != nil)
  #expect(await syntheticHost.sessions().isEmpty)
  // lastChoiceUpdatesOnlyAfterSuccessfulAdoption
  #expect(afterSuccessfulSelectedLaunch.lastOpenCodeConfigurationID == selected.id)
  #expect(afterSuccessfulDefaultLaunch.lastOpenCodeConfigurationID == nil)
  #expect(afterFailedOrCancelledLaunch.lastOpenCodeConfigurationID == previousID)
  // newConfiguredSessionPreservesOriginalProcess
  #expect(sourceSession.process.isLive)
  #expect(model.launchPanel?.directory == sourceSession.workingDirectory)
  #expect(model.launchPanel?.openCodeConfiguration == sourceSession.openCodeConfiguration)
  ```
- [x] Run `swift test --filter 'OpenCodeConfigurationModelTests|LaunchCancellationTests'`; inspect RED evidence.
- [x] Implement the declared model methods and pass the reference from request validation into `TerminalLaunchSpec`. Keep initializers backward compatible, sanitize display labels with the existing presentation conventions, and preserve prior cancellation guards.
- [x] Rerun those tests to GREEN and existing PreferencesTests to catch serialization drift.
- [x] Add `committedConfigurationListSurvivesNewModelInstance` using a real PreferencesStore in an owned temporary directory; assert all reference IDs/names/paths and last ID reload. Add `configurationSaveFailureKeepsPreviousList` by making the test preferences destination unusable after initial save; assert the mutation throws, the published list/last ID stay unchanged, and the UI receives an error. Add `lastChoiceSaveFailureDoesNotEndCreatedTerminal`; assert the new session remains live and the previous last ID remains committed. Run the focused model tests RED→GREEN around the commit-method change.

### Task 4: Add native configuration management and per-session selection

**Interfaces:**
- Produce `@MainActor enum OpenCodeConfigurationFilePicker` with `static func chooseFile(startingAt: URL?) async -> URL?` using NSOpenPanel for a single existing JSON/JSONC file, preserving FolderPicker's sheet behavior.
- Produce `OpenCodeConfigurationPicker: View` initialized with `model: AppModel` and `selection: Binding<OpenCodeConfigurationReference?>`; entries are default, saved references and a visible unavailable snapshot when needed. Add opens the same registration/name flow as Settings. Cancellation leaves the previous selection unchanged.
- Produce `OpenCodeConfigurationSettings: View` initialized with `model: AppModel`; add, rename, reselect, remove and Reveal in Finder call the model/native URL APIs. UI uses draft name state; avoid asking for names via a separate global modal subsystem.
- Settings embeds that section. LaunchPanel owns the selection and includes it in LaunchRequest only for OpenCode; start/cancel task ownership and launching-disabled form behavior remain intact.
- SessionPageView presents its Host snapshot name, with the original location available in help/details; default has a localized label. SessionActions in SessionVisuals adds “New session with configuration…” calling the model method, without terminating the source session.
- Add matched English/Chinese strings for list controls, default choice, native-merge explanation, next-launch behavior, unavailable/reselect errors and the session action.

- [x] Extend app-model tests with `cancelledRegistrationLeavesSelectionUnchanged` and `changingHarnessDropsOpenCodeLaunchOverride`; run to RED before corresponding coordination changes.

  ```swift
  #expect(selectionAfterPickerCancellation == selectionBeforePicker)
  #expect(requestAfterSelectingAnotherHarness.openCodeConfiguration == nil)
  ```
- [x] Implement the native picker, settings section, launch selection and session label/actions. Follow the current SwiftUI/AppKit structures; do not introduce web-style chrome or change terminal rendering.
- [x] Run focused app-model tests, `swift build --product MuxHavenMac`, then verify both localization files contain the added keys.
- [ ] Run a separately identified native review bundle against disposable preferences and synthetic sessions. Observe add/rename/remove/reselect, picker cancellation, selected label/location, new-session action, missing-file error and two different session labels. Check usable light/dark layout and keyboard Start/Cancel without changing user preferences or replacing the installed app. Save only relevant UI evidence in this plan's evidence directory.

### Task 5: Verify installed OpenCode behavior and the integrated release candidate

**Deliverable:** `docs/superpowers/reports/2026-10-24-opencode-session-config-acceptance.md` with installed-version identity, case results, remaining failures and native/runtime evidence references. Update README and the preview checklist to match the observed result.

- [x] Use the existing local binary and an explicit disposable project outside Git to confirm its displayed/version identity and available native config-inspection mechanism. No upgrade, account change or arbitrary preexisting configuration inspection. Keep any raw provider data private outside the repository; expose only allowlisted harmless settings and result assertions.
- [x] With disposable custom JSON/JSONC files, verify actual native merge behavior: selected `model` loses to a project's `model`; a harmless non-conflicting selected field survives. Verify a relative `{file:...}` substitution resolves beside the original source. Store no expanded contents in committed evidence. If the installed version differs from documented behavior, record the exact mismatch and adjust support scope before claiming success.
- [ ] Through the actual app, run two OpenCode sessions selecting different files; observe effective differences and normal TUI input/render/resize/exit. Modify one source and relaunch in that terminal; verify the change, continued operation of the other session, and default choice behavior. Test both integrated zsh and direct-launch paths.
- [x] Verify list durability with an owned disposable helper process: save list metadata using PreferencesStore, acknowledge save completion to the parent, forcibly terminate only that owned process, then reload in a new process and compare metadata/last ID. Store helper source under this plan's ignored evidence directory. Also perform an ordinary review-app quit/relaunch, observe the restored picker entries, and launch a new TUI using a restored reference. Do not kill a user's application or count this as previous-TUI restoration. A save still in flight may retain the previous complete list; no power-loss/corruption guarantee is claimed.
- [x] Supply disposable custom server settings and inspect only the owned loopback endpoint/arguments. Confirm the app's per-session port and loopback host still win; if not, implement a narrowly scoped visible unsupported-launch refusal with a failing regression first. Do not broaden network exposure or rewrite the selected file.
- [ ] Reproduce/retest the previously recorded startup-monitoring problem. Capture the first owned connection result. Observe working/completion and available permission/reply/error/cancel scenarios using throwaway work. Missing natural scenarios stay explicitly unverified; do not fabricate adapter events or use absence as success. A reproduced defect gets a minimal RED→GREEN repair in its existing adapter/monitor with the report naming the change; a protocol redesign requires a design amendment.
- [x] Run `swift test`, `swift build`, `swift build --product MuxHavenMac`, `bash scripts/app/test-build-app.sh` and `git diff --check`; inspect all results. Required checks must pass after the final code change. Preserve exact counts and do not turn historical tests into current pass claims.
- [x] Update README/checklist with the actual supported OpenCode version, configuration workflow, native merge behavior and remaining limitations. Link the report, then perform the execution method's final review gate and address findings. Leave all changes uncommitted; no installed app replacement.

## Self-review and handoff

The five Review Focus cases map to explicit tests/runtime cases above. Every spec workflow has an owner: reference management and persistence (1/3/4), original-file scoped loading (2), session isolation and next-launch behavior (2/3/5), native merge and monitoring transport (5), source errors (2/3/4), and UI/runtime evidence (4/5).

Preference migration and catalogue snapshots use optional defaults; last-selected metadata is separate from HarnessStartup's prompt-excluding persistence. The plan adds no JSONC parser or content store. Unknown installed-version semantics are tested rather than assumed.

Recommended execution: Native, in the current session, followed by one independent final reviewer. These five tasks depend closely on the same launch/reference interfaces, so sequential ownership avoids overlapping edits in the already modified launch files. The user authorized implementation. Native execution completed; implementation and bounded local verification are recorded in the acceptance report. Authenticated provider scenarios and dark-appearance acceptance remain open.

Execution note: the remaining unchecked manual steps have bounded complementary evidence in the [acceptance report](../reports/2026-10-24-opencode-session-config-acceptance.md): native demo flow plus actual Host TUI probes. Dark appearance and authenticated model/tool scenarios are not accepted.
