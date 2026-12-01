# Workspace improvements 1–5 design

Date: 2026-10-27 (Australia/Sydney).
Status: **Draft for user review. Planning only; no implementation approval or runtime acceptance is implied.**

## 1. Intent, baseline and delivery

Deliver the five improvements selected after the comparative-project review: trustworthy agent attention, measured responsiveness, quick switching, local Git review, and worktree-aware launch. Keep MuxHaven a native terminal workspace. The user requested the complete implementation plan; the decisions below make that plan reviewable and remain proposals until reviewed.

Reviewed checkout: `1345ba3efe1807aedffa0806a5db80c6fd1cebdd`, on the legacy-recovery branch; local `main` remains `f2619895b8fa3b5880d1eba7071eb59cee8a160f`. The known local `origin/main` is `bf336ff9ad00cefeb9cc8a3a9ca5867238bb0af9`, including #42–45 (IME diagnostics, workspace launch, recovery and OpenCode v2). Its tree matches the separate v2 branch at `0df6f38`; exact identities and controller-reported environment limits are recorded in the master. No fetch was performed. Existing untracked v2 drafts and investigation reports are user work: preserve them, and never copy the old v2 drafts over the selected baseline's tracked versions.

Deliver in order: **1 status → 2 performance → 3 quick switch → 4 Git review → 5 worktree launch**, as independently reviewable branches/PRs with squash integration. Only after user approval and execution authorization, prefer a fresh phase-1 worktree from reviewed `origin/main` or its reviewed successor, starting with S1 then S2; do not occupy the v2 worktree or switch the current checkout. Preserve recovery/older-Host guidance, IME activation/diagnostics, status and claimed-workspace launch regressions. Execution method and implementation handoff remain pending. A provider-only acceptance blocker must not prevent unrelated work on 2–5, but it must remain visible and must not be reported as phase 1 complete.

Alternatives considered: one large feature branch makes lifecycle regressions hard to isolate; a full IDE/ACP rewrite expands product ownership; five incremental deliveries reuse the current terminal/Host contracts and are selected.

## 2. Global constraints

- SwiftPM tools 6.2, Swift 6 language mode, macOS 26+, Apple Silicon.
- Core stays Foundation-only; Host stays free of SwiftUI/AppKit.
- No new third-party dependencies. Use system Git through explicit argv, not shell command interpolation.
- Host owns PTYs and canonical screens. Closing a view never implicitly ends its terminal; clients receive Host-generated presentation data only.
- TerminalSessionID is a terminal lifetime; HarnessSessionID is a provider conversation; SessionRecordID is a retained workbench record.
- Source identifiers, comments and committed documentation are English. User-facing copy uses Strings and both en/zh-Hans localizations.
- Preserve existing sessions, global harness/shell configuration, notify chains, ingress permissions, generation checks and bounded streams.
- Plan creation does not authorize provider captures, login/trust decisions, installation, replacement of a running Host, release, publication or Git/worktree mutations in the user's repositories.
- No splits, embedded browser/editor, PR polling, automatic merge/cleanup, conversation fork, setup-script system or remote transport in this delivery.

## 3. Phase 1: agent status and actionable attention

Integrate the exact Claude Write/Edit PermissionRequest structures documented in [the capture report](../reports/2026-10-24-claude-file-tool-capture.md), alongside existing Bash support. Keep the 65,536-byte provider payload bound and strict shape validation. Tests use hand-authored synthetic identities and content. Reject unknown fields and unobserved type combinations.

Expose a structural permission summary: permission kind and tool category, without command text, file paths, file contents, prompts or transcript bodies. Add optional `permissionTool: String?` to StatusEvidence; Host normalizes only known tool names and old catalogues decode missing fields as nil. Opening Needs you still focuses the exact terminal; there are no Allow/Deny reply controls. Existing popover/count/result behavior is reused.

For Claude, a matching PostToolUse may prove execution resumed only after its correlation fields are captured and verified. It never proves a whole-turn success. Manual rejection in the existing capture emitted neither PermissionDenied nor PostToolUse/Stop; retain the prior observation as stale/uncertain until a verified subsequent event supersedes it. Do not fabricate a denial or a completed result. Input may stale an observation under the existing policy; it is not proof of a provider decision.

Internal launch/session generations reject obsolete internal work; they cannot correlate an otherwise uncorrelated late provider completion. S4 must first verify provider turn/request identities and their relationships from sanitized captured evidence and owning-provider validation; do not assume UserPromptSubmit has a usable `prompt_id` because a synthetic fixture has one. For a verified A permission → B prompt/request → first delayed Stop(A), B remains Working/Waiting with its current attention/evidence intact and no completion notification; an attributed A result belongs only to history. Without stable correlation evidence, leave that capability explicitly unsupported and its acceptance gate open, rather than manufacture IDs/local epochs or claim the sequence is solved. S1/S2 strict shape, attribution and privacy tests remain required.

Codex notify remains completion-only. Current official hooks document UserPromptSubmit, PermissionRequest and Interrupt, but also require hook trust. Before enhancing Codex, pin the installed runtime's source/version and verify per-launch additive configuration, event identities, hook coexistence and operator-reviewed trust. Never add a bypass-trust flag or silently edit global/project config. If these conditions cannot be met, keep the notify adapter and expose its limits; full Codex attention remains an explicit incomplete deliverable, with a follow-up design needed if a different integration is required. This is not permission to substitute screen parsing or app-server ownership.

Verified Codex hooks, if available, add a separate parser at the existing adapter/ingress boundary, preserving notify outcome IDs and deduplication. Use the existing wire source category `codexNotify` for backward compatibility, labeled “Codex integration”; an optional `transport: String?` (`hook` or `notify`) disambiguates it in new clients. Do not introduce a new value in the existing source enum that an older GUI cannot decode. Advertise only demonstrated capabilities per launch, never merely because hooks were configured.

The existing [OpenCode reliability design](2026-10-27-agent-status-reliability-design.md) and the selected integrated baseline's [v2.1.4 design](2026-10-27-opencode-v2-compatibility-design.md) own OpenCode behavior. The known integrated source already has status revision 3 and `openCodeLaunchRevision=2`; native v2 and real-provider acceptance remain separately open. After baseline selection, reread the integrated source and its tracked v2 plan/acceptance report rather than executing or copying the current checkout's old untracked drafts. Serialize shared ingress/router/wire edits and preserve existing launch/recovery gates. Allocate the next status implementation revision from the final baseline, not a hardcoded number or an assumption that v2 is unimplemented.

Acceptance: verified Write/Edit requests appear in Needs you; replay/stale/cross-session evidence cannot create false attention or results; unsupported capabilities are explained; exact provider versions and remaining acceptance gaps are recorded. Full phase completion requires live acceptance for every capability claimed.

## 4. Phase 2: measured responsiveness

The existing foreground report measured an older executing GUI and did not establish the current checkout's regression or its cause. Record actual App/Host identities before each comparison. Use synthetic workloads in an owned disposable Host/app runtime, with signposts/counters containing timings and sizes only. No transcript or provider capture is needed for the synthetic benchmark.

First optimization: keep connection/Host health checks independent, move periodic HEAD reads off MainActor, deduplicate by **per-worktree gitDirectory**, and distribute one result to matching sessions. Different linked worktrees share commonDirectory but can have different HEADs. Preserve the visible-window two-second freshness cadence; stop branch refresh while the window is not visible, and refresh once on return. Keep at most one batch in flight; generation-check results after sessions disappear or change. Retain each batch's requested keys and entry identities: a requested key missing from a completed result clears the still-matching entry's head; unrequested/replaced entries and cancelled/obsolete batches are untouched. Initial repository/group assignment remains semantically unchanged and is not claimed to become fully asynchronous by this task.

Retain current CALayer symbol caching, reduced-motion/visibility behavior, buffer bounds and full-resync-on-overflow semantics. Benchmark the existing 120-starts/second producer budget against 60 and 30 in isolated runs; do not choose a lower production rate without evidence. Dropping arbitrary VT deltas or pausing PTY parsing is prohibited. If resync, layout or catalogue publication is the measured cost, address only that demonstrated path, with a new regression test.

Proposed acceptance budgets, not existing measurements: synthetic input-to-visible-echo p95 ≤50 ms; session switch to coherent frame p95 ≤150 ms; foreground return to coherent frame p95 ≤250 ms. Renderer completion callbacks are client-render proxies, not physical display scan-out; if no trustworthy completion callback exists, report feed timing separately and keep visible-latency acceptance open. Compare matched runs and report variance. Adopt a cadence change only with at least 15% lower median busy-workload GUI+Host CPU and no more than 10% p95 input-latency regression, while meeting the absolute budgets. Otherwise retain 120. A confirmed unresolved foreground stall keeps that acceptance open even if unit tests pass.

## 5. Phase 3: quick switch and command panel

One native sheet/panel on **⌘⇧P** searches loaded workbench sessions by custom/display name, project/workspace, branch and harness. It also offers four explicit actions: New session, New shell, Settings and Next Needs you. No generic command registry is introduced. Phases 4/5 add their two actions to the same small enum.

Filters: All, Needs you, Working and Ended. Working requires observed activity; a completion-only Codex session is not inferred to be busy. Ended comes from process state. Search covers the current loaded catalogue; provide the existing Load more history action rather than scanning transcripts or silently promising an all-history search.

Match case/diacritic-insensitively, with exact > prefix > substring > ordered-subsequence tiers; across query tokens every token must match at least one field. Use recent selection, then stable record/terminal UUID as deterministic ties. Clamp queries to 256 Unicode scalars and present at most 50 results. Empty query shows up to 20 recent records, followed by remaining sessions and explicit actions. Persist only the newest 20 unique record UUIDs in Preferences; legacy data defaults to an empty list.

Opening/cancelling/searching does not mark sessions read, change route, send PTY input or alter control. Committing a valid selection uses existing navigation/read/control behavior. Ignore a result that disappeared and leave a useful empty/changed state. Coordinate launch, recovery, quick-switch and later Changes sheets so only one owns keyboard focus; Settings remains a route, not a sheet. Ignore quick-switch opening while another sheet is active, and dismiss quick switch before an action presents another sheet. Escape restores the previous responder; Enter during active IME composition must not commit a result. Support VoiceOver, keyboard navigation and both localizations.

## 6. Phase 4: lightweight local Git review

Host owns a small Foundation-only RepositoryService, separate from PTY queues. Core contains typed Codable snapshots. LocalTerminalHost owns the service, PersistentTerminalHost forwards to it, and the existing Host RPC exposes it to the GUI. This prevents repository work from blocking either the UI or terminal parsing, without creating a new daemon/transport.

Add these methods to TerminalHost with default unsupported implementations, so demos/test hosts and older implementations stay usable:

```swift
func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot
func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview
func worktrees(at directory: String) async throws -> [GitWorktree]
func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree
```

Core contracts: RepositorySnapshot carries canonical worktree/common/git directory paths, optional HeadState, observedAt and one GitFileChange per destination path. GitFileChange carries path, optional originalPath, two status characters, and staged/unstaged/untracked/conflicted flags. Total changed count is unique entries, not the sum of overlapping categories. GitDiffSide is staged/unstaged. GitDiffPreview carries text, isBinary and isTruncated. GitWorktree carries path, optional branch/commit, and bare/detached/locked/prunable flags. WorktreeCreation carries sourceDirectory, destination, newBranch and baseCommit. Add Codable to HeadState without changing its existing cases.

Use `/usr/bin/git`; missing/unusable Git produces an explained error, never an install prompt. GitCommandRunner launches explicit argv with closed stdin, drains both pipes concurrently and owns child cleanup. Bound total concurrent Git children to 2 and queued reads to 16; refuse excess work visibly. Reads time out after 5 seconds, worktree mutation after 60 seconds, stdout at 2 MiB and stderr at 16 KiB. Cancel/timeout terminates and reaps only owned children; never blocks MainActor/PTY queues or hunts PIDs. Domain errors use RepositoryProblem: unsupported, notRepository, unsupportedPath, changed, cancelled, busy, timedOut, tooLarge, invalidRequest, gitFailed, partialCreation.

G1 owns one child-local environment policy for repository resolution/preflight, reads, enumeration and mutation. Clear inherited repository/worktree/index/object-store/namespace overrides and inline Git configuration overrides that could retarget a command; `-C` alone is insufficient. Keep normal file-backed user/repository configuration, including the checkout hooks/filters allowed below, and never mutate global configuration. Tests inject a conflicting environment pointing at disposable repository B while requesting A; all stages must still target A and leave B unchanged.

Status uses `git --no-optional-locks -C <root> status --porcelain=v1 -z --untracked-files=all`. Parse NUL records, including rename source/destination order. Cap at 10,000 entries; report a limit rather than a falsely complete count. Reject malformed/non-UTF-8 paths visibly. Preserve spaces, quotes, Unicode, leading dashes and newline bytes in valid UTF-8 path arguments; sanitize display text separately. Re-resolve the canonical repository on every request; discard stale UI replies. Expose conflicts and submodule dirtiness without recursive repository discovery.

Selected tracked-file diff uses `--no-ext-diff --no-textconv --no-color`, an explicit staged/unstaged mode and literal pathspecs after `--`; no shell, pager, external diff or textconv execution. Limit rendered preview to 256 KiB and encoded repository response bodies to 384 KiB before RPC wrapping. A complete encoded reply must fit within 512 KiB; an oversized status/escaped preview returns an explicit limit or smaller marked preview rather than hitting HostSocket's ordinary-message limit and disconnecting terminals. Binary/oversized files show an explicit limited-preview state. Untracked files are listed and can be revealed/opened; no fabricated tracked diff. The phase supports unborn and detached HEAD, rename/deletion and files modified between status and diff.

Add a session-toolbar Changes sheet with summary, file list, Refresh and a bounded read-only NSTextView diff. Refresh only on open, explicit refresh and app activation while this sheet is visible; coalesce activation events for 250 ms. No background Git/PR polling or filesystem watcher is added. Add Open in editor for the canonical worktree root, using NSWorkspace and a selected installed app bundle identifier; persist that identifier, handle missing apps, never synthesize a shell command.

Hello/runtime info gain optional `repositoryRevision`, absent = 0, supported = 1. Keep transport version 1. Gate new operations before transmission, not only on the server; old Hosts retain normal terminals and show existing Update Background Host guidance. New wire bodies/errors appear only in replies to new operations. Keep existing limits/peer/generation checks. Repository failures must not close the session catalogue or presentation stream.

## 7. Phase 5: worktree-aware launch

Extend the existing launch panel with Current directory, Existing worktree and New worktree. Plain-folder/shell launch stays supported. Use `git worktree list --porcelain -z`; existing locked/prunable/bare/missing entries are explained and not silently repaired. A healthy existing worktree with another terminal may be selected intentionally; show its current session count rather than claiming process isolation.

New mode requires a normal repository, an explicit new branch, a verified local base commit and a non-existing destination under a user-chosen parent. Default suggestion is a sibling `<repository>-<branch-slug>`; it is editable. The user enters the branch; no account-specific prefix is hardcoded in the product. Pin the local base to a commit OID before mutation; no implicit fetch, copying of dirty/ignored files, submodule setup or conversation fork. Validate with Git's ref rules and recheck repository/parent identity immediately before mutation. Git remains the final arbiter of concurrent branch/path changes; no `--force` or `-B`.

Create through `git -C <source-root> worktree add -b <new-branch> -- <destination> <base-oid>`. Preserve native checkout behavior, including configured filters/hooks; the UI must not claim checkout is a script-free sandbox. MuxHaven adds no setup scripts, installs or automatic permission responses. Tests run with disposable HOME/config and no user hooks/filters.

Hello/runtime info gain optional `worktreeRevision`, absent = 0, supported = 1. Read-only worktree listing ships with phase 5; phase 4's repositoryRevision implies neither worktree enumeration nor mutation support. Extend the RPC deadline only for createWorktree to 90 seconds, leaving existing operations unchanged. Reuse the existing operation-ID pattern: same Host generation + operation ID + identical arguments joins/replays the same mutation; changed arguments with the same ID fail. Validate worktree payload equality before client-side coalescing as well as at the Host operation cache, without changing terminal-create/recovery semantics. Keep at most 128 retained mutations; completed results expire after 120 seconds and active mutations are not evicted. A Host-generation change never transparently replays mutation.

Only after a successful worktree result, re-list verification that its path still belongs to the same canonical repository, and a current launch-panel generation may the GUI call the existing host.create with the returned directory, selected harness/configuration and workspace. A cached mutation result is not current filesystem authority. Keep firstPromptSupported false. Existing launch cancellation still owns and ends only a terminal created for that cancelled launch.

Cancellation before mutation creates nothing. Once Git mutation starts, disabling the panel's Cancel button avoids suggesting rollback; window/GUI loss may still occur. The Host finishes/reconciles its bounded owned operation. A cancelled or replaced panel cannot launch a terminal when a late result arrives. Successful or partially created worktrees/branches are preserved on launch failure/cancellation; show their location and offer re-list/reuse. Ambiguous timeout/disconnect requires re-listing before another attempt; no automatic retries, deletion, pruning, branch removal or cleanup journal.

Acceptance: tasks launched in different worktrees edit separate files, group by the existing common repository identity and display their own branches; root/other terminals remain unchanged. GUI quit/reconnect preserves the created terminal through the existing Host. Do not claim worktrees isolate ports, processes, credentials or shared external services.

## 8. Validation and completion

Every behavioral task uses a production regression test, observed RED, minimal implementation, GREEN and review. Fixtures stay synthetic; Git integration tests use disposable repositories and HOME/config. Each phase runs `swift test`, `swift build`, `swift build --product MuxHavenMac`, localization checks and affected native interactions. Bridge changes also run the JavaScript suite; capture tooling changes use its documented disposable-HOME procedure. Update the native Xcode source inventory if new Swift files require it. Packaging changes run the app assembly test only after respecting running-bundle safeguards.

Reports separate automated checks, synthetic native measurements, exact real-provider evidence and physical keyboard/notification acceptance. Draft plans, passed unit tests and demos never close missing live acceptance. Installation, running Host replacement and release remain separate actions.

## 9. References and linked plans

- [Master implementation plan](../plans/2026-10-27-workspace-improvements.md)
- [Claude hooks](https://code.claude.com/docs/en/hooks): current reference, not proof of installed-version behavior.
- [Codex hooks](https://learn.chatgpt.com/docs/hooks) and [notify](https://learn.chatgpt.com/docs/config-file/config-advanced#notifications): hook trust and completion-only notify are distinct.
- [Git status](https://git-scm.com/docs/git-status), [Git diff](https://git-scm.com/docs/git-diff), [Git worktree](https://git-scm.com/docs/git-worktree): command and record-format references.
- [Foreground investigation](../reports/2026-10-27-foreground-responsiveness-investigation.md): historical runtime evidence with explicit limits.
- Comparative references: [cmux](https://github.com/manaflow-ai/cmux), [Paradev](https://github.com/ParadevAI/Paradev), [Aizen](https://github.com/vivy-company/aizen), [agent-deck](https://github.com/asheshgoplani/agent-deck), [WezTerm](https://wezterm.org/multiplexing.html). These inform interaction choices, not acceptance or code reuse.
