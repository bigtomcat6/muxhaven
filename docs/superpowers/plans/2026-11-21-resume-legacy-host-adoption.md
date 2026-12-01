# Resume Legacy Host Adoption Implementation Plan

## Goal

Recover a 0.1.17 adoption paused after sentinel publication and prevent update review from starting a target before adoption.

## Architecture

Keep adoption and its locks in `LegacyHostAdoption`. Use the desktop controller to resolve the authenticated saved target and the Settings view to expose the explicit continuation action. Reuse the existing idle-stop wire request on the verified target generation.

- [x] Extend the synthetic release reproduction in `HostLegacyAdoptionTests.swift` to check review refusal before staging, protection of a pending adoption, safe stop and lock exit, reuse of a saved target with a different bundled build, and exactly-once import and new-work selection. Observe the prior failures in Tart.
- [x] Update `HostDirectoryStore+Maintenance.swift` to protect the pending adoption target. Update `LegacyHostAdoption.swift` and `RemoteTerminalHost.swift` to verify identity, request the safe stop, and acquire the original locks before import.
- [x] Wire the original publication and review gate in `HostLifecycleController.swift`. Expose the pending action and error in Settings, update English and Simplified Chinese copy, and keep the catalogue subscribed across adoption. Restore the verified original selection if the replacement still needs approval.
- [x] Verify the focused and full Swift tests, macOS builds, Settings action through `AppModel`, and clean-exit launchd restart on Tart.
