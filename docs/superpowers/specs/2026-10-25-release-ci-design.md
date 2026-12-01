# MuxHaven v0.1 Release CI

## Authorized outcome

The user authorized implementation and the first real v0.1.0 release on
2026-10-25 after reviewing the architecture in chat. This document records that
approved architecture and the subsequent constraints; it does not request a
second authorization for the same work.

> **Current policy update (2026-12-01):** MuxHaven is public. GitHub Actions uses
> GitHub-hosted runners only. `.github/workflows/ci.yml` runs pull-request,
> `main`-push and manual Linux portable/macOS Swift checks, and
> `.github/workflows/release.yml` is the only release entry point. It is manually
> dispatched by the repository owner from `main`, with owner-only reruns and one
> no-cancel concurrency group. Xcode Cloud, its workflow variables and the extra
> release PAT are retired. A real release is gated on both successful `ci.yml`
> jobs in the same attempt of the canonical `ci.yml` `push` run on `main` at the
> exact SHA (a later all-job rerun is eligible; jobs are not pooled across
> attempts), then archives on `macos-26` with Xcode 26.3. Historical reports
> remain historical evidence.

Produce a Developer ID signed, notarized DMG for macOS 26.0 and newer on arm64.
Use GitHub-hosted Linux runners for public portable CI, `macos-26` with an
explicitly selected Xcode 26.x for public Swift CI and the release archive, and
the workflow's automatic `GITHUB_TOKEN` for draft and publication. There is no
`macos-15` fallback, no self-hosted release runner and no Xcode Cloud dependency.
The deliverable is a conventional drag-to-Applications DMG for manual installs
and updates. The first successful published version was v0.1.0; the archived
v0.1.20 release is the current version floor.

## Version and source policy

- Accepted release tags match `^v0\.1\.(0|[1-9][0-9]*)$` exclusively.
- Select the next patch above every published, non-prerelease v0.1.x GitHub
  Release and the archived v0.1.20 floor. No matching release above the floor
  means v0.1.21. Increment only the patch; v0.1.99 is followed by v0.1.100. There
  is no major/minor override input.
- The archived v0.1.20 official asset used `CFBundleVersion` 59. v0.1.21 uses
  60, and each later patch adds one: `CFBundleVersion` is the patch number plus
  39. A resumed release keeps the build number bound to its tag.
- A single repository-wide concurrency group serializes releases without
  canceling a run already in progress.
- A real release requires both `Linux portable` and `macOS Swift` jobs to have
  succeeded in the same attempt of the canonical `.github/workflows/ci.yml`
  `push` run on `main` at the exact checked-out source SHA, before any tag or
  draft reservation is created. The attempt need not be the first: a later
  rerun in which both jobs run again and succeed is eligible, but jobs from
  different attempts are never combined. Pull-request runs, manual `ci.yml`
  dispatches, an older SHA or mixed attempts are not evidence. A later `main`
  commit does not silently become the candidate.
- Create an immutable, create-only release tag and a draft reservation on the
  selected source SHA. Publish only from that verified draft. Drafts and
  prereleases do not advance the published baseline, but every occupied canonical
  tag or draft reservation is skipped. A failed version is never reassigned to
  another SHA.
- Refuse to publish a version older than the latest published release or to
  reuse an occupied tag. Never move a tag, delete a published release or replace
  published assets.
- Resume an owned draft by its exact tag. Resume builds the original tested SHA,
  keeps the tag's version and build number and revalidates the original CI
  evidence. It preserves only attached assets whose bytes match the fresh build;
  `retry_failed_build` with the same tag removes the known draft assets before
  publishing a fresh set. It never creates a replacement tag, moves a tag or
  mutates published assets.
- Xcode Cloud is not involved. The release archive and its provenance are built
  by the `macos-26` release job from the exact checked-out SHA.

## Execution and credentials

The only release workflow is manually dispatched from trusted repository code.
Every dispatch and rerun must be triggered by the repository owner and must
target `refs/heads/main`; another ref or actor fails closed. The build job runs
on GitHub-hosted `macos-26` with Xcode 26.3. It does not rerun the repository
test suites, including Rust tests; setup verifies the pinned toolchain and
builds the locked Rust observation helper. A separate public `ci.yml` handles
`pull_request`, `push` to `main` and `workflow_dispatch` with read-only
`contents` permission, no secrets and no self-hosted labels. Fork PR code is
untrusted: use `pull_request`, never `pull_request_target`, and keep public CI
separate from release jobs.

The release build uses one protected GitHub Actions Environment named `release`,
restricted to deployment from `main`. Only the macOS build job receives its
secrets; the CI verification/orchestration path must not. Configure these five
values as Environment secrets, not repository secrets:

- `DEVELOPER_ID_P12_BASE64` — base64 of an encrypted `.p12` containing only the
  personal Developer ID Application certificate and private key.
- `DEVELOPER_ID_P12_PASSWORD` — the `.p12` password.
- `ASC_ISSUER_ID` — the Team App Store Connect API issuer ID.
- `ASC_KEY_ID` — the Team App Store Connect API key ID.
- `ASC_PRIVATE_KEY` — the Team API private key as raw PEM text, not base64 and
  not the binary `.p8` file.

Use a Team App Store Connect API key with notarization permission; an Individual
key is insufficient. Do not create repository-level copies of these secrets.
`GITHUB_TOKEN` is the release credential; no extra release PAT is needed. The
retired Cloud-only `ASC_PRIVATE_KEY_BASE64` and `RELEASE_GITHUB_TOKEN` values and
the `XCODE_CLOUD_*` repository variables must not be recreated.

`scripts/release/package-dmg.sh` consumes the archive. It validates the archive
and environment before unlocking signing material, imports the Developer ID
identity into a fresh temporary keychain, and removes the keychain and staged
private material on every exit. It signs nested code before the outer app,
notarizes the app and DMG with the Team API key, staples and verifies both, and
checks the mounted app. It never prints or persists secret material outside the
temporary keychain and private staging directory.

A real release publishes exactly `MuxHaven-0.1.PATCH-macOS-arm64.dmg`,
`release-manifest.json` and `SHA256SUMS`. The macOS build job uploads those
assets as the exact same-run Actions build artifact; a separate publication job
downloads and verifies that artifact before uploading the three assets to the
reserved draft with `GITHUB_TOKEN`. Actions artifacts on this public repository
are downloadable by signed-in users with read access, so the dry-run DMG and
this pre-publication build artifact are public intermediate outputs, not release
assets or release evidence. The manifest binds the repository, tag,
semantic version, source SHA, GitHub Actions release run/attempt, build number,
personal Team ID, architecture, minimum OS, app/DMG notarization submission IDs
and final DMG name, size and checksum. It does not contain CI evidence; the CI
gate is verified before reservation, and publication re-verifies the draft,
tag/source association and exact same-run build artifact. The release job rejects
missing/extra assets, inconsistent metadata, altered bytes or a
draft/tag/source mismatch, and publishes only after the archive, packaging and
downloaded-DMG checks all succeed.

A default-off boolean `dry_run` exercises the hosted archive, Developer ID
signing, app/DMG notarization, stapling and validation without the CI gate or any
reservation, tag, draft, release or asset mutation. It uses preview version
0.1.21 and build 60 regardless of the next real version and uploads only the DMG
as an Actions artifact. It creates no release and is not release evidence. The
signing and notary dry run has not been performed yet and must not be claimed
from static checks or a local build.

## Package and artifact contract

The signed application contains MuxHavenMac, `muxhaven-host`, `muxhaven-hook`,
the observation helper, the existing launch-agent plist and localized resource
bundle, where present in the approved source snapshot. Keep the stable bundle
identity `org.muxhaven.local.app` for the v0.1 series to preserve preferences and
retained-session namespaces. Do not silently change identifiers or add broad
entitlements.

Set `CFBundleShortVersionString` to the selected 0.1.patch and `CFBundleVersion`
to the patch-plus-39 build number. Validate the architecture and minimum OS of
every bundled executable and reject non-system external dynamic libraries. Sign
nested code before the outer app. Include an Applications link in
`MuxHaven-0.1.PATCH-macOS-arm64.dmg`.

Notarize and staple the app before packaging, then sign, notarize and staple the
final DMG so the installed app carries its own ticket. Require Accepted notary
results, strict signature verification, stapler validation and
Gatekeeper assessment before upload. Retain bounded
nonsecret notarization evidence.

Upload exactly the three final assets to the reserved GitHub draft. Never publish
directly from the build script or manually modify the draft's assets. Publish the
draft only after the entire hosted build and every byte check succeed on the
reserved source SHA.

## Manual update behavior

Replacing a running GUI or Host can invalidate executable identity and disrupt
sessions. The first-release instructions must explicitly require ending active
sessions and fully stopping the background Host before replacing the app.
An existing GUI's normal Quit is not assumed to stop the Host. Do not silently
kill live sessions as part of release packaging or acceptance. A richer update
UI is a separate product change; safe manual steps are required for v0.1.0.

## Verification and failure behavior

Behavioral tests cover version selection above the floor, build-number binding,
latest-version refusal, tag/draft collision, pagination, API errors, duplicate
dispatch, a missing/failed/wrong-SHA/mixed-attempt CI gate, immutable tag and
draft ownership, resume of the original SHA with partial upload progress,
manifest/checksum mismatch, extra or missing assets, and rejection of versions
outside v0.1.x or older than the latest release. The nonpublishing `dry_run`
must prove it performs no reservation or release mutation and uploads only the
DMG Actions artifact.

Use local Python/shell validation for orchestration, GitHub-hosted Linux CI for
portable checks, and `macos-26` for Swift build/test and the release archive. A
local or remote macOS run is not a merge condition for workflow- or
documentation-only changes, and a local ad-hoc build is not release evidence.

Missing credentials, unavailable Environment approval, signing/keychain denial,
failed CI evidence, absent artifacts or inaccessible accounts are explicit
blockers, never successful dry runs. Preserve the reserved draft/tag and report
the exact retry requirement. The workflow exposes `resume_tag` for the exact
reserved tag and, with it, `retry_failed_build` to remove only known draft assets
before publishing a fresh hosted build; do not invent other recovery inputs.
Success requires a real hosted release with a signed/stapled/notarized arm64
DMG, verified download integrity and a published GitHub Release.
Installation/update runtime acceptance is reported separately from CI completion.

## References

- https://docs.github.com/en/actions/deployment/targeting-different-environments/using-environments-for-deployment
- https://docs.github.com/en/actions/using-workflows/events-that-trigger-workflows#workflow_dispatch
- https://docs.github.com/en/actions/security-for-github-actions/security-guides/automatic-token-authentication
- https://docs.github.com/en/rest/actions/workflow-runs
- https://developer.apple.com/documentation/security/customizing-the-notarization-workflow
