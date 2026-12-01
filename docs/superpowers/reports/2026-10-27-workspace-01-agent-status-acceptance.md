# Agent status and attention acceptance

**Status: PARTIAL — automated compatibility work is green on the frozen candidate after independent
validation; provider correlation, Codex enhanced status, runtime identity, live provider,
notification/IME and physical acceptance remain OPEN.**

This report records what the status implementation does today, which claims are automated-only, and
which required gates are still open. It is not a phase or release acceptance. A unit test, a focused
filter or a synthetic fixture never closes a provider, notification or physical-input gate.

## 1. Source identity

- Branch: `feat/workspace-improvements-execution`.
- Committed source revision: `552092f7851a3db007a3979e5e369b8143fd811c` (`feat(status): explain
  attention and observed capabilities`), on top of `0472e69` (captured Claude file permissions) and
  `745b9d3` (approved input documents).
- The working tree also carries an uncommitted delta: the reviewed baseline repair (launch
  environment scrubbing, cooperative-executor-safe locator lookup, complete-record readiness and
  router teardown fixtures) plus the status revision/compatibility work in this report and the S3
  gate report. Executing bundles therefore do not equal `552092f` alone.
- Frozen candidate validated in §3.1: `552092f7851a3db007a3979e5e369b8143fd811c` plus that
  uncommitted delta, `git diff` SHA-256
  `d90ac620de6ccd6b707ab1df793162628aa5e5b0018784587bb310d898878c5a`. The validator's own record
  pins this report at SHA-256
  `e935de17ae4340bfe6ce0d799ac9bd08a89f7f88565dddabd20c670369d6f5c3`; this report has since been
  revised in documentation-only rounds. The S3 gate report is unchanged from the validated candidate,
  and no production, test or resource file changed in any documentation round.
- The App and background Host actually running on this machine were not identified or used as test
  fixtures. Runtime App/Host source identities are **UNVERIFIED**, so no result here describes an
  executing build; the packaged bundle in §3.1 is a built artifact, not a running acceptance target.

## 2. Implemented and automated

### 2.1 Captured Claude file requests (S1)

`ClaudeCodeAdapter` accepts the captured `PermissionRequest` shapes for Bash, Write and Edit with
strict field, type, suggestion and 65,536-byte validation; malformed, unknown-tool and
unknown-suggestion payloads emit no accepted request. A request produces `.status(.inputRequested)`
with its own `HarnessSessionID` and no outcome, so it cannot complete a turn. Rejection and tool
completion are still not inferred: `PostToolUse`/`PostToolUseFailure`/`PermissionDenied` do not
produce a result or a completed attention transition.

### 2.2 Structural attention and capability explanation (S2)

`StatusEvidence.permissionTool` and `StatusEvidence.transport` are optional, so older catalogues
decode with both absent. The adapter normalizes only known tool categories; the status popover and
sidebar show a structural summary (shell command / write file / edit file / generic tool) with no
command text, file paths, file contents or prompts. `Strings.capabilitySummary` reports the
capabilities an adapter actually observes, keeps completion-only Codex visible as limited, and marks
unknown future capability bits as unsupported rather than assumed.

### 2.3 Status revision and compatibility (S4)

- `RuntimeBuildIdentity.currentStatusRevision` is **4** (the next revision after the integrated
  baseline's 3). The Host wire `version` stays 1, `discoveryRevision` stays 1 and
  `openCodeLaunchRevision` stays 2: only the status implementation revision moved, and no running
  Host is replaced.
- Old catalogues keep decoding without invented detail, and the two covered paths prove different
  things. In Core, a pre-S2 catalogue payload round-trips through `RetainedSession` with its status,
  attention sequence and previous turn result intact, while absent `permissionTool`/`transport`
  fields read as `nil` and re-encoding adds no source discriminator. Over the Host catalogue/RPC
  path, a legacy record stored through `SessionStore` and served by `HostRPCServer` to
  `RemoteTerminalHost` still lists with its evidence source, attention sequence and absent optional
  evidence fields. That RPC fixture holds no previous result, so it evidences compatibility of the
  served status metadata rather than result survival over RPC; result preservation rests on the
  Core round-trip test above.
- New Host / old GUI compatibility: the serialized `StatusEvidence.Source` and
  `StatusEvidence.Reason` vocabularies are unchanged and no new source discriminator is added; the
  optional fields are additive, so a client that does not know them ignores them.
- New GUI / older Host visibility: the status popover explains, next to the observed capabilities, that
  the running Host cannot report permission or capability detail and names the existing
  **Update Background Host** action. The Settings page keeps its existing older/unknown status text
  and explicit update button. Nothing restarts or replaces the Host automatically, and normal
  terminal, control and navigation behavior is unchanged.

### 2.4 Late-completion correlation: unsupported, gate OPEN

Provider turn correlation is **not verified**, so it is not implemented. The sanitized 2026-10-20
report's `PostToolUse` evidence does not carry a prompt identity shared with the permission request,
and the 2026-10-24 capture's four `prompt_id` values in one session do not establish that a late
completion and a newer request belong to different turns. Internal launch/session generations reject
obsolete internal work; they are not provider turn IDs and are never used as if they identified a
provider turn.

Instead, the affected observed capabilities explain the limit: the status popover shows "A late
completion from an earlier request cannot be matched to the current turn" for the Claude paths that
report both permission requests and outcomes, and for Codex's observed completion-only path. This is
not a claim that every provider is unsupported, and it is not a claim that OpenCode correlation is
solved. The conditional `delayedOldConclusionPreservesCurrentTurn` test from the plan was **not**
written, because it would need fabricated correlated fixtures; that acceptance gate stays OPEN.

### 2.5 Preserved behavior

Earlier results stay historical: a permission request does not delete the previous turn result, and a
completed result is kept as `lastTurnResult` separately from current activity. Attention sequence,
monitoring state and capability sets keep their existing semantics.

Replay and cross-session protection are narrower than a general guarantee. This wording follows the
[corrected evidence-gate report](2026-10-27-codex-hook-support.md) and the reviewed
`TerminalStatusTracker` behaviour:

- Replay suppression covers only an immediately repeated identical outcome in the same
  tracker/binding. The tracker remembers a single `lastOutcome`, so a re-delivered A after an
  intervening B is treated as a new result: A → B → delayed A can apply again, producing a new
  `lastTurnResult` and a new `since` transition (subject to `NotificationPolicy` coalescing). The
  slot also clears on rebind and on a new tracker, so the same identity after a rebind or relaunch is
  likewise not suppressed. Whether reordered cross-transport delivery is suppressed is **not
  established**; it is not claimed here.
- Suppression covers only that status signal. `CodexAdapter` emits a status plus a separate
  `.evidence` signal per payload, and the tracker applies `.evidence` unconditionally, so a payload
  whose outcome is ignored as a replay can still update evidence and its `observedAt`.
- Rejecting another session's outcome assumes a current binding. Once a session is bound, an
  outcome carrying a different session is dropped, and an unattributed status is dropped too. An
  unbound tracker has no such reference: a status-bearing signal may establish the binding it
  arrives with. The wrong-session claims below therefore hold in the bound state exercised by the
  automated fixtures, not for a tracker that is still unbound.

Within those limits, the covered cases are: a repeated identical completion changing neither current
state, `lastTurnResult` nor attention; and, with a current binding in place, a late completion from
the previous conversation not becoming the new conversation's result.

## 3. Automated evidence in this execution

Run from the repository root with focused filters only; these are the S4 checks and they do not
replace the full suite, builds or live acceptance.

| Filter scope | Result |
| --- | --- |
| `HostRPCTests`, `RuntimeIdentityTests`, `StatusCompatibilityTests`, `TerminalStatusRouterTests`, `TerminalStatusTrackerTests`, `AdapterOutcomeIdentityTests`, `NotificationPolicyTests`, `AttentionSummaryTests` | 129 tests in 19 suites pass |
| `BackgroundHostUpdateTests`, `LocalizationTests`, `ClaudeCodeAdapterTests`, `ClaudeFilePermissionTests`, `Round4ClaudeAdapterTests`, `HarnessFixturePrivacyTests`, `AttentionEvidenceTests`, `CodexAdapterTests`, `OpenCodeV2LaunchTests`, `HostDiscoveryCompatibilityTests` | pass in the same combined focused run |
| `git diff --check` | clean |

Observed RED before implementation: the revision test failed because the status revision was still 3
(three expectations), and the new GUI limitation/correlation helpers did not exist. Both were fixed
by the minimal changes described above, and the same filters then passed.

These focused filters are what the S4 implementation executed itself. They were not, and are not,
a substitute for the full suite, the builds or live acceptance.

### 3.1 Final independent validation (attributed)

A separate validation dispatch ran the full automated subset once, sequentially, against the frozen
candidate described in §1. Its record is
`.superpowers/sdd/2026-10-27-workspace-improvements/final-phase-01-independent-validation.md`
(ignored local evidence, not a portable committed artifact). The results below are attributed to that
run; this documentation round did not re-execute any of them.

| Check | Result |
| --- | --- |
| `swift test` (default parallel) | rc 0 — 817 tests, 100 suites, 0 failures |
| `swift test --no-parallel` (serial) | rc 0 — 817 tests, 100 suites, 0 failures |
| `swift build` | rc 0 — build complete, 0 warnings |
| `swift build --product MuxHavenMac` | rc 0 — build complete, 0 warnings |
| `python3 -B -m unittest … test_native_project.py -v` | rc 0 — 1 test OK (native project inventory) |
| `git diff --check` | rc 0 — empty output |
| `bash scripts/app/test-build-app.sh` | rc 0 — PASS, 0 FAIL (guarded local non-installed assembly) |

Per-target counts were identical in both suite runs: MuxHavenMacTests 138, MuxHavenIngressTests 31,
MuxHavenHostTests 525, MuxHavenCoreTests 123 — 817 in total. Each log also re-prints the
`Canonical terminal memory budget` child-process summary (`1 test in 1 suite`); that line is a
re-print, not an extra target, and is excluded from the total.

Both builds were already up to date, so incremental compilation emitted no warnings. Packaging
repackaging produced three unique warnings, all pre-existing in files this candidate does not change:
`OpenCodeVersionProbe.swift:49` (`posix_spawn_file_actions_addchdir_np` deprecated in macOS 26.0),
`SessionOrderDrop.swift:68` and `SidebarProjectHeader.swift:72` (weak versus implicit strong capture).
No warning originates in the revision, compatibility, RPC, localization or test changes.

One test skipped identically in both runs:
`nativeResumeAndConfigSurviveHostLoss()` — "Requires an isolated native OpenCode fixture". The cause
is environmental: no isolated OpenCode fixture was provisioned and no provider setup was authorized.
A skip is **not** a pass, so OpenCode native acceptance stays OPEN.

Packaging assembled `build/MuxHaven.app` in place without installing, launching or registering
anything, under the running-bundle guard documented in the build script and `AGENTS.md`. Both locale
tables were byte-identical to the working-tree sources, the helper carried no UI framework linkage,
`codesign --verify --deep --strict` passed, the relocated copy and owner `Strings` resolution checks
passed, and no install directory, LaunchAgent or scratch directory was left behind. This evidences
the built artifact only; it is not executing-runtime acceptance, and no runtime App/Host identity was
established.

Inherited S1/S2 evidence (its own RED/GREEN and the baseline repair's focused runs) belongs to those
earlier tasks and is quoted, not re-derived, here. The full-suite, build, inventory and packaging
results in §3.1 are attributed to the independent validation above; the focused filters in §3 are the
ones the S4 implementation produced.

## 4. Open gates

1. **Provider correlation — OPEN.** No stable cross-event provider identity has been verified, so the
   delayed-completion guarantee is unimplemented and unclaimed. `swift test` coverage of the tracker
   does not change this.
2. **Codex enhanced status — BLOCKED/OPEN.** See
   [the hook support report](2026-10-27-codex-hook-support.md). Notify stays completion-only; hooks,
   trust, per-launch additive configuration, event identities and coexistence are unverified.
3. **Real-provider delivery — OPEN.** No provider session was run. Actual pending
   Write/Edit/Bash delivery, allow-once, deny, interruption, clear/session switch and
   background-notification click remain unverified, as do denial and late-completion behavior against
   a real harness.
4. **Notification and physical input — OPEN.** macOS notification display/click/mute and Sogou/Apple
   Pinyin behavior after notification navigation need an in-person run.
5. **Runtime identity — UNVERIFIED.** The executing App/Host builds were not identified. The
   independent validation tested the built bundle, not a running App or Host, so older-Host
   limitation behavior remains covered by automated string/model tests only.
6. **OpenCode v1/v2 native acceptance — OPEN.** Unchanged by this work; the isolated-fixture test
   skipped in final validation, which is not a pass. See the existing v2 compatibility acceptance
   report.
7. **Full-suite/build/packaging validation — CLOSED for the automated subset** by the independent
   validation in §3.1 on the frozen candidate. This closes no provider, runtime, notification, IME or
   physical gate.

Phase 1 overall therefore remains **PARTIAL / OPEN** even though the automated subset is green. A
single passing full run is one observation, not a reliability claim: the previously recorded
intermittent parallel failures and reconnect RED history are retained, and the old native and probe
fixture leftovers noted by the validator were left unclaimed and unmodified. S3 and the other
workspace phases are unaffected by this report.
