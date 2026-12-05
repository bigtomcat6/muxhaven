# MuxHaven

**One home for every terminal agent.**

MuxHaven is a native macOS workspace for local shells and terminal-based coding agents, with project grouping, structured status, and attention indicators.

> **Status: V0.1 preview implementation, acceptance still open.** Terminal foundations passed G1-R with accepted risks. The launch panel, workspaces, preferences, notifications, Dock badge and local app bundle are implemented. The 2026-10-24 readiness work connects adapter outcome deduplication and fixes launch cancellation and Cmd-W routing. Claude Code launches as a dedicated MuxHaven terminal with private hooks; Claude permission prompts fall back to Claude's own terminal unless an eligible local MuxHaven session shows the request for allow/deny. Real-provider delivery, provider turn correlation, Codex approval attention, notification revalidation, IME behavior after notification navigation and one week of daily use remain open. See the [current readiness report](docs/superpowers/reports/2026-10-24-preview-readiness.md), [status acceptance](docs/superpowers/reports/2026-10-27-workspace-01-agent-status-acceptance.md) and [in-person acceptance checklist](docs/superpowers/reports/2026-10-24-preview-acceptance-checklist.md).

## Available in the preview

- Host-owned PTYs and canonical terminal screens, with disposable UI attachments and Host-generated presentation streams. Clients never receive raw PTY output.
- Progressive Host upgrades keep existing terminals on the Host build that owns them while new terminals use the active build. **Upgrade terminal…** reviews the exact source, target and restoration for an eligible entry on a draining Host, including an ended entry that can be reopened, and only an explicit confirmation ends its program and recreates the entry on the active build; its sidebar record is kept, but its program, in-memory screen, jobs and scrollback end. Retirement never force-ends a busy old Host; it defers until that owner's own guarded safe-idle check succeeds. **Review End All Terminals and Update…** remains the separate reviewed destructive path for all known terminals. See the [implementation report](docs/superpowers/reports/2026-10-31-host-generation-upgrades-implementation.md) for automated evidence and the native limits below.
- Local shell/TUI sessions, project grouping, pin/rename/end/forget, English and Simplified Chinese strings, and a native window title/toolbar.
- ⌘T for a login shell; ⇧⌘T for a shell in a chosen folder; ⌘N for the launch panel. Executable lookup uses the user's interactive login shell, including PATH additions in `.zshrc`.
- Claude Code, Codex and OpenCode launch adapters and structured status routing. Claude Code has a dedicated MuxHaven terminal; zsh integration monitors only supported Codex and OpenCode commands typed into a MuxHaven shell, without editing shell startup files.
- Monochrome Clawd, Codex and OpenCode marks in the sidebar, Home, launch tiles, status popovers and session drag previews. See the [mark acceptance report](docs/superpowers/reports/2026-10-27-harness-marks-acceptance.md) for rendering checks and validation limits.
- Needs you, unread attention, oldest-first ⌘J navigation, workspaces, moves, sidebar drag/drop, per-group mute and saved preferences.
- ⌘⇧P opens Quick switch for loaded sessions and New session, New Shell, Settings, next-Needs-you and current-session Changes actions. Search names, projects, branches, directories and harnesses; use All/Needs you/Working/Ended filters and saved recent choices. Native text composition owns Return/Escape/arrows until committed. Search and cancellation do not send terminal input or acknowledge attention. See the [Quick switch acceptance report](docs/superpowers/reports/2026-10-27-workspace-03-quick-switch-acceptance.md) for automated/native-demo evidence and open physical acceptance.
- Launch in the current directory, a verified existing worktree, or a new local branch/worktree from the launch panel or Quick switch. Creation is bounded and Host-owned; failures preserve prepared files and require explicit re-list/reuse. Worktrees separate files and branches while ports/processes/services remain shared. Older Hosts retain normal launch and show upgrade guidance for the new modes. See the [worktree launch report](docs/superpowers/reports/2026-10-27-workspace-05-worktree-launch-acceptance.md) and [integrated acceptance](docs/superpowers/reports/2026-10-27-workspace-improvements-acceptance.md) for automated evidence and open runtime/provider/physical gates.
- Changes in the session toolbar or Quick switch shows bounded local staged/unstaged diffs, unique-file summaries and explicit conflict, untracked, binary and truncation states. Reads run in the Host, refresh on open/manual action/visible-sheet app activation, and cancel when no longer needed. Choose an installed editor in Settings to open the canonical worktree or a selected file through NSWorkspace. If the complete status list exceeds its limit, a clearly named action opens the Host-reported session folder in the editor. See the [Git review acceptance report](docs/superpowers/reports/2026-10-27-workspace-04-git-review-acceptance.md) for evidence and remaining physical/performance gates.
- Native notifications and Dock badge implementation. Completion identities flow from adapters into the tracker so a replay of its most recent outcome does not become a new completion after input.
- Periodic HEAD refresh is asynchronous, deduplicated per worktree and paused while hidden, independently of Host health checks. Default-off, opt-in structural input/feed and encode/resync tracing plus a deterministic synthetic workload are available; the complete controlled 120/60/30 runtime comparison retains 120 because lower rates fail the relative echo-latency gate. Coherent visible-frame and physical acceptance remain open. See the [responsiveness report](docs/superpowers/reports/2026-10-27-workspace-02-responsiveness-acceptance.md).
- Launch cancellation protects the prior route and any newer panel. If creation already returned a new terminal, it requests termination of that terminal; cancellation cannot undo actions a program already performed during startup.
- Local release `.app` assembly with ad-hoc signing, bundled hook, localized resources and app icon.

These are implementation and bounded test claims, not a substitute for actual provider delivery or human acceptance.

Repository review has its own Host capability revision. An older Host shows update guidance before any new Git operation is sent; existing terminal operations continue through the same channel.

Settings shows the desktop build, the Host selected for new terminals and each older Host with its terminal count and reachability; the executing Host's build identity and status revision are shown separately. Status details expose structural evidence, pending requests, active child sessions and the previous turn result. A desktop-only release with the same Host inputs does not change the Host key or prompt for a Host update.

The initial **Adopt Legacy Host…** transition is a one-time migration, not a repeated update step. It is offered only when no legacy terminals are running: it uses the legacy Host's idle-stop RPC, waits for its actual process and lock exit, then takes and holds the original source lock while it validates the bundle, unregisters the legacy service and archives/imports the catalogue; the former endpoint then fails closed at the published schema sentinel. A busy legacy Host refuses and keeps its terminals, and service approval or bundle-identity failures stop before any migration effect. No forced termination, registration bypass, or replacement of a running Host is used, so the existing build guard, install refusal and release signing/notarization rules above remain in force.

## OpenCode configurations

In Settings → OpenCode configurations, add a name and an existing JSON/JSONC file. The list stores references to the original files. Rename, reselect, reveal and remove manage those references; removing one does not delete its source.

When creating an OpenCode TUI, choose **OpenCode default** or a saved configuration. Each terminal owns its choice and shows its configuration label. The original file is loaded on each OpenCode launch through `OPENCODE_CONFIG`, preserving native merging: project settings can override the selected file. External edits apply on the next launch. A missing source produces an error instead of silently falling back. Compatible managed OpenCode v2 launches now share a Host-owned service and use `--server`; MuxHaven no longer injects `--standalone`. Different effective configurations remain isolated. See the [shared-service validation](docs/superpowers/reports/2026-10-29-opencode-shared-services-acceptance.md) for resource measurements and remaining acceptance.

The launch policy accepts stable **OpenCode 2.2.x**, **2.3.x** and **2.4.x** releases, including **2.2.7**, alongside 2.1.4 and the existing v1 transport. **2.3.x** remains a trial admission: the local baseline remains 2.2.7, and 2.3.0 plus later stable patches are admitted on the assumption that their public API and native-tab contract are unchanged. **2.4.x** is stable: revision 6 admits its TUI, and revision 7 admits its native conversation, with 2.4.0 plus later stable patches admitted on the same assumption. 2.3.x is not admitted for native conversations. Prereleases, build-suffixed builds and **2.5+** remain unsupported. Both the App and background Host need the updated policy; existing terminals stay on the Host build that owns them, while new launches use the active build. See the [2.2.x repair report](docs/superpowers/reports/2026-11-03-opencode-22-launch-compatibility.md) for regression coverage and native acceptance limits.

List edits save immediately and report failures. Saved references and the last committed choice survive app relaunch. Healthy background terminals reconnect; interrupted conversations require explicit recovery. **New session with configuration…** starts separate work using the current session's directory. Configuration loading and both Host startup paths were checked with OpenCode **1.19.3**; see the [acceptance report](docs/superpowers/reports/2026-10-24-opencode-session-config-acceptance.md) for the exact evidence and limits.

OpenCode's dark TUI uses an opaque near-black default background and matching margins. Returning to a shell restores its Terminal profile. This is a visual workaround for gray default regions; custom-theme matching and the underlying redraw/resize compatibility investigation remain open. See the [background report](docs/superpowers/reports/2026-10-27-opencode-background-workaround.md).

The **official OpenCode 2.2.0 native-tab candidate** places the current TUI's tabs
in the macOS window toolbar while retaining one sidebar entry and one Host PTY.
The standard title/subtitle area is hidden while that tab strip is displayed.
Direct tab selection stays separate from explicit oldest-pending navigation via
the sidebar or ⌘J. New/Home, close, stable-anchor reorder and native reopen use
OpenCode's own tab APIs; closing a tab never ends its terminal. A private
launch-scoped plugin hides only a verified horizontal native strip after every
actual client acknowledges the complete projection. Missing readiness, an older
client or uncertain layout restores or retains native presentation. No official
binary or global OpenCode configuration is modified. This applies to new
2.2.0 launches with the candidate Host, not already-running bridges; it requires
no 2.1.4 installation. See the [design](docs/superpowers/specs/2026-10-28-opencode-native-tabs-design.md)
and [current-main integration and remaining acceptance](docs/superpowers/reports/2026-10-29-native-tabs-main-integration.md).

## Known limits and open acceptance

- **Host upgrade native acceptance:** Native A/B acceptance not run (skipped by user decision on 2026-11-10); Developer ID signing and notarization not run. Ad-hoc local builds and static or packaging checks are not release or native acceptance. Native A/B rows are `notRun`; no real-hardware proof exists for the progressive Host upgrade flow. See the [Task 12 step 5 closure](docs/superpowers/reports/2026-10-31-host-generation-upgrades-implementation.md#task-12-step-5-closure) for the three full Swift runs and retained limitations.
- **Persistent terminals:** the new independent Host keeps tasks alive across GUI exit/crash. Quit can instead end tasks while retaining records. After Host loss/reboot, records are interrupted; explicit OpenCode recovery uses the last confirmed conversation ID and original configuration path. Recovery review can recognize an old saved child ID and ask to restore its verified main conversation in the same project and directory; it never substitutes a main conversation without confirmation. See the [legacy recovery report](docs/superpowers/reports/2026-10-27-opencode-legacy-recovery.md) for metadata, compatibility and validation limits. Native CLI/service and GUI registration/quit-reopen/crash recovery checks pass. A real Mac reboot remains untested; exact evidence and history-only ID limits are tracked in the [retention report](docs/superpowers/reports/2026-10-24-persistent-terminals-acceptance.md).
- **Claude Code:** new launches use a dedicated terminal with seven private hooks; no user Claude configuration is changed. Status and terminal title come from the first prompt. `PermissionRequest` reports the dialog immediately; only an eligible signed local desktop session may show GUI Allow/Deny for an exact Bash command or absolute Read path, while other prompts and standalone ad-hoc staged Hosts stay in Claude's TUI. `Notification` `permission_prompt` (about six seconds after Claude asks, per upstream docs) marks the session as needing you; `idle_prompt` (about sixty seconds) only marks idle. `Stop` and idle are not completion evidence. `SessionStart` `clear`/`resume` may arrive asynchronously with the previous `SessionEnd`, so late previous events are ignored and same-session starts preserve the first title. Claude started in a normal shell is not discovered. MuxHaven cannot reattach an old PTY after its owner exits; a surviving Host reconnects the app, while an ended or interrupted conversation must be recovered explicitly with `--resume` in a new PTY.
- **Codex:** completion-only status from the notify chain, with completion-only capabilities shown in the status details. Real approval attention delivery still needs evidence. Custom nonempty `CODEX_HOME` is refused when the existing notify chain cannot be verified.
- **OpenCode:** new launches install a private, launch-scoped TUI status bridge. Actual TUI selection binds the selected conversation's root; child activity and all pending requests contribute to the current state. Current activity and the last turn result are separate, so later busy events replace a completed badge without discarding its history. A result still requires an observed root conclusion; idle snapshots, monitoring gaps and reconnects never imply success. Sequence/generation checks reject old launches, stale selections and reordered snapshots. For v1, SSE remains the conservative fallback for launches without a usable bridge. The version-aware candidate retains v1 and adds a separate v2 TUI plugin for **2.1.4/2.2.0**, fresh SDK snapshots, upstream freshness checks, exact recovery validation and an older-Host launch gate. No existing terminal or running Host is updated. The current native regression baseline is **1.19.4**; historical **1.19.3** A → B → A evidence remains in the [reliability report](docs/superpowers/reports/2026-10-27-agent-status-reliability-acceptance.md). Native **2.1.4** loader, independent binding and fixture-model turns now pass bounded acceptance with a candidate Host. The first-turn repair retains early structural events until ancestry is verified and avoids treating normal route initialization as a transport gap. See the [first-turn repair and native evidence](docs/superpowers/reports/2026-10-28-opencode-v2-first-turn.md); real-provider interaction and full GUI/human acceptance remain open. The [original v2 compatibility report](docs/superpowers/reports/2026-10-27-opencode-v2-compatibility-acceptance.md) preserves the earlier implementation evidence.
  The **2.2.0** compatibility candidate extends that transport with exact provider-version attribution and an older-Host recovery gate while preserving the existing wire identity. See the [compatibility design](docs/superpowers/specs/2026-10-28-opencode-220-compatibility-design.md) and [acceptance report](docs/superpowers/reports/2026-10-28-opencode-220-compatibility.md) for verification progress and real-provider limits.
- The launch-panel first-prompt field remains hidden pending runtime compatibility evidence. Shell integration outside zsh or inside multiplexers is out of scope for V0.1.
- macOS notification display/click/mute behavior needs an in-person rerun without screen sharing suppressing notifications. macOS 26 runtime and complete accessibility acceptance remain unverified.
- Terminal resource/drain constraints and accepted risks remain documented in the [phased design](docs/superpowers/specs/2026-10-19-phased-delivery-design.md#5-resource-policy-amends-the-lifecycle-8-budget-wording). Current caps include 32 live terminals, a 512 × 256 grid, 2,000 scrollback lines, and a two-second final output drain. These are not a whole-Host memory guarantee.

The [2026-10-22 acceptance run](docs/superpowers/reports/2026-10-22-phase-2-acceptance.md) is historical: 23 pass, 11 fail, 8 blocked. Later code fixes do not silently change those results. Current status belongs to the new report.

## Build and validation

Requires Swift 6.2+ / Xcode 26+; the Mac app targets macOS 26+ on Apple Silicon (arm64).

```sh
swift test --no-parallel
swift build
swift build --product MuxHavenMac
bash scripts/app/test-build-app.sh
```

The complete integration suite follows main's serial acceptance policy. Default-parallel timing failures remain open and are recorded in the [integration report](docs/superpowers/reports/2026-10-30-workspace-main-integration.md#verification-and-preserved-red); serial success does not establish parallel reliability.

The package contains Foundation-only Core, Host and Ingress libraries, the `muxhaven-hook` helper, independent `muxhaven-host` service, and `Apps/MuxHavenMac`. macOS-only model tests live in `Tests/MuxHavenMacTests`; shared tests live under `Packages/`. The Mac executable is an unsupported-platform stub on Linux. Linux compile/link evidence does not establish Linux runtime or macOS UI behavior.

`scripts/build-app.sh` assembles `build/MuxHaven.app` without installing it. Quit that local app and stop its idle Host before building (`build/MuxHaven.app/Contents/MacOS/muxhaven-host --stop-if-idle` refuses live tasks): the script refuses to replace either running executable because macOS file-panel services can fail when its loaded executable and on-disk bundle differ. Its optional `--install` refuses to overwrite an existing installation. Packaging checks are separate from installation and end-to-end application acceptance.

A local ad-hoc app and its nested `Contents/Helpers/MuxHavenHostRuntime.app` share
the development namespace `org.muxhaven.local.app.development`; both the desktop
`CFBundleIdentifier` and the legacy `Contents/Library/LaunchAgents/MuxHavenHost.plist`
use it, and neither may claim the production `org.muxhaven.local.app`. The
distribution project keeps the production namespace for the archive, its legacy
agent and the nested build-qualified support agent. The nested support app carries
its own `host-build.json`, produced by the same manifest generator and assembler
the local build uses; it never inherits the desktop's `release-source.json` or
`runtime-build.json`.

For a simulated UI, launch a development review bundle with `MUXHAVEN_DEMO=1`; the visible demo banner identifies simulated sessions. Demo results do not prove real PTY/provider behavior. The [private capture kit](scripts/harness-capture/README.md) is user-operated; return capture paths and blocked-step names, never raw payloads.

## Roadmap

| Release | Scope |
| --- | --- |
| V0.x | In-process previews and daily-use validation |
| V1.0 | Independent background Host, reconnection/lifecycle hardening, verified agent status, signing/notarization and release acceptance |
| V1.x | Authenticated dual-Mac attachment over SSH, explicit input-control authorization |
| V2 | iPhone, iPad and browser clients |

OpenCode TUI v1/v2 are upstream protocol versions, separate from MuxHaven's release versions. See the [foundation design](docs/superpowers/specs/2026-10-15-muxhaven-foundation-design.md), [phased delivery](docs/superpowers/specs/2026-10-19-phased-delivery-design.md), [Phase 2 design](docs/superpowers/specs/2026-10-21-phase-2-v0-1-preview-design.md), and [agent conventions](AGENTS.md).

## License

Apache License 2.0; see [LICENSE](LICENSE).

## CI and release

The public repository uses GitHub-hosted runners only. Pull requests, pushes to
`main` and manual dispatches run `.github/workflows/ci.yml`: an `ubuntu-latest`
job runs the portable Python/Node suites, and an `xcode-27` job selects Xcode
27.2 build 27B52 and runs `swift build` and `swift test`. There is no
`macos-26` or `macos-15` fallback. Fork pull requests run with read-only
permissions and no secrets.

The macOS 26+ arm64 Developer ID DMG release workflow is documented in
[the release runbook](docs/runbooks/release.md). It is manually dispatched by
the repository owner from `main` only, and reruns are also owner-only. A real
release requires both `ci.yml` jobs, Linux portable and macOS Swift, to succeed
in the same attempt of the canonical `ci.yml` `push` run on `main` at the
exact source SHA before any tag or draft is created. The attempt need not be
the first: a later rerun in which both jobs run again and succeed is eligible,
but jobs from different attempts are never combined. The workflow then archives
with `xcode-27` and Xcode 27.2 build 27B52, signs in a temporary keychain,
notarizes with a Team App Store Connect API key, staples and validates, and
publishes only the DMG, `release-manifest.json` and `SHA256SUMS` from a
verified draft using `GITHUB_TOKEN`. The release build does not rerun the
repository test suites, including Rust tests; its setup step builds the locked
Rust observation helper.
Versions are restricted to v0.1.x; the archived v0.1.20 release is the floor and
later build numbers increase by one for each patch. Xcode Cloud, its workflow
variables and the extra release PAT are retired. The five signing and notary
secrets are configured on the protected GitHub Environment named `release`,
restricted to `main` deployments and used only by the macOS build job, not as
repository secrets.

A nonpublishing `dry_run` dispatch skips the CI gate and every tag, reservation
and release mutation, uses preview version 0.1.21/build 60, still builds, signs,
notarizes and validates, and uploads only the DMG as an Actions artifact. On
this public repository, Actions artifacts are downloadable by signed-in users
with read access, including the dry-run DMG and the real-build intermediate
artifact before publication. The signing and notary dry run has not been
performed yet. Local agent regression checks remain required. Implementation
checks do not establish a successful signed distribution; see
[the validation report](docs/superpowers/reports/2026-10-25-release-ci.md).
