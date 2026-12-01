# Cloud build 23 native-project source repair

## Failure and cause

The v0.1.3 reservation points to `6218baf258db8ac3fa4bb13e3b60ff429bf625a3`.
Tokyo [run 21](https://github.com/bigtomcat6/muxhaven/actions/runs/40307306862)
passed all 108 release policy tests and started Cloud build 23
(`97e69b3d-3862-405d-98b0-95b77dc4618e`). Cloud used Xcode 26.3 (17C529)
and macOS Tahoe 26.3 (25D125).

The Xcode Cloud Archive report identifies the blocking error as an absent build
input, `Apps/MuxHavenMac/Views/SessionContextBar.swift`. The post-xcodebuild
script also exits with code 1 after that failed archive; it correctly refuses
distribution. The separate deprecated-spawn warning is not the archive failure.
Tokyo preserved the draft and skipped publication.

The checked-in Xcode project still contained the deleted source and omitted 13
current app sources added by the UI and organization changes. SwiftPM discovers
those files automatically, so successful SwiftPM builds did not validate the
native project's explicit source membership.

## Repair

- Regenerated the project using the existing XcodeGen 2.45.3 specification.
  Restored generator-only package-reference/copy-phase identifier churn so the
  project diff contains only the 13 added and one removed source memberships.
- Added a platform-independent release policy regression. It resolves native
  target, sources phase, build-file, file-reference and group relationships, then
  compares complete source paths and multiplicity with each target's actual
  `Apps/` tree. The existing Tokyo policy step automatically discovers this test
  before it reserves a version or starts Cloud.
- Documented source-change regeneration in the native-project maintenance guide.

No application Swift code, dependencies, package pins, build settings, signing,
notarization rules, or release source-identity guards change.

## Verification

- RED: the new inventory regression failed on the original project, identifying
  all 13 omitted paths and the one stale `SessionContextBar.swift` path.
- GREEN: the same regression passed after regenerating the project.
- Complete release policy suite: **109 tests passed** in 18.697 seconds.
- Archive source provenance suite: **4 tests passed**.
- `plutil -lint` on the project and `git diff --check`: passed.
- Release build settings inspection passed for the app, Host, Hook and resource
  targets: arm64, macOS 26.0, personal team `XD63JV858G`, automatic signing,
  hardened runtime and the expected package access identifier remain intact.
- Pinned-dependency `xcodebuild -list` on the root workspace: passed and included
  the shared `MuxHavenRelease` scheme. Local Xcode is 27.1 (27A9275), distinct
  from the release workflow's pinned Xcode 26.3; this is a configuration check,
  not Cloud archive acceptance.

The initial sandboxed baseline ran 108 tests and produced three errors in
existing watchdog cancellation/process-group cases because their `stopped`
fixture receipts were absent. All 19 unchanged watchdog tests passed with normal
process visibility/signals, and the full final policy run used those permissions.
No watchdog implementation or assertion was changed.

## Remaining release gate

The corrected source has not yet passed a Cloud archive, signing or notarization
run. The failed v0.1.3 tag/draft remains bound to the original source; retrying
that same source cannot include this correction. Its disposition must be explicit
before a release is reserved from corrected main. Published v0.1.0–v0.1.2
remain unchanged.
