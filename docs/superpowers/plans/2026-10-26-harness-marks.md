# Harness Marks Implementation Plan

> **For agentic workers:** Use superpowers:executing-plans to implement this remaining task in the current session, with a fresh review of the final branch.

**Goal:** Display each AI harness's own mark wherever MuxHaven identifies a session.

**Architecture:** Keep HarnessMark shared. Embed native shapes converted from official artwork, preserve Shell's SF Symbol, and render OpenCode's inset with a secondary monochrome tone.

**Tech Stack:** Swift 6, SwiftPM 6.2, macOS 26+, SwiftUI/AppKit, Swift Testing.

**Spec:** [Harness marks completion](../specs/2026-10-26-harness-marks-design.md), supplementing Task 13 of the existing UI plan.

## Global constraints

- No new dependencies or runtime downloads.
- Preserve currentHarness selection, accessibility labels, status colors and Host boundaries.
- No machine-specific paths in committed source.
- Regenerate the native release source inventory after adding a Swift file.
- Do not replace the installed application or publish a release.

## Review focus

- All three agents must render distinct artwork at 16 and 20 points, in light and dark.
- Vector holes must stay transparent and shapes must aspect-fit non-square bounds.
- Clawd cells must align to device pixels without exceeding the icon box.
- Session drag previews must use the same mark as the sidebar.
- Release builds must include the new source file.

## Task 13: Official harness marks

**Files:** Create Views/HarnessMarkShapes.swift and Tests/MuxHavenMacTests/HarnessMarkTests.swift; modify HarnessMark.swift, ItemDragPreview.swift, SessionOrderDrop.swift and the generated native project. Add NOTICE and an acceptance report.

**Interfaces:** HarnessMarkShapes.shape(for: HarnessKind, displayScale: CGFloat = 1) -> AnyShape?; nil only for Shell. ClawdShape conforms to Shape and accepts displayScale.

- [x] Write a real ImageRenderer regression test against HarnessMark: three agent marks must produce distinct nonblank images for 16/20 points and light/dark.
- [x] Run the regression against the placeholder implementation and inspect its expected failure.
- [x] Add shape coverage, hole/aspect-fit checks and Clawd pixel-edge tests.
- [x] Implement shapes and rendering; update the session drag preview and attribution.
- [x] Run focused tests and render a preview sheet for visual inspection.
- [x] Regenerate release/MuxHaven.xcodeproj and run the release source-inventory policy suite.
- [x] Run swift test, swift build, swift build --product MuxHavenMac and git diff --check. Record actual failures and boundaries.
- [x] Build a local review bundle, review the patch and record acceptance. Commit the completed change.

## Completion

Completed on 2026-10-27. The reviewer-requested Clawd 1× correction passed a red/green cycle. All 664 tests passed with the existing CI serial command, both builds passed, and a local ad-hoc review app was assembled. Bare scheduling failures and all other limits are recorded in the [acceptance report](../reports/2026-10-27-harness-marks-acceptance.md).
