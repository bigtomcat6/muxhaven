# Harness Marks Completion

- Date: 2026-10-26 (Australia/Sydney).
- Scope: complete Task 13 of the UI icon/status refinement after the user requested the unfinished harness logos.
- Existing design: [visual vocabulary §4.1](2026-10-26-ui-icon-status-refinement-design.md#41-harness-marks).
- Execution: the current request authorizes implementation of that existing scope and obtaining the required official artwork. It does not establish trademark permission or authorize a release/installation.

## Approach

Keep the existing shared HarnessMark initializer. Translate official geometry to native SwiftUI Shapes; Shell keeps the terminal SF Symbol. This follows the existing Task 13 design. Image assets would add resource/loading paths and runtime SVG parsing would add unnecessary complexity. No new dependencies or runtime downloads.

Use secondary monochrome foregrounds in sidebar, Home, launch tiles, status popover and session drag preview. Preserve OpenCode's inset as a lighter tone of the same foreground. Preserve accessibility labels and ended-session opacity.

## Artwork provenance

- OpenCode: official brand asset opencode-logo-light.svg (593 bytes), upstream anomalyco/opencode revision ed74ec82ce1fe3a36da6c0815a935473ef4bb0fb, packages/console/app/src/asset/brand/opencode-logo-light.svg. SHA-256 b47a4fecc77599382e238868e74064bbe92307b0e253a32f0b1a026517a2d2a6. See https://opencode.ai/brand and https://github.com/anomalyco/opencode/blob/ed74ec82ce1fe3a36da6c0815a935473ef4bb0fb/packages/ui/src/components/logo.tsx.
- Codex: codex_new-f14177b03534.svg (2,302 bytes), from OpenAI's installed official desktop distribution 26.1021.31345. SHA-256 0b490f33f9c5b62c7db578f5101497efb87b774720f91b9e878243e761952c52. Preserve the supplied 24 × 24 geometry. Product: https://openai.com/codex/. Brand guidance: https://openai.com/brand/.
- Clawd: the down-arms, open-eyes, both-feet glyph frame from the official Claude Code 2.1.310 distribution. Convert Unicode quadrant blocks into an 18-column, five-row Boolean grid, with twice-tall cells matching terminal proportions. Product/distribution: https://code.claude.com/docs/en/overview and https://www.npmjs.com/package/@anthropic-ai/claude-code. Brand guidance: https://www.anthropic.com/legal/trademark-guidelines.

Only translated geometry is committed; no application binaries or machine-specific source paths. NOTICE identifies the owners and does not claim their marks are covered by the repository's Apache license.

## Plan correction

The previous test requirement that the Clawd column count divide both 16 and 20 points cannot represent the official 18-column frame. Preserve the frame instead, aspect-fit it into the requested box, and snap cell edges to device pixels using the display scale. Horizontal edges round down so the 16-point/1× reduction discards an empty margin column and a solid central body column, preserving both eyes and four separated feet; vertical edges round to nearest. Test pixel alignment at 1× and 2× and inspect actual 16/20-point renders. This is an implementation decision, not a new user design approval.

## Boundaries and verification

Host, PTY ownership, harness detection and status logic stay outside this change. A new Swift file requires regenerating the checked-in native release project and passing source-inventory policy tests. Verify real shared-view renders, shape bounds/holes, light/dark, all Swift tests and both required Swift builds. Record any unrelated failures by name. Build a reviewable local app without replacing the installed version.
