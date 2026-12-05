# Agent orchestration GUI acceptance fixture

This directory owns a repeatable Tart check for local agent orchestration. It
does not change `Package.swift`, the release project or production app, Host or
CLI source. The app and Host under test are real builds; only the Claude and
OpenCode providers are synthetic executables created by this fixture. They do
not contact a real account, provider endpoint or network service. The design
contract is in `docs/superpowers/specs/2026-12-01-agent-orchestration-design.md`.

## What the fixture establishes

In a disposable Tart guest the fixture:

1. Builds or accepts a packaged MuxHaven app and assembles its nested Host
   runtime with the existing `scripts/app/assemble-host-runtime.sh`.
2. Creates a private HOME, synthetic `claude`/`opencode` executables and a copy
   of the real bundled `muxhaven-agent` helper. The synthetic OpenCode
   service is extracted from the maintained Host test fixture; it is not a
   real provider.
3. In manual mode, launches the app through LaunchServices, outside
   testmanagerd, so the Host gets a normal user cache directory.
4. Records that a synthetic Claude main receives `MUXHAVEN_AGENT`,
   `MUXHAVEN_AGENT_CREDENTIAL` and `MUXHAVEN_AGENT_SOCKET`, plus the
   launch-scoped `--append-system-prompt`, without writing any secret value.
5. Has the synthetic main call the real helper twice concurrently. The check
   expects two distinct Host-owned OpenCode children and a main page carrying
   the `agent-family-panel` with two child cards.
6. Provides a manual operator flow for card drill-in/back and Return to Main.

Coordinates: English action `New Main Session`; helper `muxhaven-agent`; Host
hello revision 1; direct managed OpenCode child; GUI identifiers
`agent-family-panel` and `agent-return-to-main`.

## Commands

From the repository root on the host:

```sh
# Inspect source and a packaged app; never builds or launches the app.
scripts/app/test-agent-orchestration-gui.sh --preflight

# Build/assemble and verify the guest fixture; never opens the app.
scripts/app/test-agent-orchestration-gui.sh --prepare

# Attempt the generated XCUITest path (see Automation status below).
scripts/app/test-agent-orchestration-gui.sh

# Use an existing packaged app instead of debug products.
scripts/app/test-agent-orchestration-gui.sh --app build/MuxHaven.app
```

Results are written under
`~/.local/state/muxhaven-agent-orchestration/gui-runs/`, never in the source
tree. A run keeps `guest-context.txt`, SwiftPM/Xcode logs, fixture state and the
result bundle. The host desktop is never opened.

## Incomplete-integration result

If a required app, Host, helper or prompt file listed in `guest-run.sh` is
absent, every mode reports `BLOCKED` for incomplete source integration before
building or launching. That is an integration result, not a GUI failure. The
fixture does not stand in for Swift/package checks or runtime acceptance.

## Automation status and manual fallback

The fixture generates and builds a disposable XCUITest project for the automated
path. Its normal XCUITest launch has this known environment blocker for the Host:

- XCUITest/testmanagerd launches the app with `_CS_DARWIN_USER_CACHE_DIR` under
  `/private/var/folders/.../C/com.apple.testmanagerd/...`. MuxHaven's Host
  derives its managed socket path from that directory. The resulting path is
  longer than `sockaddr_un.sun_path` (104 bytes), so `HostServicePaths` fails
  composition with `StatusIngressError.socketPathTooLong`.
- Launching the app first through `open` (LaunchServices) gives a normal cache
  directory and the app reaches `Background Host connected`; however XCUITest
  cannot attach to that externally launched process. The URL proxy relaunches
  it under testmanagerd, and the bundle-identifier proxy reports the app is not
  found even after `lsregister`.

Do not work around this by typing commands into a terminal, reusing a stale
Host, or weakening the Host's socket/path checks. Use the manual guest
procedure below, or arrange a test-only Host cache-root override outside
production source. This blocker is environment-specific; recheck it on the
current Tart image before treating the automated path as unavailable.

## Prerequisites

- The `tart-macos-ci` doctor reports a compatible macOS 26 base with an Xcode
  release that provides the `xcodeproj` project writer. The single VM slot
  queues.
- For no-app runs, SwiftPM dependencies must already be resolved. Include
  `.build/orchestration-tart-input` so the guest can run its `preamble.sh` and
  `swift package resolve` against local file mirrors; without it the guest
  reports `BLOCKED` and does not use the network.
- No real Claude/OpenCode account, global harness setting or capture is used.
  `HOME` and `CFFIXED_USER_HOME` point into a private temporary directory.

## Manual Tart procedure

This is the executable acceptance path when XCUITest cannot attach. It still
runs only the real app inside a disposable Tart VM; do not open the app on the
host desktop.

On the host, replace `<base-image>` with the local macOS 26 Xcode image:

```sh
tart clone <base-image> muxhaven-gui-review
tart run --vnc --dir "$PWD:ro" muxhaven-gui-review
```

In the guest, copy the source and the prepared offline SwiftPM input out of the
Tart shared directory. The directory name is visible with
`ls "/Volumes/My Shared Files"`.

```sh
share="/Volumes/My Shared Files/$(ls "/Volumes/My Shared Files" | head -1)"
mkdir -p "$HOME/muxhaven-gui-src"
rsync -a --exclude .git --exclude .build --exclude build --exclude tart-ci-results \
  "$share/" "$HOME/muxhaven-gui-src/"
mkdir -p "$HOME/muxhaven-gui-src/.build"
rsync -a "$share/.build/orchestration-tart-input/" \
  "$HOME/muxhaven-gui-src/.build/orchestration-tart-input/"
cd "$HOME/muxhaven-gui-src"
export TART_CI_SOURCE_DIR="$PWD"
export TART_CI_ARTIFACTS_DIR="$HOME/muxhaven-gui-artifacts"
mkdir -p "$TART_CI_ARTIFACTS_DIR"
scripts/app/agent-orchestration-gui/guest-run.sh --mode manual
```

`guest-run.sh` builds/assembles the app, creates the synthetic providers and
isolated HOME, opens the app with `open`, prints `MANUAL READY` and holds until
Ctrl-C. It prints the app, state and artifact paths.

In the guest desktop:

1. If Settings shows **Legacy Host waiting for a safe stop**, open Settings
   (`Cmd-,`), click **Adopt Legacy Host…** (or **Continue Legacy Host
   Adoption…**) and wait for **Legacy Host adopted**. This is required on a
   fresh install because the legacy Host has no orchestration revision.
2. Close Settings and choose **File > New Main Session**. Confirm the app title
   or page identifies the main session and that the **Agent children** panel
   appears with two synthetic child cards.
3. Click each card. Confirm the child page, then click **Return to Main** and
   confirm the panel returns with both children.
4. Optionally take a screenshot with `Cmd-Shift-4` after granting screen
   recording to the capture app manually; do not edit global Claude/OpenCode
   settings.
5. Press `Ctrl-C` in the terminal. The fixture copies its isolated state under
   `$TART_CI_ARTIFACTS_DIR`; inspect and retain that directory as acceptance
   evidence.

The fixture never uses a real account or the host desktop. A manual run is not
the same as automated CI evidence; label it as manual and include the app/Host
build identities and screenshots with the state directory.

## Exit codes

- `0`: manual hold ended normally or automated check passed.
- `1`: build, app behavior or assertion failed.
- `77`: prerequisite blocked (source, app, offline dependencies, Tart).
- `75`: Tart transport/artifact outcome uncertain.
- `124`: timeout; incomplete.
