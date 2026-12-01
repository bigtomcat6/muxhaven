# Cloud native-project source synchronization repair

The failed v0.1.3 Cloud build 23 (`97e69b3d-3862-405d-98b0-95b77dc4618e`)
archives source `6218baf258db8ac3fa4bb13e3b60ff429bf625a3`. Its native Xcode
project still compiles the deleted `SessionContextBar.swift` and omits newly
added app sources. SwiftPM discovers those sources automatically, so its build
does not validate the checked-in native target source inventory.

This is a release-project maintenance fix; application behavior, dependencies,
signing, notarization, and terminal ownership do not change.

1. Run the existing release policy suite as the baseline.
2. Add a platform-independent policy regression comparing resolved native target
   source paths and membership with each target's current `Apps/` sources.
   Confirm it fails on the failed release project before regeneration.
3. Regenerate with the existing XcodeGen 2.45.3 specification and normalizer.
4. Run the complete release policy and provenance suites, inspect the generated
   diff, and check workspace/scheme/build settings without changing pins.
5. Integrate the repair through a focused PR and validate a new Cloud archive.
   Preserve the failed v0.1.3 reservation until its source disposition is explicit;
   a same-source retry cannot include a source-project correction.
