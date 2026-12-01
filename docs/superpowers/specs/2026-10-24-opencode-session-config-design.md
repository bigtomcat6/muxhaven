# OpenCode-first preview and per-session configuration references

Date: 2026-10-24, Australia/Sydney. Status: approved by the user on 2026-10-24; implemented and locally verified. See the acceptance report for remaining evidence boundaries.

## Intent and decisions

The first release should prioritize a dependable OpenCode workflow. A user can register existing configuration files and select a different configuration for each independent terminal session (the user's “window”). The user explicitly selected references to original files instead of importing copies, and OpenCode's native merge order instead of forcing the selected file to override a project's configuration.

“Fully adapted” means the supported OpenCode version can be launched, used interactively, monitored and ended through MuxHaven, with independent configuration choices working in parallel. It is a verified release target, not a claim that every past/future OpenCode version, plugin or event schema is supported. Previously recorded platform limitations remain accurately described; the user does not require all of them to block this first release.

## User workflow

1. Settings gains an OpenCode configuration list. Add opens a native file picker for an existing `opencode.json` or `opencode.jsonc`; the user supplies a display name. Rename and Remove affect only the saved reference. The list displays the original file location and offers Reveal in Finder. No built-in configuration editor is needed for this release.
2. The new-session panel shows an OpenCode configuration picker when OpenCode is selected: “OpenCode default” and saved references, plus an Add action using the same registration flow.
3. Creating a session records that session's selected reference. Two sessions may select different references even in the same project. Session presentation shows the configuration name and location; it describes the selected configuration source, not a promise that every selected value wins the merge.
4. Each launch uses the current file at the referenced path. Changing a file externally affects the next OpenCode launch. Removing a saved reference or changing its display name does not change an already running process.
5. Changing the selection for running work is offered as “New session with configuration…” prefilled with the current working directory. It does not terminate or restart existing work automatically. Hot reload is outside this release's promise.
6. A missing or unreadable selected file produces a useful error in the launch panel with a reselect action. It never silently falls back to default. Relative paths are normalized at registration; moving the source requires reselecting it.

The configuration choice is attached to a Host-created terminal session, not to a workspace group or the app-wide window route. Moving a session between groups does not change its configuration. Independent native macOS window management is not added by this feature.

## Configuration semantics

Use OpenCode's native `OPENCODE_CONFIG` mechanism with the original absolute file path. Preserve the original bytes, file location, variable substitution and relative-reference semantics by letting OpenCode load the file directly. Do not copy, rewrite, normalize, expand secrets or invent a configuration merge implementation.

Official documentation describes this ordering: global configuration, selected custom configuration, then project configuration; later sources can override matching keys while retaining other settings. Other upstream sources and managed policies retain their native precedence. The selected file is therefore an additional configuration source. “OpenCode default” adds no MuxHaven override and preserves the inherited OpenCode environment.

Store only reference metadata in MuxHaven preferences: stable UUID, display name and absolute path, plus the last successfully selected reference ID. Configuration bodies, expanded variables and credentials are never saved in preferences or logs. A session retains a launch-time metadata snapshot for display even if its saved entry is later removed. Existing preference files decode with an empty list and no selected reference.

### Persistence and restart behavior (clarified with the user)

Settings is the persistent configuration-reference list, populated before creating any TUI. Each add, rename, reselect and remove saves immediately in the real application's Application Support preferences, not its temporary runtime directory or only at quit. Use the existing atomic preference-file replacement mechanism. Only publish a successful list edit after saving the proposed preferences succeeds; on failure, retain the previous list and show an actionable save error. The current AppModel's silent best-effort `updatePreferences` path is insufficient for these operations.

After an ordinary app restart, an app crash followed by relaunch, or a normal macOS restart, successfully committed references and the committed last-selection ID are loaded from disk. If the app dies during a list edit before success was confirmed, the last complete saved list is authoritative; an in-flight edit is not promised. Atomic replacement protects against partially written JSON, not arbitrary storage corruption or sudden power-loss durability. A moved, deleted or inaccessible source does not delete its saved list entry; it remains visible as unavailable and can be reselected.

Configuration loading works after restart by passing the restored selection's original path to each newly created OpenCode process again. Process environment variables are not themselves persistent storage. Keep native merge order, so a loaded file's settings can still be overridden by project or higher-priority sources. Source readability, valid configuration and any referenced environment/file dependencies must still hold.

This restores the saved configuration list and last choice, not running TUI processes or every previous terminal window. The in-process Host currently has no cross-restart session reattachment. Automatic recreation of previous terminals and resumption of OpenCode conversations would be separate requirements.

The Host receives an explicit optional OpenCode configuration reference in the launch request. It validates the referenced regular file's accessibility immediately before launch and passes the path to that terminal's OpenCode invocation. The configuration variable must be scoped to OpenCode invocations in the owning terminal; it must not mutate the application's global process environment or leak into another terminal. Cover both the integrated zsh path and the direct harness launch path. OpenCode started later through the supported wrapper in that terminal uses the same selected reference and rereads the file. Direct commands that bypass the wrapper remain ordinary shell commands.

If a source changes after validation or contains invalid configuration, OpenCode's native diagnostic remains visible in the terminal. Do not report that startup succeeded solely because file validation passed. The app checks readability without parsing or reserializing JSONC; native OpenCode remains authoritative for configuration validity.

MuxHaven continues to own the loopback monitoring address and per-session port. A selected configuration must not break isolation by redirecting the monitoring transport. Conflicting upstream configuration must either retain the validated local launch arguments or produce a visible unsupported-launch error, based on installed-version verification.

## OpenCode adaptation and verification

Confirm the installed OpenCode version and native custom-file behavior before promising compatibility. Use controlled test files with no real credentials or unrelated project access.

- Start from the new-session panel and the supported zsh wrapper; render and interact with the TUI normally, then exit and relaunch.
- Run two simultaneous sessions with different original configuration files and observably different harmless settings. Verify the actual effective settings without dumping secret-bearing configuration. One session's selection must not affect the other.
- In a disposable project, confirm a project setting overrides the selected custom file, while a non-conflicting setting from the custom file survives.
- Change the original custom file between launches and confirm the next launch uses it; existing work stays alive.
- Cover paths with spaces/non-ASCII, default choice, deleted/unreadable files, removal of a registered reference, preference migration and cancellation during launch.
- Verify committed list edits survive a new application/model instance and abrupt termination of an owned test process; verify a failed save leaves the old list and a visible error. After relaunch, create a new TUI from the restored reference and confirm its custom configuration is loaded again. Do not claim old TUI processes were restored.
- Verify working, completion, failure/cancellation and permission request/reply for the installed version where those scenarios are available. Preserve explicit unsupported states instead of inferring success from missing output.
- Keep the existing completion identity regression and monitor startup-window checks. Revalidate the earlier real startup failure. Do not label all historical acceptance failures passed merely because the configuration feature works.

Swift behavioral changes follow test-first implementation. Required repository checks are `swift test`, `swift build` and `swift build --product MuxHavenMac`. Native UI evidence verifies the picker and per-session label. Real OpenCode evidence verifies configuration loading and the normal workflow; synthetic fixtures alone cannot establish it.

## Alternatives considered

- Import configuration copies into an app-owned library: reproducible content, but external edits would not be picked up. Rejected by the user's explicit preference.
- Reference original files with native merging: selected by the user; preserves OpenCode behavior and original relative paths.
- Force selected content above project settings: more predictable profile dominance but changes native precedence and requires additional content handling. Rejected by the user's explicit preference.

## Scope and delivery

Existing readiness repairs remain uncommitted and are preserved. This design does not remove Claude/Codex support. It does not add a background Host, remote clients, a configuration editor, credential management or a new OpenCode fork. The release acceptance conclusion will name the tested OpenCode version and any remaining limitations.

After review of this design, write the implementation plan around configuration-reference persistence, Host invocation isolation, native UI and installed-version verification. The plan must resolve implementation signatures and test ownership before product code changes.

## Sources

- [OpenCode configuration locations and precedence](https://opencode.ai/docs/config/#precedence-order)
- [OpenCode custom configuration path](https://opencode.ai/docs/config/#custom-path)
- [OpenCode file substitutions](https://opencode.ai/docs/config/#files)

Documentation was checked on 2026-10-24. Public documentation is a design source; installed-version behavior still needs runtime verification.
