# MuxHaven v0.1 Release CI

## Authorized outcome

The user authorized implementation and the first real v0.1.0 release on
2026-10-25 after reviewing the architecture in chat. This document records that
approved architecture and the subsequent constraints; it does not request a
second authorization for the same work.

> **Current policy update (2026-12-01):** MuxHaven is public. GitHub Actions
> uses GitHub-hosted runners only. `.github/workflows/ci.yml` runs pull-request,
> `main`-push and manual Linux portable/macOS Swift checks, and
> `.github/workflows/release.yml` runs release orchestration on `ubuntu-latest`.
> The original tokyo-s2 self-hosted-runner requirement is superseded. Releases
> remain manual, owner/default-branch gated and separate from public CI.

Produce a Developer ID signed, notarized DMG for macOS 26.0 and newer on arm64.
Use GitHub-hosted Linux runners for orchestration and public portable CI,
`macos-26` with an explicitly selected Xcode 26.x for public Swift CI, and Xcode
Cloud for native release execution. There is no `macos-15` fallback. Never use
a self-hosted runner for a public-repository workflow or a local build as
release evidence.
The deliverable is a conventional drag-to-Applications DMG for manual installs
and updates. The first successful published version must be v0.1.0.

## Version and source policy

- Accepted release tags match `^v0\.1\.(0|[1-9][0-9]*)$` exclusively.
- Select the greatest numeric patch among published, non-prerelease v0.1.x
  GitHub Releases; no matching releases means v0.1.0. Increment only the patch.
  v0.1.99 is followed by v0.1.100. There is no major/minor override input.
- A single repository-wide concurrency group serializes releases without
  canceling a run already in progress.
- Create a draft reservation and immutable release tag on the exact selected
  source SHA. A failed build does not publish a release or advance the published
  baseline. Retry may reuse a draft/tag only for the same SHA; a conflicting
  reservation fails closed and is never overwritten or deleted automatically.
  Explicit failed-build retry may remove only the three known assets from the
  owned same-SHA draft after confirming the prior Cloud build is terminal and
  unsuccessful; it never deletes a tag, draft or published release.
- Xcode Cloud builds the reserved tag. Verify the actual built source SHA,
  required action results, workflow identity and successful terminal build state
  before publishing. No retry of an ambiguously completed build-start POST.
- A complete committed application source is required; do not silently publish
  unrelated uncommitted work. The original working directory remains intact.

## Execution and credentials

The only release workflow is manually dispatched from trusted repository code.
Both release jobs use GitHub-hosted `ubuntu-latest`; there is no self-hosted
runner. A separate public `ci.yml` handles `pull_request`, `push` to `main` and
`workflow_dispatch` with read-only `contents` permission, no secrets and no
self-hosted labels. Fork PR code is untrusted: use `pull_request`, never
`pull_request_target`, and keep public CI separate from release jobs.

The release job executes Python orchestration and checksum verification, not
Swift, codesign, hdiutil or stapler. It starts the manually triggered Xcode
Cloud workflow through App Store Connect, waits with bounded polling, validates
the successful build and manifest/assets, and publishes the draft release only
last.

Xcode Cloud owns all native build/test/archive/sign/package/notarize operations.
Add a persistent Xcode project and shared Archive scheme around the existing
SwiftPM source, preserving package boundaries, resources, Hook and Host layout.
Pin Xcode 26.3, macOS deployment target 26.0 and arm64 throughout the release.
Automatic app signing is enabled for Cloud onboarding. Release packaging uses
the user's personal Developer ID Application identity, Team XD63JV858G, with
secure timestamps and hardened runtime. Do not use the separate company identity.

Cloud-managed signing identities cannot be used directly by codesign for DMGs.
Supply the ordinary Developer ID Application certificate/private key as an
encrypted .p12 via Cloud secret environment variables. Import it into a fresh
temporary keychain, clean up on all exits, and never print secret values or
persist secret material in Git, artifacts or the release job workspace. Use a
Team App Store Connect API key for notarization; it is distinct from the signing
identity.
Restrict Cloud workflow editing and automatic triggers. The only release
trigger is the release job's API call, avoiding duplicate builds. Public
`ci.yml` events never start Cloud or create a release.

## Package and artifact contract

The signed application contains MuxHavenMac, muxhaven-host, muxhaven-hook, the
existing launch-agent plist and localized resource bundle, where present in the
approved source snapshot. Keep the stable bundle identity org.muxhaven.local.app
for the first release to preserve preferences and retained-session namespaces.
Do not silently change identifiers or add broad entitlements.

Set CFBundleShortVersionString to the selected 0.1.patch; use a positive,
monotonically increasing build number. Validate the architectures and minimum
OS of every bundled executable and reject non-system external dynamic libraries.
Sign nested code before the outer app. Include an Applications link in
`MuxHaven-0.1.PATCH-macOS-arm64.dmg`.

Notarize and staple the app before packaging, then sign, notarize and staple the
final DMG so the installed app carries its own ticket. Require Accepted notary
results, strict signature verification, stapler validation and Gatekeeper
assessment before upload. Retain bounded nonsecret notarization evidence.

Custom Cloud script files are not retained as native downloadable artifacts.
Upload the final DMG, SHA256SUMS and release-manifest.json to the reserved GitHub
draft. Cloud uses a narrowly scoped repository release credential stored only as
a Cloud secret. Never publish directly from the build script. The manifest
binds tag, semantic version, source SHA, Cloud build/workflow IDs, architecture,
minimum OS, team ID, notary submission IDs and final file size/checksum.
The release job rejects missing/extra assets, inconsistent metadata or altered
bytes and publishes only after the entire Cloud run succeeds on the reserved
source SHA.

## Manual update behavior

Replacing a running GUI or Host can invalidate executable identity and disrupt
sessions. The first-release instructions must explicitly require ending active
sessions and fully stopping the background Host before replacing the app.
An existing GUI's normal Quit is not assumed to stop the Host. Do not silently
kill live sessions as part of release packaging or acceptance. A richer update
UI is a separate product change; safe manual steps are required for v0.1.0.

## Verification and failure behavior

Behavioral tests cover version selection, draft/tag collision, pagination,
API errors, duplicate-start prevention, wrong source SHA/action results,
timeouts, manifest/checksum mismatch and rejection of versions outside v0.1.x.
Use local Python/shell validation for orchestration, GitHub-hosted Linux CI for
portable checks, `macos-26` for Swift build/test, and Xcode Cloud for all native
release build and test evidence. A local or remote macOS run is not a merge
condition for workflow- or documentation-only changes.

Missing credentials, unavailable onboarding, signing/keychain denial, absent
artifacts or inaccessible accounts are explicit blockers, never successful dry
runs. Preserve the reserved draft/tag and report exact retry requirements.
Success requires a real v0.1.0 Cloud build, signed/stapled/notarized arm64 DMG,
download integrity check, and a published GitHub Release. Installation/update
runtime acceptance is reported separately from CI completion.

## References

- https://developer.apple.com/documentation/xcode/writing-custom-build-scripts
- https://developer.apple.com/documentation/xcode/environment-variable-reference
- https://developer.apple.com/documentation/xcode/setting-up-your-project-to-use-xcode-cloud
- https://developer.apple.com/documentation/security/customizing-the-notarization-workflow
- https://developer.apple.com/forums/thread/799215
