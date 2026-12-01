# Host Harness Discovery Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Correct the proven launchd Host discovery failure, verify automatic startup of OpenCode, Claude Code and Codex, then publish v0.1.1 through the existing release CI.

**Architecture:** Keep PTY ownership in the independent Host. The field report establishes slow nvm initialization exceeding five seconds and incorrect failure caching. Use a bounded 15-second resolver with classified outcomes and retryable transient failures. Package Interactive scheduling for user-requested terminals and validate the actual archived LaunchAgent. Treat its target-Mac causal contribution separately from the confirmed deadline failure.

**Tech Stack:** Swift 6.2, Swift Testing, Python standard library, launchd/ServiceManagement, tokyo-s2 and Xcode Cloud.

**Spec:** ../reports/2026-10-25-host-harness-discovery.md

## Global Constraints

- Native build/test, signing, notarization and packaging execute only in Xcode Cloud.
- GitHub release orchestration uses the existing tokyo-s2 runner, 1 CPU / 1 GiB.
- v0.1.1 is macOS 26.0+ and arm64 only, signed by personal Developer ID XD63JV858G.
- Preserve live sessions, the original checkout and immutable published v0.1.0.
- Never automatically unregister a running service. Any maintenance refresh must require explicit user confirmation that background terminals will end; do not execute it as part of this development session.
- Do not infer actual harness execution solely from successful PTY allocation.

## Review Focus

- Packaged resource policy differs from the edited source template: inspect the archived plist.
- Existing enabled registration retains the prior service policy: verify the installed job and document a safe idle update.
- A harness is allocated but never executes after shell initialization: require a fake executable invocation marker.
- Fresh discovery fails while a cached successful result hides it: isolate the Host and use a new environment for each case.
- Cleanup or cancellation reaches another Host/session: unique namespace, owned Process and private working directory only.

### Task 1: Establish the target cause

**Files:** scripts/diagnostics/host-harness-probe.py; investigation report.

- [x] Collect uninstrumented terminal, detached-shell, real Host and controlled Host evidence.
- [x] Trace startup stages: real .zprofile takes 2.447655 seconds, .zshrc remains pending until the five-second kill.
- [x] Complete onsite reversible controls; taskpolicy -B did not establish a changed launchd clamp, while independent controls showed a 3.74x cost.
- [x] Record the confirmed initialization/deadline/cache cause and distinguish scheduling inference.

### Task 2: Guard the distributed Host policy

**Files:** scripts/release/tests/test_cloud_upload.py; scripts/release/cloud-upload.py; ci_scripts/cloud-upload.py; scripts/app/MuxHavenHost.plist.

**Interfaces:** Existing inspect_app(app, env, head, distribution=False) must read the actual Contents/Library/LaunchAgents/MuxHavenHost.plist. Its distribution contract requires interactive scheduling for user-requested terminals.

- [x] Write an archive fixture test that accepts Interactive, then mutates the packaged policy to Background, Standard and missing and expects refusal.
- [x] Run the Python test and observe failure because inspect_app currently accepts every wrong policy.
- [x] Set ProcessType=Interactive for user-requested terminals and enforce the archived policy; do not claim this alone repairs the confirmed timeout/cache failure.
- [x] Classify discovery failures, extend the bounded initialization budget, retain cache only for success/proven absence, and keep GUI failures retryable.
- [x] Provide an explicit maintenance refresh and recognize old Host discovery capability without interrupting existing sessions.
- [x] Run the focused test and full Python release suite; inspect all failures.
- [x] Review the registration/update path; never add an unconditional unregister.

### Task 3: Verify all three automatic startup paths in Cloud

**Files:** Packages/MuxHavenHost/Tests/MuxHavenHostTests/HostServiceProcessTests.swift.

**Interface:** Parameterized independentExecutableAutomaticallyStartsHarnessFromLoginProfile(kind: HarnessKind) starts the built muxhaven-host with a unique namespace, private storage, null standard descriptors and cwd /. Synthetic .zshrc adds only the private fixture bin directory.

- [x] Add three real RPC/PTY cases using fake executables that publish a private invocation marker and wait.
- [x] Require successful create, lookup/profile initialization and actual invocation; terminate only the owned terminal and stop only the private Host.
- [x] Run native build/full Swift suite in Cloud. Keep launchd resource-policy evidence separate from a Host started through Process().
- [x] Independently review the full patch, including cleanup and migration limitations.

### Task 4: Release v0.1.1

**Files:** release runbook and investigation report.

- [x] Validate the final candidate before reserving the immutable v0.1.1 source.
- [x] Merge the reviewed fix and dispatch the existing manual release workflow once per verified source; the first run failed before reservation and a test-only repair preceded the final run.
- [x] Require all Cloud actions, app/DMG signing, notarization/stapling and downloaded-byte verification before publication.
- [x] Download the published release and independently verify hashes, identity, architecture, minimum OS and actual packaged service policy read-only.
- [x] Confirm the affected Mac's installed policy and automatic startup of all three harnesses; field evidence confirms 6/6 real executions, maintenance cancellation/transition and original record retention. TUI/hook/backend-lifetime limits are recorded separately.
