# Manual macOS DMG releases

## Supported release policy

Release only v0.1.x, macOS 26.0 or newer, Apple Silicon arm64. There is no Intel
or Universal DMG and no major/minor version override. The next patch is selected
numerically from published stable v0.1.x GitHub Releases. Drafts and prereleases
do not advance the published baseline, but every occupied canonical tag or draft
reservation is skipped. Failed versions are never reassigned to another SHA.

The archived v0.1.20 release is the version floor. Its official asset used
`CFBundleVersion` 59. Starting with v0.1.21, the official asset uses
`CFBundleVersion` 60, and each later patch adds one: `CFBundleVersion` is the
patch number plus 39. A resumed release keeps the build number bound to its
immutable tag.

The next tag must be greater than every published stable v0.1.x release and the
archived floor. The workflow refuses to publish a version older than the latest
published release or to reuse an occupied tag. A version tag is immutable and
create-only. Never move a tag, delete a published release or replace published
assets.

The release workflow is `release.yml`, manually dispatched by the repository
owner from `refs/heads/main`. Every rerun must also be triggered by the owner.
There is one repository-wide release concurrency group with cancellation
disabled, so a later dispatch waits instead of canceling a release in progress.
`.github/workflows/ci.yml` remains the only automatic pull-request, `main`-push
and manual check workflow; it never receives release secrets and cannot create a
tag or publish a release. Agents retain local regression testing under
AGENTS.md.

## One-time external setup

1. No self-hosted runner setup is required. The public repository uses
   GitHub-hosted runners only. Public CI uses GitHub-hosted Linux and the
   standard arm64 `xcode-27` image; the release build uses the same `xcode-27`
   image with its preinstalled Xcode 27.2 build 27B52. Selecting that Xcode
   needs no download, credential or extra provisioning step. Do not register
   a self-hosted runner for this repository.
2. Create the protected GitHub Actions Environment named `release` declared by
   `release.yml` for the release build, and restrict its deployment branches to
   `main`. Only the macOS build job uses this Environment; the CI verification
   and orchestration path must not receive its secrets.
3. Add these as **Environment secrets**, not repository secrets, without pasting
   values in issues, pull requests, shell history or chat:
   - `DEVELOPER_ID_P12_BASE64`: base64 of an encrypted `.p12` containing only
     the personal Developer ID Application certificate and its private key.
   - `DEVELOPER_ID_P12_PASSWORD`: the `.p12` password.
   - `ASC_ISSUER_ID`: the Team App Store Connect API issuer ID.
   - `ASC_KEY_ID`: the Team App Store Connect API key ID.
   - `ASC_PRIVATE_KEY`: the Team API private key as raw PEM text, not base64 and
     not the binary `.p8` file.
   Use a Team App Store Connect API key with permission to submit notarization;
   an Individual API key is insufficient for notarytool. Never print, persist or
   commit secret values or the signing certificate/private key.
4. Export only the personal Developer ID Application identity, including its
   private key, into the encrypted `.p12`. Do not export unrelated identities
   and do not use the separate company identity.
5. Export the Team API private key as raw PEM for `ASC_PRIVATE_KEY`. This single
   raw value replaces the former Cloud-only `ASC_PRIVATE_KEY_BASE64` transport.
6. The reserve and publish jobs use the workflow's automatic `GITHUB_TOKEN` with
   `contents: write` to create and publish the draft. Do not create or store an
   extra release PAT. `GITHUB_TOKEN` is scoped to the repository and the
   workflow run.

Xcode Cloud, its workflow UUID variables (`XCODE_CLOUD_WORKFLOW_ID`,
`XCODE_CLOUD_PREFLIGHT_WORKFLOW_ID`), `ASC_PRIVATE_KEY_BASE64`,
`RELEASE_GITHUB_TOKEN`, the extra release PAT and the former Cloud secret
environment are retired. Do not recreate them or add repository-level copies of
the five Environment secrets.

Cloud-managed signing is no longer used. `scripts/release/package-dmg.sh`
imports the Developer ID identity into a fresh temporary keychain, signs only
from that keychain and removes the keychain and staged private material on every
exit. Neither the `.p12` nor its private key belongs in the release workspace,
Git history, artifacts or logs.

## Release gate and source

A real release has no separate native preflight workflow. Before creating any
version tag or draft reservation, the workflow requires exactly one canonical
`.github/workflows/ci.yml` `push` run on `main` at the dispatch's exact source
SHA, with both `Linux portable` and `macOS Swift` successful in the same attempt
of that run. The attempt need not be the first: a later rerun in which both jobs
run again and succeed is eligible, but jobs from different attempts are never
combined. Pull-request runs, manual `ci.yml` dispatches, an older run or an
older SHA cannot substitute for that evidence. If `main` advances, the previous
run no longer qualifies.

After that gate passes, the release job selects the next unoccupied version,
creates its immutable create-only tag and verifies the source again before
archiving. It checks out the dispatch SHA, not a later `main` tip. A complete
committed source is required; uncommitted work is never silently published.

The GitHub-hosted `xcode-27` image with its exact Xcode 27.2 build 27B52
archives `MuxHavenRelease.xcworkspace` using the shared `MuxHavenRelease`
scheme. Distribution scripts reject an archive from any other source SHA, tag,
architecture or minimum OS, and `scripts/release/artifact.py validate-toolchain`
rejects any other Xcode version/build or macOS major.

The release build does not rerun the repository test suites, including Rust
tests. The protected `scripts/release/prepare-build.sh` setup step verifies the
pinned toolchain and builds the locked Rust observation helper; the gate's CI
jobs and local regression checks remain the test evidence.

## Start a release

Merge the reviewed application and release implementation into `main`, wait for
both `ci.yml` jobs to succeed in the same attempt of that push run, then
dispatch from `main`:

```sh
gh workflow run release.yml --repo bigtomcat6/muxhaven --ref main
```

Do not create a release tag manually. A single dispatch completes these stages:

1. Validate that the trigger is the repository owner and the ref is
   `refs/heads/main`, then re-read the same attempt of the exact `ci.yml` `push`
   run and require both `Linux portable` and `macOS Swift` to be successful at
   the checked-out SHA.
2. Select the next unoccupied v0.1.x version and its build number, then create
   its immutable create-only tag and draft reservation at the exact source SHA.
   The reservation binds the tag, version, build number, source SHA and release
   run identity; publication re-verifies the draft, immutable tag/source
   association and exact same-run build artifact before switching the draft to
   published.
3. Archive `MuxHavenRelease.xcworkspace` on `xcode-27` with Xcode 27.2 build
   27B52. The archive is built from the reserved source SHA; it does not follow
   a newer `main`.
4. Run `scripts/release/package-dmg.sh`. It signs the legacy Hook, agent helper,
   observation helper and Host, then the nested support Hook, agent helper, Host
   and support app, then the desktop app, using the personal Developer ID
   identity from a temporary keychain. It notarizes and staples the app and DMG
   with the Team API key, verifies signatures, stapler tickets, `spctl`
   assessment and the mounted app, and writes the manifest and checksums. The
   archive validator requires the orchestration prompt in the desktop and nested
   `MuxHaven_MuxHavenIngress.bundle` resources and the exact eight-Mach-O
   distribution inventory.
5. Upload exactly the DMG, `release-manifest.json` and `SHA256SUMS` to the owned
   draft using `GITHUB_TOKEN`. No extra asset is accepted.
6. Re-read the reservation, archive source, tag/draft association, exact
   same-run build artifact, manifest, checksums and downloaded DMG bytes.
   Publish the verified draft last.

A failure before publication leaves the owned tag/draft and bounded logs for
diagnosis; it never publishes an invalid release or advances the published
baseline.

## Nonpublishing dry run

To exercise the hosted build, signing, notarization and validation path without
a CI gate, reservation, tag, draft or release mutation, dispatch the explicit
boolean:

```sh
gh workflow run release.yml --repo bigtomcat6/muxhaven --ref main \
  -f dry_run=true
```

The dry run uses preview version 0.1.21 and `CFBundleVersion` 60 regardless of
the next real version. It still performs the archive, Developer ID signing,
app/DMG notarization, stapling, `spctl` checks and artifact validation, but it
uploads only the DMG as the nonpublishing `muxhaven-preview-0.1.21` Actions
artifact. Actions artifacts on this public repository are downloadable by
signed-in users with read access, so the preview DMG is public before
publication; it is not a release asset or release evidence. It creates no
release, tag, draft or published asset.

The signing and notary dry run has not been performed yet. Report it as
`not run` until a dispatch supplies the actual evidence; do not claim it from
static checks, local builds or a Cloud-era release.

## Resume a release

**Do not fresh-dispatch a resume or `retry_failed_build` for a draft whose
reserved source predates the Xcode 27.2 cutover.** That source is immutable, and
its `scripts/release/artifact.py validate-toolchain` requires Xcode 26.3; a fresh
resume rebinds the reservation to the new run and then fails in
`prepare-build.sh` before archiving. Preserve the tag and draft for audit; do
not move, overwrite or delete them. For a new release, dispatch on the exact
`main` SHA at a new unused version/tag and require the current Xcode 27.2 CI.
This runbook documents no same-run recovery for such a draft.

Resume an owned draft by its exact immutable tag:

```sh
gh workflow run release.yml --repo bigtomcat6/muxhaven --ref main \
  -f resume_tag=v0.1.PATCH
```

Resume rejects a missing, duplicate, foreign or legacy reservation, a moved tag,
or a draft whose version, build number or source SHA does not match. It builds
the draft's original tested SHA even if `main` advanced, keeps the same version
and build number, and revalidates the original CI evidence. A plain resume keeps
an attached asset only when its bytes exactly match the fresh hosted build,
completes only missing assets and refuses different, incomplete, unknown or
duplicate draft assets.

A resume never creates a replacement tag, moves a tag, deletes a draft or
mutates a published release or its assets. If the draft cannot be recovered,
fix the source on `main`, run the complete flow for a new SHA, and leave the old
draft/tag for audit. Do not invent recovery flags, edit a draft manually or
delete published assets to force a retry.

### Retry a failed publication

After a failed or incomplete publication, dispatch the same exact `resume_tag`
together with the boolean `retry_failed_build=true`:

```sh
gh workflow run release.yml --repo bigtomcat6/muxhaven --ref main \
  -f resume_tag=v0.1.PATCH -f retry_failed_build=true
```

The workflow first rebuilds the reserved source and downloads and verifies the
fresh same-run build artifact. Only then does the publication job delete the
draft's attached release assets, refusing any unknown or duplicate asset name,
and upload the fresh verified set. It publishes last and does not move or delete
the tag, delete the draft or mutate a published release or its assets.
`retry_failed_build` is rejected without `resume_tag`.

## Published assets and manifest

The final published assets are exactly:

- `MuxHaven-0.1.PATCH-macOS-arm64.dmg`
- `release-manifest.json`
- `SHA256SUMS`

`release-source.json` inside the app is the schema-2 receipt. It binds the
repository, source commit, tag, version, build number, release run/attempt and
`refs/heads/main`; packaging rejects an archive whose receipt does not match the
reserved identity and actual Git HEAD.

`release-manifest.json` is schema 1. It binds the repository, tag, version,
source commit, GitHub Actions release run/attempt, build number, personal Team
ID, architecture, minimum OS, the app and DMG notarization submission IDs and the
DMG name, size and SHA-256. `SHA256SUMS` is exactly that DMG SHA-256 and
filename. The CI gate is verified before reservation; it is not stored in either
receipt. The publication job downloads the exact same-run build artifact while
the draft is still unpublished, validates this metadata and the DMG bytes,
uploads only missing known assets, then re-downloads the attached manifest,
checksums and DMG and verifies their bytes and SHA-256 before publishing the
draft. Actions artifacts on this public repository are downloadable by
signed-in users with read access, so that real-build intermediate artifact is
public before release publication; it is not a release asset or release
evidence. Native script success alone cannot publish a release.

## Failure and diagnosis

Failure never publishes an invalid release. Fix application code on a branch,
review/squash it into `main`, wait for the new `ci.yml` push attempt, and run the
complete manual release flow for the new SHA. Do not inherit a
feature-branch or pull-request test pass, move a version tag or modify a
published release.

The legacy v0.1.12 tag/draft binds
`972fa445181498f14157570badffe29dea9b1091` and a failed Cloud build. Keep this
historical evidence unchanged. Normal new-source publication skips that occupied
version. Legacy schema-1 reservations cannot use the current workflow to bypass
the CI gate or substitute new source.

Two historical queued GitHub records, `40106926484` and `40112226486`, remain
inconsistent records with no jobs, check runs or artifacts. Cancellation and
force-cancellation were refused by GitHub, and disabling the workflow does not
cancel an existing run. The old request still names the retired
`muxhaven-release` self-hosted label; do not register a runner with that label to
satisfy it. Avoid duplicating dispatches while a real release job is active.

Notary rejection, missing ticket, wrong Team ID/architecture/minimum OS,
incorrect source SHA, a failed required CI job, missing asset or checksum
mismatch is a hard failure. Read the bounded Actions and release diagnostics. Do
not bypass Gatekeeper or remove quarantine to make
distribution acceptance appear to pass.

Release jobs use GitHub-hosted runners, so a queued job waits for a hosted
runner. Diagnose a stalled run from GitHub Actions job status and the bounded
logs; do not alter unrelated runner profiles or containers.

## Install or manually update

For a new installation, verify macOS 26+ on Apple Silicon, download the DMG from
the GitHub Release, mount it and drag MuxHaven into Applications. Open the copied
app normally and approve its background item in System Settings if requested.

For an update, finish active tasks and quit the GUI before replacing the app
from the DMG. The independent Host can remain alive after GUI Quit. Keep the
same installation location and bundle identifier; do not run competing app
copies. The new app then keeps existing terminals on the Host builds that own
them and routes new terminals to the active build; replacing the desktop app
never silently replaces a running Host. See the progressive upgrade and one-time
adoption procedure below.

Verify first launch, background Host registration, terminal creation, localized
resources, preference/session retention and a real subsequent DMG update.
These runtime acceptance checks are distinct from successful CI and notarization.

## Current implementation evidence

The GitHub-hosted release path's signing and notary dry run has not been
performed; no real Developer ID archive, notarization or publication from this
path is claimed. Every native Host-upgrade row and subitem, N0–N13, remains
`notRun`. The Host upgrade implementation on this branch has automated Swift,
manifest and packaging evidence only. Local ad-hoc builds and static or
structural packaging checks are neither release evidence nor native A/B
acceptance.

[v0.1.0](https://github.com/bigtomcat6/muxhaven/releases/tag/v0.1.0) completed the
full Tokyo/Xcode Cloud flow, personal Developer ID signing and both app/DMG
notarizations. A freshly downloaded DMG also passed read-only signature, staple,
architecture, minimum OS and checksum validation. Local `spctl` returned zero
but reported `override=security disabled`; Gatekeeper enforcement and first
launch on a clean Mac remain runtime acceptance checks. This is historical release evidence, not evidence that the current source has
passed the hosted release gate.

[v0.1.1](https://github.com/bigtomcat6/muxhaven/releases/tag/v0.1.1) repaired slow
Host discovery and transient negative caching. Tokyo passed 108 policy tests;
Cloud build 16 passed 576 native tests, archived, signed, notarized and stapled
the arm64/macOS 26+ DMG. A final downloaded-byte audit checked version/build,
personal identity and the actual Interactive LaunchAgent. The affected Mac later
confirmed maintenance cancellation/transition, live build 16/Interactive and
6/6 real harness executions under unchanged shell configuration. TUI/hook
readiness and detached backend lifetime remain separate follow-ups; see
`docs/superpowers/reports/2026-10-25-v0.1.1-field-acceptance.md` for scope and
evidence; that report is historical v0.1.1 evidence, not the current progressive
Host-upgrade procedure below.

See `docs/superpowers/reports/2026-10-25-release-ci.md` for exact historical
source, run IDs, notary submissions, hashes and runtime acceptance limits. The
former release PAT and Cloud-only secrets are retired; do not recreate or rotate
them.

## Progressive Host upgrades and first legacy adoption

Replacing the app does not replace a Host process already running for that user.
After adoption, each Host build keeps its own catalogue, service registration and
executable, so existing terminals stay on the Host build that owns them while new
terminals use the active build. A desktop-only release with unchanged Host inputs
does not change the Host key, restart the Host or prompt for a Host update.

In Settings, **Host runtimes** shows the runtime selected for new terminals and
older draining or retired builds with their terminal counts and reachability. The
desktop build and executing Host identity are listed separately. A suitable newer
candidate needs readiness, service approval and handshake before activation; a
failed candidate leaves the current owner in place and blocks new work until the
user explicitly chooses **Use the selected Host for new terminals**.

### One-time **Adopt Legacy Host…**

The initial transition from the in-desktop singleton is a separate one-time
migration, not part of every GUI update and not an automatic replacement. It is
offered only while no legacy terminals are running. The explicit action uses the
legacy Host's own idle-stop RPC when its instance lock shows it is executing, then
waits for positive process/lock exit and takes and holds the original source
instance lock through bundle validation, SMAppService unregistration and the whole
adoption transaction. A bare old `stopIfIdle` reply is never migration authority:
an older Host acknowledges it before teardown completes, and the client requires
the observed lock exit and its own held lock before unregistering. While holding
that lock it archives the legacy catalogue consistently, publishes the
schema-version sentinel at the former path, imports records idempotently into the
managed catalogue and records the adoption marker. A failed phase remains
recoverable and blocks activation; records are not rebuilt from guesses and
adoption never launches jobs. A still-busy legacy Host refuses and keeps its
terminals. Do not force-terminate it, bypass registration approval or start a
second writer at the legacy endpoint.

If a previous attempt stopped after archiving the catalogue, choose
**Continue Legacy Host Adoption…** in **Settings > Host runtimes**. The app
verifies the saved target and asks it to stop only if it is idle. Import resumes
after the original locks are available. If the new bundled Host needs approval,
the verified original target can still serve the imported records.

Managed runtime registration keeps the existing explicit permission flow. If
macOS requests approval, allow MuxHaven in **System Settings > General > Login Items &
Extensions**, then retry. This flow introduces no bypass of bundle identity checks,
service approval, the running-bundle build guards or `scripts/build-app.sh`
install refusal, and it does not change the release signing/notarization policy
above.

### Upgrade individual terminals and retire old Hosts

An entry on a draining Host, including an ended entry that can be reopened, can
use **Upgrade terminal…**. The review shows the exact source, target and restoration
kind. Only the explicit **End source and upgrade** confirmation ends the source attempt
and recreates it with the same sidebar record on the active build; program state,
jobs and scrollback do not survive, and recovery is limited to the reviewed
restoration. A busy old Host is never force-ended.

Old Hosts retire only through their own guarded, server-side safe-idle check: the
owner rejects new allocations, confirms no live terminals, pending launches,
transfers, cleanup work or attachments needing its in-memory screen, stops cleanly
and unregisters only its own runtime. An obstructed or unreachable owner is
reported as deferred and keeps its files; retirement cleanup is retryable and never
deletes historical records.

**Review End All Terminals and Update…** remains a distinct destructive action.
Review the full known set, including detached terminals and other windows, then
confirm; it ends those attempts, retains records and reports any partial result
without claiming a full update. Adoption, per-terminal upgrades and reviewer
actions do not use this path implicitly.
