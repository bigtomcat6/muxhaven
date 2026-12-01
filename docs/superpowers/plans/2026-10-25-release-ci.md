# MuxHaven v0.1 Release CI Implementation Plan

> **For agentic workers:** Use executing-plans for coordination; the user's
> standing request authorizes parallel independent implementation and review.

**Goal:** Run the first real signed/notarized macOS 26+ arm64 v0.1.0 DMG release.

**Architecture:** Tokyo reserves a patch version and exact source tag, then
starts/polls Xcode Cloud. Cloud archives the app and uploads verified distribution
assets to the draft; Tokyo independently validates them before publishing.

**Tech Stack:** Python 3.9+, Bash, GitHub Actions/REST, App Store Connect REST,
Xcode 26.3, Swift 6.2, Developer ID, notarytool, hdiutil.

**Spec:** docs/superpowers/specs/2026-10-25-release-ci-design.md

## Global Constraints

- Only tokyo-s2 self-hosted runner and Xcode Cloud for CI; no hosted fallback.
- Release tags exclusively v0.1.x; first release v0.1.0, numeric patch increments.
- macOS 26.0+, arm64 only, personal Developer ID Team XD63JV858G.
- Preserve dirty original workspace and all unrelated remote/server resources.
- Never print/export credentials into logs, source or distribution assets.

## Review Focus

- Published backports/drafts/prereleases must not select an incorrect patch.
- An interrupted reservation may only resume on the exact same source commit.
- An API timeout after build POST must not start a duplicate paid Cloud build.
- A successful run from another SHA or skipped required action must not publish.
- A valid-looking manifest with altered DMG bytes must fail integrity validation.

### Task 1: Release reservation and orchestration

**Files:** scripts/release/release.py; scripts/release/tests/test_release.py;
.github/workflows/release.yml.

**Interfaces:** CLI prepare/start/wait/publish; release-state.json carries tag,
source SHA and Cloud build ID; release-manifest.json is the Cloud/Tokyo contract.

- [ ] Write behavioral tests with literal next-version expectations, retry/tag
  collisions, API pagination/errors, SHA/action failures and manifest integrity.
- [ ] Run tests red, implement minimal standard-library Python orchestration,
  and run the complete release test suite green.
- [ ] Add manually dispatched single-job workflow using only exact Tokyo labels,
  noncanceling concurrency and bounded timeout, least required permissions.
- [ ] Check YAML/shell syntax and commit only task-owned files.

### Task 2: Native Cloud release project

**Files:** release/MuxHaven.xcodeproj; release/project.yml; release/Info.plist;
release/MuxHaven.xcodeproj/xcshareddata/xcschemes/MuxHavenRelease.xcscheme;
Package.swift where library products are needed.

**Interfaces:** shared MuxHavenRelease archive scheme emits standard app bundle
with existing resource/helper paths; macOS 26.0, arm64 and personal team fixed.

- [ ] Create Xcode wrapper using native app/helper targets and existing local
  package/library source boundaries, automatic signing and explicit archive paths.
- [ ] Preserve localizable resources, app icon, Host launch agent and Hook layout.
- [ ] Verify project parsing/settings/scheme without doing a local release build;
  add/run Cloud package build/tests and archive checks.
- [ ] Commit task-owned project files; native correctness remains Cloud-gated.

### Task 3: Signing, notarization and DMG upload

**Files:** ci_scripts/ci_post_clone.sh; ci_scripts/ci_post_xcodebuild.sh;
scripts/release/package-dmg.sh; scripts/release/cloud-upload.py.

**Interfaces:** consume CI_ARCHIVE_PATH/CI_COMMIT/CI_BUILD_ID, immutable source
tag and secret signing/notary/upload credentials; emit exact three draft assets
described by Task 1's manifest contract.

- [ ] Validate Cloud identity/archive action, version range and exact source.
- [ ] Import .p12 into temporary keychain; sign nested helpers/app, timestamp,
  harden, notarize/staple app, create/sign/notarize/staple DMG and assess trust.
- [ ] Upload immutable DMG/checksums/manifest to the existing same-SHA draft,
  never publish; clean temporary keys/files on every exit.
- [ ] Test refusal/metadata/upload boundaries, inspect shell syntax, and commit.

### Task 4: External configuration and first real release

**Files:** docs/runbooks/release.md; docs/superpowers/reports/2026-10-25-release-ci.md.

- [ ] Confirm intended source snapshot and commit it in the isolated branch.
- [ ] Inspect manager version/status and existing runner image/credential
  references, create only the dedicated MuxHaven profile, then verify/start it.
- [ ] Onboard MuxHaven in Xcode Cloud with personal team, shared Archive scheme,
  fixed toolchain and manual-only triggers; configure required secrets privately.
- [ ] Run independent whole-change review and resolve substantive findings.
- [ ] Push/merge the reviewed implementation; dispatch v0.1.0 through Tokyo.
- [ ] Follow Cloud build, diagnose actual failures and rerun the same reservation
  until a valid DMG is published or a concrete external blocker requires input.
- [ ] Record real run/build/release IDs and validation evidence; distinguish
  native CI results from runtime installation/update acceptance.
