# Lucide loading ring and shared animation resources

Date: 2026-10-27. Builds on `ca0722e`. Approved scope: use the selected Lucide
loading-ring asset, retain closed-source compatibility of that asset's license,
and share compatible glyph resources and continuous animation phase.

## Asset and license

The unmodified `loader-circle.svg` from Lucide is bundled as
`Resources/ThirdParty/lucide-loader-circle.svg`. Its Git blob ID is
`cc065ca41b26aadf640ed2bbd9828f72796a9332`. The complete upstream license is
bundled as `Lucide-LICENSE.txt`, blob
`718bb3f0e44153809972abed31839375804bf652`. Both local blob IDs were checked
against the fetched upstream files. `Lucide-NOTICE.md` records provenance and
runtime adaptations.

The asset is covered by Lucide's ISC license, which permits use, modification
and distribution for any purpose with the copyright and permission notice
retained. It does not require publishing the application's source. The complete
upstream text includes its notices for Feather-derived icons as well. See
[Lucide's license](https://lucide.dev/license). This change adds the asset and
notices; it does not relicense the repository.

SwiftPM processes these files into the Mac target's existing resource bundle.
Existing app assembly copies that complete bundle. A resource test resolves and
decodes the shipped SVG and reads the license from that same bundle. No new
runtime library or package dependency was added.

The checked-in native Xcode project includes the renderer in the app's Sources
phase and all three Lucide files in the resources-only bundle. The renderer uses
the existing `Strings.resources` locator, which checks the packaged app and
adjacent-executable layouts first. Only SwiftPM builds compile its generated
accessor fallback for test helpers; native targets do not need that accessor.

## Implementation

- Working uses the gray Lucide arc rather than the twelve-spoke highlight cycle.
  The current macOS decodes the SVG directly through public `NSImage` APIs.
- Glyphs are rasterized only on a cache miss. A main-actor-owned cache keys on
  glyph, size, resolved color and backing scale, with FIFO retention bounded to
  64 images. Active layers retain their image after a cache eviction.
- Compatible renderers reference the same immutable `CGImage`. Every display
  location still owns its lightweight presentation layer and visibility state.
- Continuous rotations and breathing use a common media-time epoch converted
  into each layer's time coordinate. Late arrivals and restored icons join their
  peers' phase. Completion/failure bounces retain their individual transition
  timing.
- There is no shared per-frame observable state or new frame timer. Native
  visibility, Reduce Motion, stale status, mouse transparency and accessibility
  behavior from the previous optimization are retained.

Static Home group-summary glyphs are outside this per-session animated-icon
change. Session identity and Host behavior were not changed.

## Functional verification

All 27 targeted status tests passed. New coverage checks the Retina ring,
immutable image sharing, independent color/scale variants, bundled SVG/license,
and synchronized late-arrival/resume phases for rotation and breathing. The
phase regression reports six real phase-distance failures with per-instance
start times and passes with the shared epoch.

The phase unit test keeps unhosted layers within one run-loop turn: yielding
with no native window can cause Core Animation to discard those test animations.
Actual playback is checked separately in a native window, rather than inferred
from unit-test animation metadata alone.

An independent read-only review found no remaining code blockers after checking
the cache, clock conversion, resource packaging and provenance.

The native mixed-status occlusion scenario recorded eight active effects while
visible, zero while covered by its opaque test window, and eight after the
cover was removed. A separate visual inspection confirmed the selected thin
gray arc in both sidebar and toolbar, with the loading rings aligned.

## Fixed-content probe

Optimized before/after executables used the actual `ca0722e` and new status
components with the same fixed sidebar/toolbar layout and Core library. Only
label formatting was stubbed. The new executable contained the actual SwiftPM
resource bundle. No real terminal or Host connection was used.

Each condition ran sequentially in a foreground window, settled for 3 seconds,
then supplied eight usable interval CPU samples after discarding the first
`top` reading. All ten requested indicators were visible.

| Condition | CPU median | Observed range | Active / moving glyphs | Unique model rasters |
| --- | ---: | ---: | ---: | ---: |
| Previous segmented animation, ten icons | 0.0% | 0.0–0.4% | 10 / 10 | 10 |
| Shared Lucide ring, ten icons | 0.05% | 0.0–4.9% | 10 / 10 | 2 |
| Shared Lucide ring, effects disabled | 0.0% | 0.0–3.9% | 0 / 0 | 2 |

The new animated case also reported zero rotation-phase spread. Movement was
detected from presentation transforms as well as image content, so rotating a
single cached image is correctly recognized as motion.

These short measurements are near the tool's precision floor and include
sporadic unrelated view work. They do **not** establish a further CPU reduction
relative to `ca0722e`; the earlier 56% to 3% comparison belongs to the preceding
optimization and is not reused as a result for this change. The new probe does
verify the ring renders, all ten animations continue, phase is aligned, and
image objects are shared. GPU/WindowServer cost and whole-app energy were not
measured.

Private probe sources, interval readings and JSON telemetry are retained in the
temporary `muxhaven-lucide-benchmark` directory. The probes self-terminate and
contain no terminal transcripts or credentials. The installed app and real
sessions were not modified by these checks.

## Checks before integrating updated main

- `swift test --no-parallel`: passed, 650 tests across the four targets
  (Mac 78, Host 441, Ingress 18, Core 113). The memory-budget child run also
  passed and is not counted twice.
- `swift build`: passed.
- `swift build --product MuxHavenMac`: passed on macOS.
- `git diff --check`: passed before commit.

Full-suite tests used the same serial mode that passed the previous baseline;
this change does not claim to repair the baseline's parallel timing sensitivity.

## PR integration

Integrated main at `6179d2895d489086178f42886f6e73b94c944c1c`, including the
native project source-inventory gate. That gate initially rejected the missing
renderer membership. Regenerating the project added the renderer and Lucide
resources without changing the existing Host/Hook copy phases.

Final review also caught the renderer's direct use of `Bundle.module`, which is
not generated for the native app target. The production resource tests now use
`Strings.resources` too. The first locator recheck exposed five missing-asset
assertions under the SwiftPM test helper; the conditional SwiftPM fallback fixed
them, and all 27 targeted status tests passed. Packaged app lookup remains first.

At that integration point, the full serial suite passed 676 tests (Mac 83,
Host 462, Ingress 18, Core 113; memory-budget child not counted twice). Both
required SwiftPM builds passed. The 109 release-policy tests, four provenance
tests, project plist lint and read-only native workspace loading also passed.
No native archive, Cloud build, signing or release was performed.

Before publication, main advanced again to
`9490959ab170c49d83cf19720ffdeb746357c802` with retained finished-turn elapsed
time. The final integration preserves that behavior and all four upstream
elapsed tests, alongside the Lucide glyph-resolution check. Independent review
found no remaining overlap blocker. The UI specification now describes the
implemented glyph, rendering and visibility behavior.

Final combined-tree verification passed 680 serial Swift tests (Mac 87,
Host 462, Ingress 18, Core 113; memory-budget child not counted twice),
`swift build`, and `swift build --product MuxHavenMac`. The native source
inventory check and diff checks passed again. The fixed-content measurements
above preceded these packaging/elapsed integration changes and were not rerun.
