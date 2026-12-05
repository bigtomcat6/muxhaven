# MuxHaven Agent Instructions

Applies throughout the repository unless a subdirectory provides more-specific rules.

## Start here

- Product: MuxHaven, a native macOS workspace for shells and terminal coding agents. Read [README.md](README.md) for current capabilities, open acceptance and the V0.x → V1.0 background Host → V1.x dual-Mac SSH → V2 mobile/browser roadmap. Planned scope is not implementation evidence.
- Use the root [Package.swift](Package.swift) as the source of truth for targets and dependencies. The workspace uses SwiftPM tools 6.2 and Swift 6 language mode; the Mac app targets macOS 26+ on Apple Silicon.
- The default branch is `main`. Inspect the current branch and working-tree changes before editing; preserve unrelated work. Prefer a focused branch or an existing suitable worktree, small commits and PR review over editing `main`.
- Run package commands from the repository root. Nested source directories are targets in this workspace, not independent packages.

## Architecture and ownership

| Location | Responsibility and boundary |
| --- | --- |
| `Packages/MuxHavenCore` | Foundation-only identities, contracts, normalized state, grouping and attention policy. No SwiftUI/AppKit, process ownership or dependency on Host/Ingress. |
| `Packages/MuxHavenIngress` | Launch-scoped hook/bridge configuration, private runtime files and local status transport. Depends on Core; keep UI and terminal process ownership out. |
| `Packages/MuxHavenHost` | PTYs, canonical terminal screens, presentation streams, persistence, harness adapters and local Host RPC. Depends on Core/Ingress, SQLite and SwiftTerm; no SwiftUI/AppKit. |
| `Apps/MuxHavenMac` | SwiftUI/AppKit scenes, UI models, notifications and terminal renderer attachment. Consumes Host presentation data. |
| `Apps/MuxHavenHostService` | Independent `muxhaven-host` service entry point and lifecycle wiring. |
| `Apps/MuxHavenHook` | `muxhaven-hook` ingress helper. Keep it independent of Host, SwiftTerm and UI frameworks. |
| `Packages/*/Tests` / `Tests/MuxHavenMacTests` | Shared library tests / macOS-only UI model and AppKit tests. |

- `TerminalSessionID` identifies one Host-created terminal lifetime, not a UI tab. `HarnessSessionID` identifies a conversation/session owned by a harness. Never substitute one for the other.
- The Host owns PTY processes and terminal screen state. UI views attach/detach; closing or recreating a view must not implicitly terminate its PTY. Ownership changes require an approved design.
- Clients never consume raw PTY output; render Host-generated presentation data through the existing attachment contract.
- Keep these dependency directions when extracting code. Put shared contracts in Core rather than importing UI or Host implementation details into lower layers.

## Agent status and protocol changes

- A result requires structured evidence from the responsible harness. Quiet terminal output, an idle snapshot, an SSE disconnect or disappearance from a busy map never proves success.
- Keep current activity, monitoring health, pending attention and the previous turn result distinct. Later work may replace a completed badge without deleting its historical result.
- Preserve terminal/launch/session binding, generation and sequence checks, and outcome replay deduplication. Cover stale, duplicated, reordered and cross-session events when changing routing or adapters.
- Treat OpenCode TUI v1 and v2 as potentially incompatible transport/event protocols; they are separate from MuxHaven release versions. Verify the affected provider/version and transport rather than assuming identical payloads.
- Decode external payloads at the owning adapter/transport boundary and pass typed signals inward. Keep provider-specific parsing out of views. Unknown shapes must not invent capabilities or completion.
- When changing Host wire messages or status capabilities, check both service and client paths and older-Host behavior. Rebuilding the GUI does not update an already running Host.

## Development workflow

- Use the relevant Superpowers skills when installed in the current harness. This convention does not install skills or modify global tools.
- Classify feature work and agree on its design before implementation. Record new subsystems and ownership/protocol changes under `docs/superpowers/specs/YYYY-MM-DD-<topic>-design.md`; store test-first plans under `docs/superpowers/plans/YYYY-MM-DD-<topic>.md`.
- For behavioral changes, use red-green-refactor: write a regression test, observe the relevant failure, implement the smallest fix, then run the full suite. Investigate the cause before adding a workaround.

## Avoid overengineering

- Implement the current requirement and agreed design. Do not build generic frameworks, plugin systems, configuration layers or extension points for hypothetical future clients, providers or transports.
- Reuse existing code and system APIs before introducing a dependency or a second implementation. Keep refactoring limited to what the task needs.
- Extract a helper or abstraction when it names a useful concept, isolates a complex boundary or has actual reuse. Keep simple one-off expressions inline and supporting helpers near their callers.
- Add retries, caches, compatibility fallbacks or background workers only for a concrete failure or measured need. Explain the trigger, expected benefit and maintenance cost before expanding scope. Preserve existing authorization, validation and lifecycle guarantees.
- Keep process and verification proportional: focused documentation edits do not need a product architecture spec or new behavioral tests. For behavior changes, test observable outcomes and regressions; avoid tests that merely repeat the implementation. Follow applicable skill requirements.

## Swift style and concurrency

- Follow nearby Swift conventions. Keep identifiers, API names, comments and documentation in English.
- Prefer `let`, inferred local types, `guard` for early exits, and typed value models/enums for domain state. Keep explicit types where contracts or readability need them.
- Keep the main path readable; use supporting helpers to keep complex boundary details out of it.
- Handle meaningful errors explicitly. Do not turn launch, persistence, transport or cancellation failures into silent success with `try?`, empty catches or fallback defaults. Explain deliberate best-effort cleanup.
- Keep AppKit and observable UI state on `@MainActor`; keep blocking I/O, process waits and terminal processing off it. Respect the existing actor/queue/lock ownership of Host state.
- Preserve Swift 6 isolation and `Sendable` checking. Document the synchronization invariant before adding `@unchecked Sendable` or another isolation escape; do not use one just to silence the compiler.
- Give tasks, streams, observers, sockets and process handles explicit cancellation/cleanup ownership. Detaching a client must release its resources without ending a healthy terminal.
- Comment on ownership, protocol quirks and non-obvious constraints. Avoid comments that restate the code. Avoid unnecessary dependencies and vendored binary blobs.
- Use the existing `Strings` resolver and update both `en.lproj` and `zh-Hans.lproj` for user-facing copy. Follow existing status symbols and semantic system colors.

## CI and public repository

The repository is public. GitHub Actions uses GitHub-hosted runners only:
`.github/workflows/ci.yml` for automatic pull-request, `main`-push and manual
checks, and `.github/workflows/release.yml` for the manual owner-dispatched
release. Never register a self-hosted runner for this repository or add
self-hosted labels to a workflow. Fork pull requests are untrusted code: use
`pull_request`, never `pull_request_target`; grant only read-only `contents`
permission; and pass no secrets or write-capable token. The macOS CI job uses
the GitHub-hosted `xcode-27` image with the exact preinstalled Xcode 27.2
build 27B52; do not add a `macos-26` or `macos-15` fallback. A local or remote
macOS run is not a merge condition for workflow- or documentation-only
changes. The Linux job runs the portable Python/Node group.

A release is dispatched by the repository owner from `main` only; reruns are
also owner-only. The release build does not rerun tests; setup builds the
locked Rust observation helper, and the gate's CI jobs and local checks below
remain the test evidence. Actions artifacts on this public repository are
downloadable by signed-in users with read access, including a `dry_run` DMG and
the real-build intermediate artifact before publication; treat them as public,
non-release outputs. The five signing and notary secrets are GitHub Environment
secrets on the `release` Environment, restricted to `main` and consumed only by
the macOS build job, never repository secrets. Do not add an extra release PAT:
publication uses the workflow's scoped `GITHUB_TOKEN`. Xcode Cloud, its workflow
variables and its environment secrets are retired. Never move a release tag,
mutate a published release or its assets, or treat a nonpublishing `dry_run` as
release evidence.

## Testing and checks

Automatic CI provides pull-request and main-push checks but does not publish a
release. A real release requires both `Linux portable` and `macOS Swift` jobs to
succeed in the same attempt of the canonical `ci.yml` `push` run on `main` at
the exact SHA before its formal version tag is created. The attempt need not be
the first: a later rerun in which both jobs run again and succeed is eligible,
but jobs from different attempts are never combined. The release job then
archives that SHA on `xcode-27` with Xcode 27.2 build 27B52. See the release
runbook. CI does not waive the local regression checks below.

Run these commands from the repository root, selecting the rows that apply:

| Change | Required verification |
| --- | --- |
| Any Swift source, tests or package manifest | `swift test` and `swift build` |
| Mac UI, AppKit attachment or resources | The Swift checks above, plus `swift build --product MuxHavenMac` on macOS; exercise the affected interaction |
| App assembly, bundled helpers or resource packaging | `bash scripts/app/test-build-app.sh` on macOS; observe the running-bundle safeguards below |
| Embedded OpenCode bridge behavior | Swift checks and `node --test scripts/opencode-bridge/bridge.test.mjs` |
| Rust observe source, dependencies or toolchain pin | From `rust/` with the pinned `1.100.1` toolchain: `cargo fmt --all -- --check`, `cargo clippy --locked --workspace --all-targets -- -D warnings`, `cargo test --locked --workspace`, and a locked `aarch64-apple-darwin` Release helper build with the macOS 26 SDK. Packaging changes also run `bash scripts/app/test-build-app.sh`. |
| Private capture tooling | Follow the disposable-HOME validation procedure in `scripts/harness-capture/README.md`, including `python3 -B -m unittest discover -s scripts/harness-capture/tests -v` with bytecode disabled |
| Release/CI tooling | `python3 -B -m unittest discover -s scripts/release/tests -v`, `actionlint`, and the affected checks in the [release runbook](docs/runbooks/release.md) |
| Documentation only | `git diff --check`; verify referenced paths, commands and consistency with the owning source |

- For any frontend or native UI testing, prefer the `tart-macos-ci` skill: SwiftUI/AppKit work, related unit tests and GUI interaction/XCUITest run on the dedicated `agent` account's disposable Tart VM. Run the skill's `tart_ci.py doctor` check first; when the environment is available and compatible, run the same commands above there. A busy single-VM slot queues and is not a reason to fall back to this Mac. Fall back along the existing authorized workflow only when that infrastructure is unavailable or incompatible, state the concrete reason, and get consent before a GUI fallback takes over the user's active desktop. Swift builds, SSH or VM startup alone do not establish interaction acceptance.
- Use a focused filter while iterating, for example `swift test --filter TerminalStatusTrackerTests`; it does not replace the full suite for Swift changes.
- Use Swift Testing (`@Test`, `#expect`) as in the existing suites. Exercise production reducers, parsers and lifecycle code instead of duplicating their logic in tests; use fakes only at external boundaries.
- Keep fixtures synthetic or sanitized. Use temporary files and controlled processes; tests must not rely on live accounts, global harness settings or an existing user Host. Clean up spawned processes and sockets.
- For terminal/UI changes, cover relevant attach/detach, focus, resize, scrollback and IME behavior on macOS. A unit test or demo rendering does not establish physical keyboard, provider or full window acceptance.
- Linux builds use an unsupported-platform Mac executable stub. Linux checks cannot establish macOS window or PTY behavior.

## Live app and background Host

- Check which App and Host builds are actually running before interpreting a reproduction. Settings exposes their identities and status compatibility; use that evidence instead of assuming the newest checkout is executing.
- Preserve active user terminals. When an update is authorized, use the explicit **Upgrade terminal…** action for one terminal, or the reviewed **Review End All Terminals and Update…** action for all terminals; do not kill or silently replace a busy Host to make a test pass.
- `bash scripts/build-app.sh` assembles `build/MuxHaven.app` without installing it. It refuses to replace a running app or Host executable. Do not bypass that guard: a loaded executable differing from its bundle can break AppKit file panels.
- Before rebuilding that bundle, quit its app and, when authorized, use `build/MuxHaven.app/Contents/MacOS/muxhaven-host --stop-if-idle`. Respect any refusal and report the reason; do not force termination. The packaging test also rebuilds this output.
- `--install` is a separate action and refuses to overwrite an existing installation. Follow the [release runbook](docs/runbooks/release.md) for distribution; local ad-hoc signing does not prove Developer ID signing, notarization or release acceptance.
- `MUXHAVEN_DEMO=1` identifies simulated review sessions. Label demo evidence as simulated and verify real PTY/provider behavior separately when required.

## Privacy and control boundaries

- Never commit credentials, raw transcripts, private captures or machine-specific absolute paths. Return capture paths and blocked-step names instead of dumping payloads into chat or reports.
- Read [the private capture instructions](scripts/harness-capture/README.md) before any capture/probe. The kit is user-operated; follow the specific run's trust/login/configuration stop rules and do not automate permission decisions.
- Preserve existing notify/hook chains and launch-scoped configuration. Do not edit global harness settings or shell startup files to make a probe work.
- Keep private runtime directory/file permissions, socket peer checks and payload/deadline limits intact. Preserve intentional filesystem identity rechecks around races.
- A remote device must never gain write access without explicit authorization. Do not bind a remote control endpoint to `0.0.0.0` by default.

## Commits, PRs and evidence

- Use the repository's conventional commit/title style, such as `fix(status): reject stale session evidence` or `docs: clarify agent verification`.
- Once `main` has `.github/mergespan.toml`, pull requests land through the MergeSpan merge queue. Use the `mergespan-pr` skill (and `mergespan-usage` for queue behavior) when installed in the current harness. Without them: open the pull request ready for review, wait for its CI to pass, finish all pushes, then add the `queue` label (or comment `@mergespan queue`) and wait until MergeSpan squash-merges it. If MergeSpan removes the label, its comment says why; fix that, then add the label again.
- While MergeSpan is enabled, never run `gh pr merge` or enable auto-merge on a same-repository pull request; this overrides any general instruction to auto-merge. Fork pull requests are not queued; the maintainer merges them. Add `urgent` only when the maintainer asks.
- Describe the concrete problem, resulting behavior and relevant validation. Separate automated tests, native runtime checks, real-provider evidence and remaining human acceptance.
- Never claim a build or test passed without executing it and inspecting its output in that environment. Report checks skipped or blocked and why; do not generalize a focused check into full acceptance.
- Keep README and PR claims aligned with implementation and evidence. Link the relevant design or acceptance report instead of copying changing release status into this guide.
