# Native tabs and current main: integration acceptance

Date: 2026-10-29 (Australia/Sydney). Feature branch:
`feat/opencode-native-tabs`. Main baseline: `ab1365a` (shared services, sidebar
frame, Night Slate and IME fixes). Integration commit: `27854a1`; review correction:
`81eaa43`; final runtime corrections: `0c24aef`. The user authorized PR creation and squash
merge after verification; installation and release remain separate actions.

Design: [native tabs](../specs/2026-10-28-opencode-native-tabs-design.md),
[shared-service ownership](../specs/2026-10-29-opencode-shared-services-design.md).
Plan: [continuation and rulings](../plans/2026-10-29-host-tests-native-window.md).
Earlier isolated-window evidence remains in the [window report](2026-10-29-opencode-native-tabs-window.md).

## Conflict resolution and ownership

All 17 conflicts were resolved by combining the features. The native toolbar
retains the new sidebar titlebar/frame and appearance behavior. It removes the
standard title/subtitle item while native tabs are present. Main's marked-text,
input-context and selection changes remain intact.

Local, persistent and remote Host identities and the RPC hello retain native-tab,
aggregate-attention, launch and shared-service capabilities. Both private control
and broker sockets remain. The required broker starts before the optional tab
control server; no process owner or wire identity is replaced.

Shared cleanup previously knew only selected-root families. Regression tests
first exposed unsafe interruption of a survivor's background tab and omission of
an ending client's hidden descendants. Claims now use complete adapter-validated
native membership plus the merged selected/aggregate graph, preserving the 128
historical-session bound, stale/foreign rejection and unconfirmed-history refusal.
An additional failing case covers a parent supplied only by the selected graph.
Legacy cleanup restrictions remain. Cross-capability checks run
through persistent and actual RPC clients.

Main's delayed-initial-SSE regression also failed before its transport readiness
fix was ported to the compact native-tab bridge. No deadline was increased.

## Independent whole-branch review

A fresh read-only review of `ab1365a..27854a1` returned **two Important** findings,
with no Critical or Minor finding. One bounded correction pass added four failing
exact-source Node cases, then repaired:

1. Stale positive permission/form overlays survived a gap and overwrote fresh
   authoritative empty lists. Gaps now invalidate pre-gap overlays and advance a
   hydration epoch; an in-flight pre-gap read cannot restore authority. Last-known
   requests remain available as unconfirmed until a fresh read completes.
2. Activity expiry cleared readiness but retained an infinite retry deadline.
   Invalid readiness now schedules finite hydration, including unchanged tab roots,
   while the existing overflow refusal remains.

The four regressions cover both request kinds, activity expiry/recovery and a
read completing after a malformed-event gap. Existing reply-during-hydration
coverage remains. At that correction the complete Node suite passed **111/111**,
and Python tooling passed **29/29**. Comment shortening preserved the unchanged
production launch limit; no dependency or generic retry worker was introduced.
No second whole-branch review is claimed.

## Combined-runtime follow-up

The real shared-service matrix initially refused End for a resumed fourth TUI.
Private bounded structural traces identified revision-3 session routes emitted
before selected ancestry was known. The strict native validator correctly rejected
them, leaving a report-sequence gap and unconfirmed ownership. A failing exact-source
test reproduces the bounded hydration timeout. The producer now emits a coherent
incomplete revision-2 report until that selected binding exists; Host validation
remains strict and sequence tracking stays intact.

For OpenCode 2.2.0, revision-2 fallback can never authorize selected-only cleanup:
complete native membership and aggregate attention remain required. A parameterized
failing regression covers fallback both before and after established native scope.
Legacy selected-only fixtures identify themselves as 2.1.4; 2.2.0 cleanup fixtures
now supply actual native scope.

A complete empty Home owns no conversation history yet, so first-binding loading
does not invent an ownership gap. Home with background roots does own history;
later gaps remain permanently unconfirmed. Red-green tests cover both cases. The
probe also waits for complete native membership and attention, within its existing
45-second bound, rather than treating selected-session liveness alone as readiness.
Targeted read-only reviews found no further actionable issue in these corrections.

The final exact-source Node suite passes **112/112**, Python tooling **30/30**, and
focused service claims/cleanup/registry/server checks **33 tests**. The embedded
source is **65,455 bytes**; the generated plugin is **65,479 bytes**, below the
exclusive 65,536-byte launch limit. No deadline or cleanup refusal was bypassed.

## Automated checks

The first full serial integration run passed Mac **167**, Ingress **37**, Host
**622**, Core **137**; Host duration **417.338 s**. A later focused split-graph
regression and correction passed **11 tests**. Frozen-source checks after all
review corrections are recorded below when complete.

The initial default-parallel run failed with **29 issues**, concentrated in
monitor/handoff, process-deadline and PTY timing checks. It is retained as a failed
run. Integration uses main's existing explicit `swift test --no-parallel` policy,
running every product test and preserving internal concurrent lifecycle cases.
No product test is excluded and no assertion, memory budget or deadline relaxed.
The two strict-worker checks run separately; the pre-existing private retention
fixture remains opt-in. Serial success does not establish default-parallel
reliability under load.

Final frozen-source `swift test --no-parallel` reports Mac **167**, Ingress **37**,
Host **625**, Core **137**: **966** tests across the four targets; Host duration
**363.351 s**. Three conditional tests are skipped in that normal run: both
strict-worker regressions pass separately with
`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` (**2 tests**, **1.087 s**), while the existing
opt-in private retention fixture remains skipped. The isolated budget test's child
run is not added again to the totals. `swift build` and
`swift build --product MuxHavenMac` pass.

`bash scripts/app/test-build-app.sh` passes: release app/helpers, relocation,
ad-hoc signatures, both localized Strings resolvers, icon/metadata, helper linkage
isolation, short PATH and refusal to overwrite running/untrusted bundles. This is
local assembly evidence; Developer ID signing/notarization is not established.

## Native combined-runtime acceptance

Official OpenCode 2.2.0 shared-service acceptance passes with the corrected Debug
Host (`0620c5884c4fb7d3a72b38a52c0798e4488f5bf000c4a56d9eafd07285a1e75f`):

- Three TUIs share one service and complete three fixture-model turns. Ending a
  fourth TUI resumed into the same conversation preserves its surviving client.
- Attach/focus/resize/detach and client reconnect preserve the service topology.
- Selected configuration A/B reaches only its intended fixture provider; native
  project configuration precedence remains. Editing the source starts a separate
  service rather than silently joining clients on the old configuration.
- Killing this disposable Host closes its owned children and preserves an unrelated
  child. Retained recovery uses a new Host/service generation, retains no private
  endpoint/credential/lease metadata, and normal idle shutdown joins all children.

All cleanup checks pass. Earlier failed attempts remain private diagnostic evidence;
one first-turn timeout was not independently attributed, and subsequent End refusals
led to the readiness, empty-Home and partial-report corrections above. The final
uninstrumented matrix includes configuration isolation. Its single resource sample
establishes no performance or resource-reduction claim.

Native GUI checks against integrated main confirm the single sidebar row, title
removal/restoration, select/close/reopen/Home, empty-strip controls, sidebar toggling,
menu reorder and ordinary GUI quit/reopen reattachment to the same Host PTY. Initial
pointer automation was inconclusive; the final corrected-Host window check confirms
dragging C before A yields **C, A, B** in both the actual window and Host snapshot,
preserves selected A and retains exactly one terminal. The private review app then
quits normally and its owned Host/processes are cleaned.

Final packaged-Host structural tab checks pass: focus/move/close/reopen/Home,
reverse native-command reflection, computed strip hiding and older-client
restoration, canonical presentation consumption and one terminal after the final
tab closes. No provider prompt/reply call is made; owned terminals/processes are
cleaned and the official binary remains unchanged. This RPC scenario does not
itself establish GUI rendering; the separate native-window checks above do.

Packaged Host SHA-256:
`5ffc39d43da960cbce10d96ccf98b37b854014872a7e973be2196b2aca7babe7`.
Official OpenCode SHA-256:
`0614b30fd17c27258b16cd6ea9ab03e1160fa9897e4cefd2d9a5d86f71a0af11`.
The app was assembled before committing the final correction, so its honest build
receipt remains `sourceRevision=81eaa43`, `sourceDirty=true`; its tested source
corrections are now committed as `0c24aef`. No later clean-build identity is claimed.

These checks use fresh private HOME/XDG/project directories, a unique Host
namespace, no inherited credentials and only owned child handles. No user-operated
capture-kit entrypoint, login/trust response or permission decision is automated.

Physical shortcuts/Chinese IME, real-provider permission/form behavior, actual OS
notification clicks and a real reboot remain human acceptance items. Tests and
fixture-model turns do not establish those results. There is no installation,
personal background-Host update, notarization or release qualification here.

## Delivery

Local acceptance is complete for PR integration against main `ab1365a`; the final
runtime source is `0c24aef`. Remote PR checks/reviews, the documentation head and
the authorized squash result are recorded in the PR timeline and delivery message;
local results here are not represented as remote CI.
Private raw evidence remains outside Git; bounded test logs are in the ignored
integration evidence directory. The existing personal Host is observed read-only
before/after: its generation and all **12** original terminal lifetimes remain
unchanged. No personal App/Host was stopped, updated or replaced.
