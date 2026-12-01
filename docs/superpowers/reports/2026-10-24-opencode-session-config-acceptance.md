# OpenCode session configuration implementation and acceptance

Date: 2026-10-24, Australia/Sydney.

**Implemented and locally verified.** The saved configuration-reference list, per-session choice, native original-file loading and restart persistence are implemented. This is a local/ad-hoc build, not an installed/notarized release or an unrestricted OpenCode compatibility claim.

## Delivered behavior

- Settings manages named references to existing JSON/JSONC files, with rename, reselect, Reveal in Finder and remove actions. Only metadata is persisted; original contents are not copied or expanded by MuxHaven.
- New OpenCode sessions choose default or a saved reference. Host-created terminals retain independent launch-time metadata snapshots and the session view displays the choice. Group moves do not affect it.
- Selected paths scope `OPENCODE_CONFIG` to OpenCode invocations, including the integrated zsh wrapper, its unavailable-hook fallback, existing user functions and the direct startup path. Default preserves inherited native configuration behavior. Existing user functions retain their bodies and existing monitoring limitations; arbitrary user-function overrides of native environment settings are not neutralized.
- The Host checks that selected sources are readable regular files without reading their contents; FIFOs cannot block validation. A missing/inaccessible source refuses startup with an actionable message. Unknown picker IDs preserve the unavailable selection until explicitly resolved or changed to default.
- List edits commit before publishing, with visible failures. A successful launch whose last-choice save fails stays alive. Renames do not invalidate an older session's usable source, and concurrent removal during creation does not write a dangling remembered ID back to disk.
- The list and last committed choice restore after relaunch. An interrupted in-flight edit is not promised; active TUI/process/conversation recovery and hot reload are outside this feature.

## Automated verification

Local evidence belongs to `.superpowers/sdd/2026-10-24-opencode-session-config/`, scoped to the [plan](../plans/2026-10-24-opencode-session-config.md) and [approved design](../specs/2026-10-24-opencode-session-config-design.md).

| Check | Observed result |
| --- | --- |
| Core RED → GREEN | New metadata/request/session interfaces initially absent; 31 tests / 5 suites passed after implementation, including old preference/session decoding |
| Host RED → GREEN | Missing file validator/error initially failed compilation; actual zsh selected-path isolation, reread and missing-hook cases passed |
| Model RED → GREEN | New coordinator methods initially absent; combined 40 tests / 5 suites passed after transactional persistence implementation |
| First model fixture issue | Directory mode 0500 made the strict store refuse reads as well as writes. Restored its required 0700 before checking unchanged stored values; no production check weakened |
| Pre-review full suite | 503 tests / 55 suites PASS |
| Review regressions | Existing-function bypass failed with 1 issue; rename failed with 2; concurrent removal failed with 2; picker-resolution interface was absent. All corrected in one fix pass |
| Review-focused GREEN | 42 tests / 4 suites PASS, including selected/default/failure/cancellation last-choice behavior |
| Final full suite | **509 tests / 55 suites PASS**, 110.576 seconds |
| Builds | `swift build` and `swift build --product MuxHavenMac` PASS after the final source changes |
| Release bundle | Existing strict `scripts/app/test-build-app.sh` PASS: original/relocated signatures and resources, both localizations, icon/metadata, bundled hook isolation, short PATH and safe refusals; no installation |
| Abrupt process termination | A disposable helper using the real PreferencesStore acknowledged successful commit, was killed by its owning parent, then a new process restored the reference and last choice. No user application was killed |

The helper proves recovery after an application-process crash following a completed save. It does not simulate kernel/storage failure or sudden power loss. The existing store uses atomic file replacement; arbitrary preference corruption and unsafe store locations can still prevent normal loading. Save failures are visible for configuration edits.

## Native macOS observations

The independently identified review apps used DemoTerminalHost. Observed in the native UI:

1. Add → enter a name → choose the original JSONC file → Save: entry appeared immediately.
2. New session → OpenCode → configuration picker: the saved entry was selectable beside the default option.
3. Start: the simulated session displayed the selected configuration name, with the original path available as help.
4. Ordinary quit/relaunch: the saved entry and last selected configuration appeared in the next launch panel.
5. Final source build: rename updated the name; reselect changed the path while retaining the name; removing the reference removed its row and preserved the original file; cancelling a new registration left the list unchanged.

Evidence: `session-label-ax.txt`, `session-label.png`, `restart-picker-ax.txt`, `restart-picker.png`, `final-settings-ax.txt`, `final-settings.png` and `remove-cancel-ax.txt`. These observations cover native flow and display, not model execution. The session-label/restart captures precede the review fix pass; the final settings captures use the final debug source build.

The first review fixture attempted a TMPDIR override, but Foundation used the OS temporary directory. Seeded entries at the requested location were consequently not loaded. The successful native tests then created the demo-only preferences through UI at its actual OS temporary location, which had no preferences file before the run. Production Application Support preferences and the installed app were not changed. All review instances exited through their normal quit confirmation, ending only simulated sessions. Light appearance was inspected; dark appearance was not separately accepted in this run.

## Real OpenCode 1.19.3 observations

The installed binary reported **1.19.3**. Tests used disposable projects, original files and a fixed allowlisted environment with isolated HOME/XDG locations and no inherited credentials.

- Native `debug config` loaded JSONC, resolved a relative file substitution beside the original configuration, and retained a harmless custom field.
- Two concurrent native processes resolved different selected sources independently.
- A disposable project's setting overrode the same selected-file setting, while the non-conflicting custom setting survived.
- Editing the referenced file between invocations changed the next native resolution.
- A temporary helper linked against the actual built Host launched **two real TUI processes concurrently**, one through integrated zsh and one through direct startup. Both stayed live, generated Host presentation, matched their own configuration snapshot, connected their loopback monitoring stream and accepted resize. The helper terminated/shut down its owned terminals afterward.
- The selected sources included a conflicting server-port setting. Both monitors connected using their Host-selected launch endpoint, verifying the tested native CLI precedence for the monitoring port. No public listening address was requested.

The live helper initially failed to link because a glob included obsolete objects left in the incremental build directory. Rebuilding its link command from SwiftPM's actual Objects.LinkFileList resolved this; no production source changed for the helper.

Evidence: `native-config-checks.json`, `live-host-result.log`, `crash-recovery-result.txt` and the disposable helper sources. SwiftTerm logged unknown optional OSC codes during the real TUI probe. Presentation, process liveness, resize and stream connection were observed, but this does not establish support for those optional extensions.

No authenticated model prompt, real tool permission decision, completion notification or provider error/cancellation was exercised in this isolated run. The real TUI probes used the actual Host outside the native review app; native interaction evidence used the demo Host. These are complementary checks, not a claim of a complete real-provider GUI acceptance run. Earlier monitoring failures have a successful fresh startup observation here, not a confirmed historical root-cause diagnosis.

## Review and repository state

One independent read-only reviewer found four Important issues, all reproduced with regressions and fixed: existing user-function configuration bypass, rename invalidation, concurrent removal restoring a dangling last ID, and unavailable picker IDs becoming default. The two minor spec gaps (default label and unavailable annotations) were also implemented. No Critical findings; no second review is claimed. The reviewer inspected pre-fix logs rather than rerunning tests; the executor ran the final full suite after fixes.

The reviewer excluded prior readiness changes, private raw captures, installed-provider semantics (owned by runtime checks above), arbitrary source replacement after validation, hot reload and cross-restart TUI recovery. These boundaries remain explicit; no earlier acceptance row is silently marked passed.

An initial tool approval rejected a probe that would have saved its full inherited environment. The replacement used a fixed non-sensitive allowlist and saved no environment snapshot; it passed. No work remains blocked by that rejection.

All changes remain uncommitted on the existing feature checkout. The local release app is `build/MuxHaven.app`; it was rebuilt and verified, not installed or notarized. Existing readiness work remains present.
