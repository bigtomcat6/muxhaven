# Manual macOS DMG releases

## Supported release policy

Release only v0.1.x, macOS 26.0 or newer, Apple Silicon arm64. There is no Intel
or Universal DMG and no major/minor version override. The first release is
v0.1.0; the next patch is selected numerically from published stable v0.1.x
GitHub Releases. Drafts and prereleases do not advance the published baseline,
but every occupied canonical tag or draft is skipped. Failed versions are never
reassigned to another SHA.

The release workflow is `release.yml`, manually dispatched by the repository
owner from the default branch. Both release jobs run on GitHub-hosted
`ubuntu-latest`; the release job performs orchestration, integrity verification
and the final publication. Xcode Cloud performs every native build, test,
archive, signing and notarization operation. The separate public `ci.yml`
workflow runs pull-request, `main`-push and manual checks on GitHub-hosted Linux
and macOS runners; it never receives release secrets and cannot publish a
release. The macOS CI job uses `macos-26` and Xcode 26.x with no `macos-15`
fallback. Agents retain local regression testing under AGENTS.md.

## One-time external setup

1. No self-hosted runner setup is required. The public repository uses
   GitHub-hosted `ubuntu-latest` for release orchestration and portable checks,
   and `macos-26` for public Swift CI. Do not register a self-hosted runner for
   this repository.
2. Open `MuxHavenRelease.xcworkspace` in Xcode 26.3, select the personal Hao Zhang
   team (XD63JV858G) and shared `MuxHavenRelease` scheme. Onboard Xcode Cloud for
   this repository using the existing Apple account. Keep automatic app signing.
3. Configure two separate manual Cloud workflows, both pinned to Xcode 26.3
   (17C529) and clean builds:
   - **Preflight:** exactly one required macOS **Build** action, shared scheme
     `MuxHavenRelease`, Release configuration, manual candidate-branch starts.
   - **Distribution:** the existing required macOS **Archive** action, shared
     scheme `MuxHavenRelease`, manual version-tag starts.
   Disable automatic branch, tag, pull-request and schedule triggers. Restrict edits.
   The project and scripts enforce arm64 and minimum macOS 26.0.
   The full Swift package suite runs with `--no-parallel`: process and timing
   fixtures must not compete with unrelated test suites for Cloud worker time.
   This does not filter tests or disable concurrency exercised within a test.
   A watchdog captures bounded symbolic thread stacks after 120 seconds without
   output and fails after 300 seconds without output or 1,200 seconds overall.
   A watchdog failure blocks archive/signing/publication; it is never a test pass.
   The post-clone script approves only `SwiftTermBuildInfoPlugin` from SwiftTerm
   revision `37cc25eeb8f3a06a86b2f13179d3c570d61cf478`, after checking the root and
   Xcode package pins. It records this exact fingerprint in the Cloud user's
   SwiftPM plugin trust file; fingerprint validation remains enabled. Updating
   this dependency requires reviewing and updating its explicit approval.
4. Set these GitHub repository secrets privately, without pasting values in
   issues, pull requests, shell history or chat:
   `ASC_ISSUER_ID`, `ASC_KEY_ID`, `ASC_PRIVATE_KEY`.
   Use a Team App Store Connect API key with permission to start/read the
   selected Cloud workflow and submit notarization; an Individual API key is
   insufficient for notarytool. Set repository variable
   `XCODE_CLOUD_WORKFLOW_ID` to the distribution workflow UUID and
   `XCODE_CLOUD_PREFLIGHT_WORKFLOW_ID` to the preflight workflow UUID. Both are
   verified before any release-version mutation. `ubuntu-latest` provides Python
   3.11+; the workflow provisions pinned Node 24 for synthetic bridge tests.
   The Rust helper and its tests run in the macOS Cloud preflight, not in the
   Linux release job.
5. Configure the **distribution** Cloud workflow's secret environment variables:
   `DEVELOPER_ID_P12_BASE64`, `DEVELOPER_ID_P12_PASSWORD`,
   `ASC_ISSUER_ID`, `ASC_KEY_ID`, `ASC_PRIVATE_KEY_BASE64`, `RELEASE_GITHUB_TOKEN`.
   This workflow requires the complete `.p8` PEM encoded as one line of base64 in
   `ASC_PRIVATE_KEY_BASE64` for transport through the environment variable editor.
   Keep this encoded value marked secret. GitHub's
   `ASC_PRIVATE_KEY` secret continues to contain the raw PEM for orchestration.
   Export only the personal Developer ID Application identity, including its
   private key, into an encrypted .p12. Do not export unrelated identities.
   Use a GitHub release credential restricted to this one repository and
   Contents write, with an expiry and rotation owner. Do not broaden this token
   to Checks/Actions write. Cloud never publishes;
   it only uploads assets to the release job's existing same-commit draft.

Cloud-managed signing cannot directly sign a DMG with codesign. An ordinary
Developer ID identity in the Cloud temporary keychain is required. Neither
that .p12 nor its private key belongs in the release job workspace or in the
repository.

## Independent Host support app in the archive

The archive contains a nested, GUI-less `Contents/Helpers/MuxHavenHostRuntime.app`
in addition to the desktop app, legacy `muxhaven-host` and hook. Its
`Contents/Resources/host-build.json` is written from the same Host manifest
generator and assembler as the local build, using the native target's actual
settings; it never embeds the desktop `release-source.json` or
`runtime-build.json`. The nested app has its own production deployment
namespace, build-qualified `CFBundleIdentifier` and LaunchAgent label. The
build phase uses the regular, owned Host/Hook copies Xcode has already embedded
under `$(TARGET_BUILD_DIR)/$(CONTENTS_FOLDER_PATH)` (`MacOS/muxhaven-host` and
`Helpers/muxhaven-hook`), not the potentially symlinked Archive entries in
`BUILT_PRODUCTS_DIR`. It passes private temporary copies under `TARGET_TEMP_DIR`
to the unchanged assembler, cleans only its unique input stage on exit, writes
the nested app beside the desktop at `TARGET_BUILD_DIR`, and signs the nested
hook, Host and support app inside-out
with the current Xcode signing context before the outer desktop is sealed. A
signing build without a resolved identity fails closed; an explicitly unsigned
build leaves the later Developer ID re-sign required.

`scripts/release/package-dmg.sh` (and its byte-identical `ci_scripts` copy) signs
inside-out: legacy hook and Host, nested support hook, Host and support app,
then the desktop app. It verifies the support app as a standalone signed
artifact after the desktop seal and after the DMG copy. The archive validator
accepts exactly the five expected Mach-O files and rejects extra or replaced
ones, missing support metadata, foreign namespaces and desktop receipts inside
the support app. This structural acceptance is verified by Python tests with
fake Apple tools and fake signing invocations; it is not evidence that a real
Developer ID archive, notarization or background-service approval has run.

## Cloud account and signing identity

The personal account has two identifiers with separate validation roles:

| Context | Required identifier |
| --- | --- |
| Xcode Cloud `CI_TEAM_ID` | `1295ac53-300c-466c-9a88-829422a421c6` (App Store Connect account UUID) |
| Xcode development team, Developer ID certificate and signed distribution manifest | `XD63JV858G` (Apple Developer team ID) |

Observed evidence: Cloud build `43d61500-1ed1-47fd-ae2f-825b07e03fa2`
failed in `ci_post_clone.sh` before compilation because the original guard
compared `CI_TEAM_ID` with the Developer ID team. Its environment log reported
the App Store Connect account UUID above; the bounded `ci_post_clone.log`
diagnostic was `Release refused: Release must use the personal Apple developer
team`. Cloud environment validation now checks that account UUID. Certificate,
code-signature and manifest checks continue to require `XD63JV858G`.
The subsequent Cloud builds validated this guard and reached native tests.

## Retired orchestration request

GitHub run `40106926484` remains an inconsistent queued record with no jobs,
check runs or artifacts. Cancellation and force-cancellation were refused by
GitHub. Disabling the workflow does not cancel an existing run. The current
release workflow uses GitHub-hosted `ubuntu-latest` and the
`muxhaven-dmg-release` concurrency group. The frozen old request still requires
the retired `muxhaven-release` self-hosted label; do not register a runner with
that label to satisfy it. This isolates the request without changing other
repository runners or deleting its diagnostic evidence.

A second inconsistent queued record, `40112226486`, has no jobs or artifacts.
It was dispatched with explicit resume-only inputs and cannot reserve a later
patch after the first draft is published. Avoid duplicating dispatches while a
real release job or Cloud build is active.

## Start a release

Merge the reviewed application and release implementation into the default
branch, then run:

```sh
gh workflow run release.yml --repo bigtomcat6/muxhaven
```

Do not create a release tag manually. A single dispatch completes these stages:

1. Check out the dispatch's exact main SHA. Run release-policy, source-receipt,
   bridge and private-capture synthetic Python tests, plus Node bridge tests.
   Capture tests receive a disposable HOME; no real harness runs.
2. Create a `release-native-preflight` check containing durable run/attempt/source
   metadata before starting Cloud. Create-only branch
   `release-candidates/<run-id>-<attempt>` pins that SHA without consuming a version.
   The source must remain an ancestor of main. A later main commit does not
   silently become the candidate.
3. Start the preflight Cloud workflow exactly once. Its post-clone script builds
   the full Swift package in Debug and Release, runs macOS performance-tool
   synthetic tests, and runs the complete serial Swift
   suite under the existing watchdog. The required native **Release BUILD** then
   compiles the app, Host, Hook and resources from the committed Xcode project.
4. Re-read the owning GitHub attempt, successful portable-test step, latest native
   check, configured Cloud workflow, actual source SHA/reference and every required
   action. An old/missing/failed/skipped/optional result never authorizes a tag.
5. Only after that gate succeeds, select the next unoccupied v0.1.x and create
   its immutable tag and schema-2 draft. The reservation binds the preflight
   check/workflow IDs as well as the distribution identity.
6. Revalidate preflight and start the distribution Archive at the same SHA.
   Distribution post-clone checks the exact schema-2 draft/tag association and
   omits duplicate package tests. Signing, notarization and artifact verification
   remain required. A manually started Cloud archive alone cannot publish: the
   orchestrator re-reads the actual Actions/Cloud proof before publication,
   including after downloading the final DMG.

Preflight failure leaves its check/candidate branch and logs, without a formal
version tag or draft. Distribution failure leaves its already-tested source tag
and draft. Both Cloud workflows must keep all automatic triggers disabled. The
public `ci.yml` workflow is the only automatic `pull_request`/`push` entry; it
cannot start a release, access release secrets or create a version tag.

## Nonpublishing Build preflight (opt-in)

To test one exact landed default-branch SHA with the existing candidate branch
and preflight Cloud **Build** without reserving a version, dispatch explicitly:

```sh
gh workflow run release.yml --repo bigtomcat6/muxhaven --ref main \
  -f preflight_only=true \
  -f expected_source_sha=EXACT_40_LOWERCASE_HEX_LANDED_SHA
```

This runs only the separate `build-preflight` job for the repository owner on
the default branch. A re-run attempt, or a dispatch triggered by anyone else,
is skipped. It fails before the portable suites or any GitHub/Cloud write
unless `expected_source_sha` is a full lowercase SHA equal to both the dispatch
`github.sha` and the checked-out commit, `preflight_only` is true, and
`resume_tag`, `recover_build_id` and `retry_failed_build` are empty/false. It
uses the same hosted `ubuntu-latest` runner, concurrency group, portable checks and
`release-candidates/<run-id>-<attempt>` Cloud preflight workflow. A resumed
preflight check must also carry exactly the same source SHA; an earlier SHA is
never substituted. A recovery build ID is accepted only for a check whose
receipt is `starting`; it never starts another Cloud build. If a
build-preflight check is already recorded for the SHA, a duplicate dispatch is
rejected; resume that check instead of starting another Cloud build. The workflow file must already be at the dispatched
default-branch tip. If main advances before dispatch, the pin no longer matches;
do not relax it. Dispatch again only for the new tip if it is still the intended
source:

```sh
gh workflow run release.yml --repo bigtomcat6/muxhaven --ref main \
  -f preflight_only=true -f expected_source_sha=EXACT_40_LOWERCASE_HEX_LANDED_SHA \
  -f preflight_check_id=CHECK_ID
# Add -f recover_preflight_build_id=BUILD_UUID only if the original start response was lost.
```

The receipt is marked `purpose: build-preflight`. Normal release preparation,
reservation, tag, draft, Archive, upload and publication reject that receipt;
only a separate release-mode preflight can authorize them. The opt-in creates
no version tag, draft or asset and never calls `release.py`.

The job timeout is 360 minutes and the Cloud polling budget is 7,200 seconds
(2 hours). Candidate indexing and provisional source metadata each have a
180-second settling window. The run is complete when the portable suites and
the single required Cloud **BUILD** succeed for the pinned SHA. Report it as
`not run` until that evidence exists; a successful trial is not release proof
and does not replace the normal release preflight.

The final published assets are:

- `MuxHaven-0.1.PATCH-macOS-arm64.dmg`
- `SHA256SUMS`
- `release-manifest.json`

The manifest binds the version, source commit, Cloud build/workflow, personal
team, architecture, minimum OS, notarization submissions, DMG size and checksum.
The release job downloads and independently hashes the DMG after the entire
Cloud build succeeds. Native script success alone cannot publish a release.

## Retry and diagnosis

Failure never publishes an invalid release. Fix application code on a branch,
review/squash it into main and run the complete manual release flow for the new
SHA. Do not inherit a feature-branch test pass or move a version tag.

The legacy v0.1.12 tag/draft binds `972fa445181498f14157570badffe29dea9b1091`
and Cloud build `f2cd94c0-557c-46d7-abd0-2993a9f27159`, which failed compilation.
Keep this evidence unchanged. Normal new-source publication skips that occupied
version (v0.1.13 if no intervening versions exist). Legacy schema-1 reservations
cannot use the new workflow to bypass preflight or substitute new source.

Resume a schema-2 distribution draft with its exact tag:

```sh
gh workflow run release.yml --repo bigtomcat6/muxhaven -f resume_tag=v0.1.PATCH
```

Resume builds the draft's original tested SHA even if main advanced, and rechecks
its original preflight proof. It may repair an owned GitHub `untagged-*` draft
association, but never moves the Git tag. Missing, duplicate, foreign or legacy
reservations fail closed. Every metadata PATCH includes tag and target explicitly.

Preflight intent is stored in its GitHub check, not a release draft. If candidate
indexing or source metadata times out, resume that check ID. If a Cloud POST response
was lost, first inspect ASC, then provide its exact build UUID as well:

```sh
gh workflow run release.yml --repo bigtomcat6/muxhaven \
  -f preflight_check_id=CHECK_ID -f recover_preflight_build_id=BUILD_UUID
```

Omit `recover_preflight_build_id` when the build is already bound. Explicit recovery
retains the check's original source SHA. An unresolved check blocks another paid
start for that SHA. A conclusive failed build requires a new full attempt; do not
mix successful jobs from an older attempt. Preserve candidate branches while their
check/draft can still authorize release: verification rechecks their exact target.

If Cloud succeeded but orchestration rejected its metadata, an orchestration-only
repair can resume the same check ID. It re-reads the original portable job and
bound Cloud build without starting another build or changing the tested source.
Time ordering uses the GitHub check run's `started_at`, the Actions run's
`run_started_at`, and the Cloud build's `createdDate`; missing, invalid or earlier
timestamps fail closed. GitHub check runs do not provide a `created_at` field.

For an ambiguous build-start response, inspect App Store Connect first. Supply
the exact existing Cloud build UUID through `recover_build_id`; do not start a
second paid build by guessing. `retry_failed_build` is only for a previous build
that has actually completed unsuccessfully. It explicitly retires only the
known three assets from that same-source owned draft before the replacement
build; unknown files or changed ownership prevent any cleanup. A canceled GitHub job does not prove
that the already-started Cloud build stopped.

Both new candidate-branch indexing and provisional source metadata have bounded
180-second settling windows. Only an absent reference in the correct repository
can wait for indexing; deleted/duplicated/unknown references fail closed.
After binding the Cloud build ID, start/recovery may poll its provisional source
metadata for up to 180 seconds at 10-second intervals. A cached or missing SHA
remains unverified; only pending/running builds without a terminal result get
this settling window. The exact reserved SHA is required before start succeeds.
Wrong workflow/reference, a changed draft/tag, or terminal SHA mismatch fails
immediately. A timeout preserves the same bound build ID; resuming polls that
build and never starts another one automatically. Existing bounded API request
timeouts also apply to each observation.

Watchdog fixture setup has a separate bounded initialization window. Its short
exit checks begin after the fixture interpreter or controlled child reports ready;
they do not charge cold Python/module startup against the same two-second exit
budget. Cold-bootstrap regression cases cover this boundary. Production native
watchdog deadlines, output checks, process ownership and release gates are unchanged.
An orchestration-only fixture repair can use the existing resume mode above while
retaining the reservation's original application source and immutable tag.

Release jobs use GitHub-hosted runners, so a queued job waits for a hosted
runner rather than a self-hosted profile. Diagnose a stalled run from GitHub
Actions job status and the bounded logs; do not alter unrelated runner profiles
or containers.

Notary rejection, missing ticket, wrong Team ID/architecture/minimum OS, incorrect
source SHA, skipped required action, missing asset or checksum mismatch is a hard
failure. Read the corresponding bounded Cloud diagnostics. Do not bypass
Gatekeeper or remove quarantine to make distribution acceptance appear to pass.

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

Current branch copy: Native A/B acceptance not run (skipped by user decision on 2026-11-10); Developer ID signing and notarization not run.
Every native row and subitem, N0–N13, remains `notRun`. The Host upgrade implementation on this branch
has automated Swift, manifest and packaging evidence only. Local ad-hoc builds and
static or structural packaging checks are neither release evidence nor native A/B
acceptance; no real Developer ID archive, notarization or physical-hardware run is
claimed.

[v0.1.0](https://github.com/bigtomcat6/muxhaven/releases/tag/v0.1.0) completed the
full Tokyo/Xcode Cloud flow, personal Developer ID signing and both app/DMG
notarizations. A freshly downloaded DMG also passed read-only signature, staple,
architecture, minimum OS and checksum validation. Local `spctl` returned zero
but reported `override=security disabled`; Gatekeeper enforcement and first
launch on a clean Mac remain runtime acceptance checks. This is historical release evidence, not evidence that the current source has
passed the new preflight gate.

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

See `docs/superpowers/reports/2026-10-25-release-ci.md` for exact source, run IDs,
notary submissions, hashes, historical failures and runtime acceptance limits.
The upload token expires on 2027-01-23; rotate its existing repository-only scope
and update the encrypted Cloud secret before that date.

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
