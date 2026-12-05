# Native release project

The GitHub-hosted release build opens `MuxHavenRelease.xcworkspace` at the
repository root and archives its shared `MuxHavenRelease` scheme using Xcode
27.2 build 27B52 on the standard arm64 `xcode-27` image.

`MuxHaven.xcodeproj` is checked in and ready to open. The release build does not
need XcodeGen. Maintainers with XcodeGen 2.45.3 can regenerate it from the
repository root with:

```sh
xcodegen generate --spec release/project.yml --project release
```

Regenerate and commit the project whenever app Swift files are added, moved, or
removed. The release policy suite checks each native target's resolved source
paths against its current `Apps/` directory. Run it with
`python3 -m unittest discover -s scripts/release/tests -v`.

The root workspace and inner project both carry `xcshareddata/swiftpm/Package.resolved`
with identical pins. Workspace resolution can update only the inner lock, so
keep both locks synchronized when intentionally updating dependencies.
The hosted release build uses the committed root workspace lock for strict
dependency resolution.

The app, Host, Hook and agent helper are native targets that link the existing
Swift package libraries. Their source files remain in `Apps/`. The native
targets use the Package Access Identifier derived from the checked-out root
directory (normalized, last component, lowercase, then C99 identifier mangling),
matching SwiftPM's local package identity. This preserves existing `package`
API access; the manifest display name is not that identity. GitHub Actions checks
the public repository out as `muxhaven`, so the derived identity is `muxhaven`;
keep the workspace directory name stable. See [Swift package access](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/accesscontrol/).
The resources-only bundle keeps
the flat `MuxHaven_MuxHavenMac.bundle` layout used by `Strings`. Explicit Copy
Files phases preserve the Host, Hook, agent-helper and launch-agent paths
expected at runtime. App resources also carry
`Contents/Resources/MuxHaven_MuxHavenIngress.bundle/Contents/Resources/ClaudeAgentOrchestrationPrompt.md`,
the orchestration prompt the Host reads.
The icon phase decodes the existing committed base64 icon before app signing.
The `Assemble Host support app and pinned observation helper` phase delegates to
the checked-in `assemble-support-app.sh` owner. That phase invokes the same Host
manifest generator and support-app assembler as the local build with the native
target's effective `ARCHS`, `CONFIGURATION`, `MACOSX_DEPLOYMENT_TARGET` and
`SWIFT_VERSION`, writing its own `Contents/Resources/host-build.json` and
build-qualified launch agent under `Contents/Helpers/MuxHavenHostRuntime.app`.
The Host, Hook and Agent targets skip installation, and Archive may expose their
`BUILT_PRODUCTS_DIR` entries as symlinks. The phase instead validates the regular,
owned executable copies already embedded by Xcode at
`$(TARGET_BUILD_DIR)/$(CONTENTS_FOLDER_PATH)/MacOS/muxhaven-host`,
`$(TARGET_BUILD_DIR)/$(CONTENTS_FOLDER_PATH)/Helpers/muxhaven-hook` and
`$(TARGET_BUILD_DIR)/$(CONTENTS_FOLDER_PATH)/Helpers/muxhaven-agent`.
It stages those three executables and the `MuxHaven_MuxHavenIngress.bundle`
prompt resource in a private, uniquely named `TARGET_TEMP_DIR` directory for the
unchanged assembler, removes only that temporary stage on exit, and writes the
nested app beside the desktop at the archive's `TARGET_BUILD_DIR` installation
root. It neither follows nor changes the product symlinks. Before it returns, it
signs the nested hook, agent helper, Host and support app inside-out with the
current Xcode `EXPANDED_CODE_SIGN_IDENTITY` (hardened runtime when Xcode requests
it) and verifies the sealed bundle, so Xcode's automatic outer desktop signature
never wraps an unsigned support app. An explicitly unsigned build
(`CODE_SIGNING_ALLOWED=NO`) skips that step and still requires the separate
Developer ID packaging re-sign; a signing build without a resolved identity
fails closed instead of publishing an unsigned nested app.
The nested app never inherits the desktop `release-source.json` or
`runtime-build.json`; those remain desktop provenance. The release desktop and
legacy agent use the production namespace `org.muxhaven.local.app`, while a local
ad-hoc build and its legacy agent use `org.muxhaven.local.app.development`.

The archive-only provenance phase verifies the actual Git HEAD against the
dispatched source SHA and writes `release-source.json` into the app's resources.
It requires the release run identity, exact source SHA and a `v0.1.x` tag.
Distribution scripts validate this receipt before Developer ID signing and
notarization. Final Developer ID signing is a separate packaging step; any Xcode
archive signing is not release signing. `scripts/release/package-dmg.sh` signs the
legacy hook, agent helper, observation helper and Host, then the nested support
hook, agent helper, Host and support app, then the desktop app, and verifies the
support app as a standalone signed artifact. The archive validator checks the
exact eight-Mach-O inventory (desktop app, observation helper, legacy Host, Hook
and agent helper, nested support Host, Hook and agent helper), the prompt in both
desktop and nested `MuxHaven_MuxHavenIngress.bundle` resources, the nested
manifest/key, build-qualified bundle and agent identities, and the absence of
desktop receipts inside the support app.

Read-only local checks are `xcodebuild -list -workspace
MuxHavenRelease.xcworkspace` and `xcodebuild -showBuildSettings -project
release/MuxHaven.xcodeproj -alltargets -configuration Release`. Native release
builds run on the GitHub-hosted `xcode-27` runner and do not rerun the repository
test suites, including Rust tests; `scripts/release/prepare-build.sh` verifies
the pinned toolchain and builds the locked Rust observation helper. Swift package
tests run in public CI. Python receipt tests can run with
`python3 -m unittest discover -s release -p 'test_*.py'`.

## Release gate and archive

The release build uses the existing `MuxHavenRelease` scheme. Its Run
configuration is Release so the hosted archive compiles the actual native
Release targets. No separate preflight workflow or release candidate branch is
needed.

A real release requires exactly one canonical `ci.yml` `push` run on `main` at
the exact source SHA, with both `Linux portable` and `macOS Swift` successful in
the same attempt. The attempt need not be the first: a later rerun in which both
jobs run again and succeed is eligible, but jobs from different attempts are
never combined. The `xcode-27` build job then archives that SHA with Xcode
27.2 build 27B52, runs `scripts/release/package-dmg.sh` to sign, notarize,
staple and validate the app and DMG, and uploads exactly the DMG,
`release-manifest.json` and `SHA256SUMS` as the same-run Actions build
artifact. On this public repository,
Actions artifacts are downloadable by signed-in users with read access,
including the public `dry_run` DMG and this real-build intermediate artifact
before release publication. The publication job downloads and verifies that
artifact, uploads the three assets to the verified draft and publishes it last.
It verifies the CI evidence and source SHA before reservation and re-verifies
the reservation, tag/source and build artifact before publication. The build job
uses the protected `release` Environment, restricted to `main`, for the five
signing and notary secrets. See the release runbook for setup, the nonpublishing
`dry_run`, `resume_tag`, `retry_failed_build` and historical failed
reservations.
