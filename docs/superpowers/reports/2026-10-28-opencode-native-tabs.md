# OpenCode 2.2.0 native window tabs

The [2026-10-29 continuation report](2026-10-29-opencode-native-tabs-window.md)
records subsequent Host repairs and actual native-window interaction checks.
The results below retain the earlier execution's evidence and limitations.

Execution date: 2026-10-29 (Australia/Sydney). Integration base: `9afd3b9`.
Design/plan: [design](../specs/2026-10-28-opencode-native-tabs-design.md),
[14-task plan](../plans/2026-10-28-opencode-native-tabs.md).

Status: implementation and bounded real-TUI structural acceptance are present.
Native window/human acceptance remains open; final branch review is below. This is not
release, installation, real-provider or physical-input qualification.

## Implemented behavior

One OpenCode terminal remains one sidebar entry, one Host PTY and one canonical
screen. The toolbar projects OpenCode's own root tabs, titles, order, route and
flags. Explicit top selection targets that root even when another tab needs input.
Sidebar activation, selected-row activation and Command-J select the oldest live
request; child ownership remains exact. Viewing, read acknowledgement, typing,
rendering, heartbeat and replying do not navigate to the next request.

New opens native Home without creating a conversation or submitting a prompt.
Close and reopen preserve the terminal; drag and keyboard movement use stable
root/neighbor anchors. Notification payloads contain structural destinations;
legacy payloads retain plain terminal navigation. Input authority remains with the
actual synchronized controlling attachment. Read-only actions wait for explicit
Take Control, never acquire it themselves.

The launch-scoped plugin supports native tabs only for exact official 2.2.0.
External presentation requires complete accepted reports, all actual attachments'
rendered acknowledgement, a bounded lease and computed strip-collapse/pane-growth
proof. Uncertainty restores/retains native presentation. Old-client admission
waits for native restoration proof before its first canonical frame. No binary,
user-global harness setting or shell startup file is modified. Existing v1/2.1.4
compatibility code remains historical; no old version was installed or probed.
Already-running bridges are not upgraded by rebuilding the GUI.

## Evidence classes

| Check | Result and boundary |
| --- | --- |
| Exact embedded JavaScript | 98/98 Node tests pass after conditional-node, virtual-child, output-fence and actual-frame regressions; one source remains below 64 KiB. Synthetic SDK/renderable boundaries, not real-provider evidence. |
| Python smoke tooling | 19 offline tests pass; import-safe, exact-version refusal, isolated environment, native modal stop, wire-frame consumption and owned cleanup covered. |
| Swift focused regressions | Tasks 1–13 completion gates pass. Task 14 command regressions pass 11/11, including hydration, last-close ordering and exact timeout. |
| Full Swift | Base: 33 issues / 514 Host tests. Final correction run: **32 issues / 566 Host tests**; Core 132, Ingress 33 and Mac 153 pass. The final run includes a direct-launch `.notRunning` case beyond the earlier failure families; attribution remains open. |
| Swift build / Mac product | Pass before final review; final source checks below. |
| App assembly | Guarded packaging, relocated ad-hoc signatures, resources in both languages and safe refusals passed. No installation; ad-hoc signing does not establish notarization. |
| Existing selected-session / first-turn | Installed official 2.2.0: both pass with disposable candidate Host. First-turn uses only a loopback fixture model, not an account/provider. |
| Native tab structural runner | Pass on installed 2.2.0: focus/move/close/reopen/Home, fixed native next-tab command, resize, computed hide, legacy restore, last-close and owned cleanup. RPC readiness means consumed frames, not a rendered GUI toolbar. |
| Personal App and Host | Running installed builds were inspected and preserved. Neither was killed, replaced, installed over or used as a fixture. |

## Runtime identity and isolation

The installed official runtime was resolved and verified as **2.2.0**, with SHA-256
`0614b30fd17c27258b16cd6ea9ab03e1160fa9897e4cefd2d9a5d86f71a0af11`.
Each run checks inode/device/size/mtime and hash before/after. Private run files,
raw logs, concrete session IDs and machine-specific paths remain outside Git.
Each TUI uses fresh 0700 HOME/XDG/TMP/project paths, no inherited credentials,
private 0600 files, a random Host namespace and an owned catalogue. The seed
server stops before the production Host creates its TUI. All endpoints are local.

The native runner opens three empty roots after the initial healthy binding,
then exercises production Host commands and plugin geometry. It submits zero
model prompts, permission/form replies, trust/login answers or arbitrary terminal
keys. Native command dispatch is separate from a physical shortcut. The existing
first-turn fixture scenario is separately labelled and refuses non-base native
input modes. No private capture-kit entrypoint was executed.

## Native and human acceptance matrix

| Interaction | Status / evidence |
| --- | --- |
| One sidebar entry / same PTY across native close-last | Pass in real-TUI structural RPC check; one-entry Mac model regression also passes. |
| Direct select versus oldest permission/form / exact child | Synthetic Mac/Host/Node tests pass; real-provider case **notRun**. |
| New/Home, focus, stable reorder, close/reopen | Pass in real-TUI structural run; physical toolbar interaction remains open. |
| Native next-tab synchronization | Fixed public command dispatch passes; physical shortcut **notRun**. |
| Computed hide, resize and old-client restore | Real-TUI computed hide and legacy restore pass; resize preserves verified external state. Synthetic protocol/layout/admission coverage also passes. |
| GUI toolbar / overflow / window drag / sidebar toggle | **blocked**: an isolated candidate window was launched, but automation returned only after its 10-minute disposable Host timeout. Returned window showed Host unavailable, not the tab interaction. No toolbar acceptance claimed. |
| Drafts and scroll anchors across tab switches | **notRun** with real user input; implementation preserves the native TUI and renderer attachment. |
| Chinese marked text / physical focus | **notRun**; AppKit marked-text/layout regressions pass but are not physical IME acceptance. |
| GUI quit/crash/reopen, plugin reload, shape changes | Synthetic lifecycle/lease/HMR tests pass; full native-window scenarios **notRun**. |
| Unsupported runtime/vertical/ambiguous/oversized layout | Synthetic fail-closed tests pass; uninstalled runtimes were not probed. |
| Read-only explicit Take Control | Actual synthetic RPC grant/revocation tests and Mac intent tests pass; multi-window physical case **notRun**. |
| Provider A visible, B permission, C form | **notRun**: user-operated procedure only. No provider or approval decisions automated. |
| B notification click / reply B leaves C / explicit next | Synthetic transition/payload/navigation tests pass; native banner/provider case **notRun**. |
| OS notification mute/coalescing/click | **notRun** in person; screen sharing can suppress banners. |

## Preliminary failures and repairs

The smoke client's first canonical-frame detector initially omitted Swift's nested
wire-enum payload. A failing offline regression now covers the actual shape.
Real 2.2.0 also retains empty invisible conditional nodes in the outer row and
OpenTUI ScrollBox exposes content children through a virtual list. Both caused
conservative native fallback; failing exact-source regressions preceded narrow
repairs. Candidate strip/ancestor ownership, uniqueness, geometry and scan budgets
remain enforced. The unrelated virtual-list parent check was removed.

Closing a native tab changes membership before the new SDK scope finishes loading.
The Host previously failed that admitted command at its incomplete intermediate
report. Regression tests now require waiting within the original two-second
window, without admitting another command or confirming incomplete evidence. Native last-close Home may also precede the asynchronous membership commit; only both final postconditions can confirm.
Peer/grant loss and expiry remain failures. One initialization run also lost
monitoring before binding; later outcomes do not erase that observed failure.

## Final checks and review

Pre-review checks: `swift build`, Mac product build, Node 93/93, Python
19/19 and `git diff --check` pass. The final full Swift run remains red as recorded
above. App assembly passed again after the final runtime repairs. A fresh
whole-branch review follows this report's initial commit.

The final packaged Host also passes the complete native structural scenario.
It reports App/Host build `0.1.0 (1)`, source `2b62490`, dirty=true (Task 14
repairs were not yet committed), status revision 3 and launch revision 3.
Packaged Host SHA-256:
`68b398fed38f58f088ce5e8805ae6da4dcbe057c94a97fa9b873f8b22f30df83`.
This is a local ad-hoc review build, not a published release.

Real-TUI production Host SHA-256:
`9fea0e7f9352619a577ef1f3b4ac9993f15b5c0876a74d2f182bff390053ef35`.
Its runtime identity is development / unknown, status revision 3, launch revision
3; the hash identifies the executing candidate rather than a fabricated build
number. The native window attempt used the packaged App from source `2b62490`
(App source is unchanged by Task 14), with a unique disposable bundle identifier,
and that independently started candidate Host. After the delayed automation
response, the owned Host/PTY cleanup was confirmed and SIGTERM was sent only to the identity-verified owned empty GUI; graceful
GUI quit acceptance is not claimed. Read-only launchd inspection found no running service for
that disposable identifier and confirmed the personal registered Host still had
its original parent bundle, arguments and PID. A separate bounded read-only
background-record audit timed out; complete registration-store immutability is
not claimed. No notification permission, trust
or provider dialog was accepted. The window attempt is **blocked**, not passed. No merge, push, release, local installation or background Host update is
included in this work.

## Upstream contracts

Pinned official sources used to verify API and structural assumptions:
[plugin context](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/plugin/src/tui/context.ts),
[native app layout and commands](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/app.tsx),
[configuration](https://github.com/anomalyco/opencode/blob/v2.2.0/packages/tui/src/config/index.tsx),
[OpenTUI ScrollBox delegation](https://github.com/anomalyco/opentui/blob/v0.7.0/packages/core/src/renderables/ScrollBox.ts),
[renderer frame and title controls](https://github.com/anomalyco/opentui/blob/v0.7.0/packages/core/src/renderer.ts).


## Fresh branch review and correction pass

A fresh read-only `gpt-6-astra` review of `9afd3b9..aba8c1c` returned three P2
findings, graded Important by their effect on users. No Critical or Minor finding
was reported. The author performed one test-first correction pass; no second
review is claimed.

1. **Canonical first-frame ordering.** Geometry/control receipts and PTY output
   are independent channels. The old receipt-only gate was temporarily restored
   for the regression: a legacy client was admitted while restored bytes were
   held, and its first canonical frame lacked `NATIVE_CHROME`. All three safety
   assertions failed. The corrected gate requires the private unpredictable
   transaction token consumed from ordered output as well as the geometry receipt.
   Both arrival orders work; wrong/stale tokens and timeout do not admit a client.
   The marker is suppressed before ordinary title delivery. A real RPC/PTY test
   now verifies the first canonical frame contains restored chrome and the normal
   session title survives. Missing proof fails only the new admission.
2. **Explicit retry after restoration timeout.** A fresh attachment starts its
   own bounded restoration transaction even after an expired attempt. The expired
   attachment stays failed, late proof cannot admit the retry, and heartbeats
   never start a retry loop. The failing regression covered both negotiated and
   legacy retries before the fix.
3. **Owner-distinct request IDs.** Selected-status admission now uses a typed
   kind/owner/request key, consistent with the aggregate projection. A negotiated
   root/child collision first failed with invalidSnapshot; after the fix both
   requests survive, replying to one retains the other, root recovery binding and
   the previous result remain unchanged, and true duplicates still fail.

Focused bridge/presentation/real-RPC admission checks pass **35/35**; including
command regressions, the final correction gate passes **46/46**. An additional
root/child parameterized regression exposed last-close Home being cancelled when
the displayed route was a child. It now uses the validated active root tab, still
requiring the final empty membership, Home route and matched receipt. Exact-source
Node checks pass **98/98**, including absent renderer/output APIs, missing tokens,
frame timeouts, no-owned-node restoration, idempotence and cleanup. A timeout is
never a presented-frame proof. The production source remains below 64 KiB after
leading indentation compaction. The first full Node correction run exposed two
missing-renderer cleanup regressions and stalled; only the verified owned test
runner was normally stopped. Its corrected full rerun passed, and no orphan
worker remained.

The official 2.2.0 structural scenario also passed with the corrected debug Host
(`b40627d6ae9343421f88ad96e4cb264ba1119a85950bd42b02905d5f73036f59`),
including the in-band output fence. Final frozen-source gates and the final
packaged Host result are recorded below. Native GUI, physical input, provider and
OS notification acceptance remain open as listed above.


## Final frozen-source verification

The correction pass's final full Swift run executes **566 Host tests** and still
reports **31 issues** in router, locator, handoff and PTY EOF timing families.
No new native-tab regression failed in that run. Core **132**, Ingress **33** and
Mac **153** pass. These results do not attribute every timing failure to the
baseline and do not establish a green branch-wide suite.

`swift build`, `swift build --product MuxHavenMac`, Node **98/98**, Python
**19/19**, guarded app assembly/relocation/resource/signature checks and
`git diff --check` pass. Exact embedded production source: **64,914 bytes**.
The final packaged Host again passes the full official-2.2.0 structural scenario,
including geometry plus canonical output proof, native tab operations, old-client
admission, one PTY after last close, owned cleanup and unchanged official binary.
It reports **0.1.0 (1)**, source **aba8c1c**, dirty=true (this correction pass),
status revision 3 and launch revision 3. Final packaged Host SHA-256:
`3e5aae006023b72f70e7df9aa8016e28a35d2959c935fa241609781abacb8336`.
The same final packaged Host also passes selected-session binding and the
loopback-fixture first-turn scenario, with owned cleanup and unchanged official
binary in both runs. No installation or real-provider/native-window acceptance
is implied.

The full suite remains red, so integration/release readiness is withheld. The
feature branch, managed worktree and ignored evidence workspace are retained.
All three review findings have targeted RED→GREEN evidence; the known-red
branch-wide gate and physical/provider cases remain open. No second review,
push, merge, installation or personal Host replacement was performed.


## Execution rulings and costs

- Task 1: Ruling: continue with focused regression gates while full-suite acceptance stays open — the unchanged baseline already fails; full Task 1 gate was executed (Core/Mac green, Ingress/Host red with timing-sensitive existing failures), build passed — cost if wrong: a new timing regression could be hidden; final baseline comparison and full runs remain mandatory.
- Task 3: Ruling: keep transport negotiation and projection publication separate until Task 4 — a successful welcome alone cannot manufacture complete revision-3 blocks — cost if wrong: native tabs remain unavailable until projection support is present, while revision-2 selected status continues.
- Task 4: Ruling: an explicitly incomplete tab projection may omit background graph members while selected status continues — complete lists remain strictly validated, unknown membership disables controls/hiding and retains pending requests — cost if wrong: deferred native presentation until a full resynchronization.
- Task 7: Ruling: add client-local PresentationUpdate.synchronization, explicitly refused by WirePresentation — control(false) cannot distinguish a read-only grant from a reconnect gap, so actual attachment readiness and pending intents need a separate local signal — cost if wrong: an additional internal enum case to maintain, with no new legacy wire tag.
- Task 7: Ruling: make Local actor capability/attach/readiness witnesses explicitly async — concrete forwarding otherwise chose protocol default implementations and dropped revisions — cost if wrong: callers now await these already-actor-isolated methods; no ownership change.
- Task 8: Ruling: compact embedded JavaScript whitespace to retain the existing 64 KiB launch budget — one exact source, no generated duplicate or runtime minifier — cost if wrong: source readability is reduced; exact-source Node tests protect semantics.
- Task 8: Ruling: retain four counters in the plugin own public ephemeral memory across reload — resetting report/generation counters made valid reloads look stale to the Host; native session storage remains untouched — cost if wrong: reload synchronization stays unavailable until a new bridge lifetime.
- Task 9: Ruling: keep internal synchronous attachment API for existing screen callers, but gate production Local/RPC attachment return asynchronously and all first-frame delivery — this preserves retained screens and existing tests without blocking the terminal queue — cost if wrong: internal callers may receive a deferred stream, while RPC fails only the new admission after two seconds.
- Task 10: Ruling: perform the shared native demo/window exercise in Task 14 with the owned candidate instead of launching an intermediate candidate here — that task owns build identity and native acceptance reporting — cost if wrong: toolbar sizing/overflow visibility remains unproven until that acceptance step.
- Task 12: Ruling: allow explicit commands independently of external presentation mode — a valid native-fallback TUI still supports exact request navigation; Host capability/generation/attachment authorization remains required — cost if wrong: unavailable source operations return a typed error rather than gaining authority from visible chrome.
- Task 13: Ruling: fence callbacks and queued UI updates by view owner, actual attachment and control generation — stale view callbacks must not authorize or clear a replacement attachment — cost if wrong: conservative cancellation requires another explicit activation.
- Task 13: Ruling: separate pointer selection from row activation and expose keyboard Return/accessibility activation — a selection plus tap is one command, while selected-row activation remains repeatable — cost if wrong: native interaction needs separate acceptance and uncommon input paths may require adjustment.
- Task 13: Ruling: invalidate rendered leases while preserving report-sequence highwater across restoration, incomplete scope and legacy handoff — replayed readiness or late hide receipts must not hide an unconfirmed native strip — cost if wrong: native fallback can remain visible until the next five-second heartbeat after handoff.
- Task 14: Ruling: reuse the repository guarded build/run tooling instead of adding a kill/build script suggested by build-run-debug — AGENTS.md protects active user terminals and an established build script already owns packaging — cost if wrong: no new Run button; explicit candidate launches remain separate from packaging.
- Task 14: Ruling: allow only empty invisible zero-layout conditional siblings in the pinned outer row — actual official 2.2.0 retains a conditional node there, and strict child count disabled hiding; visible/occupied/nonempty siblings still refuse — cost if wrong: layout drift falls back to native or the owned node restoration rather than broadening the selector.
- Task 14: Ruling: validate exact parentage on the candidate strip/ancestor/sibling chain, not every edge exposed by unrelated virtual renderables — official OpenTUI ScrollBox.getChildren delegates to content children whose parent remains content; requiring direct parentage globally rejected valid real layouts — cost if wrong: unrelated malformed virtual trees consume the bounded scan and fall back; target-chain ownership, uniqueness, cycle/depth/node budgets remain mandatory.
- Task 14: Ruling: keep an admitted tab command pending across incomplete scope hydration within its original two-second deadline — real close changes membership before the fresh SDK scope completes; incomplete evidence still cannot confirm or admit a command and authorization/peer loss still cancels — cost if wrong: unavailable operations can wait up to two seconds before typed unconfirmed failure.
- Task 14: Ruling: permit only last-tab close's temporary Home-with-prior-membership observation while waiting for both Home and empty membership — official native close commits route and tab storage separately; incomplete/interim states cannot confirm the command — cost if wrong: a competing Home action can leave the waiter pending until its original two-second deadline, without another outbound action.
- Task 14: Ruling: mark the isolated native-window exercise blocked and preserve all physical/provider cases as notRun — the GUI tool took about 29 minutes to return, after the owned Host's ten-minute limit cleaned it up; the returned unavailable window is not interaction evidence — cost if wrong: native toolbar sizing, drag, focus/IME and notification acceptance remain open before daily-use/release claims. Personal installed Host remained the original PID and service registration, and only the verified owned empty GUI was normally terminated.
- Final: Ruling: add a private per-transaction outputFence and suppress its ordered public title control at the Host canonical boundary — separate sockets cannot establish that restored pixels were consumed; both proofs are required and timeouts are failures — cost if wrong: missing output/frame capability keeps native fallback or rejects only the new admission; one additive private field and marker contract must be maintained.
- Final: Ruling: keep physical toolbar/overflow/drag/sidebar/window acceptance blocked — the owned window tool timed out after Host cleanup — cost if wrong: native layout or activation defects remain possible until in-person acceptance.
- Final: Ruling: keep physical shortcuts, IME, drafts and scroll anchors notRun — synthetic attachment tests are not keyboard/input-method evidence — cost if wrong: daily-use input regressions remain unqualified.
- Final: Ruling: keep real-provider permission/form ordering and replies notRun — the approved structural driver never submits these and the capture procedure is user-operated — cost if wrong: provider delivery shapes can still differ from synthetic fixtures.
- Final: Ruling: keep native notification delivery/mute/banner clicks notRun — fake delivery proves structural payload/routing only — cost if wrong: OS-level notification behavior remains unqualified.
- Final: Ruling: keep full GUI crash/reopen and arbitrary plugin replacement notRun — bounded fixtures do not establish arbitrary native plugins — cost if wrong: uncommon runtime combinations may fall back or fail a new attachment.
- Final: Ruling: limit runtime claims to official 2.2.0 — future/unsupported runtimes were not installed or launched — cost if wrong: compatibility remains native fallback/unavailable until separately verified.
- Final: Ruling: retain full-suite failure attribution as unresolved — final Host failures vary from the known-red baseline and cannot all be labelled pre-existing — cost if wrong: new timing regressions could remain among them; integration acceptance stays open.
- Final: Ruling: retain branch/worktree and leave install, personal Host replacement, notarization and release untouched — none is authorized and full-suite/native-human gates remain open — cost if wrong: delivery requires a later explicit integration/acceptance step.
- Final: Ruling: retain ignored scratch evidence instead of deleting it while full-suite acceptance is red — the finishing workflow stops integration on failing full tests and the logs are needed for attribution — cost if wrong: local scratch remains until acceptance is resolved; no product runtime or user session changes.

## Deferred minors

None reported by the fresh reviewer.


## Last correction and delivery checks

After the child-route last-close correction, the repeated full Swift run reports
**32 issues in 566 Host tests**, including
`directLaunchUsesResolvedExecutableWithShortPathAndReusesLookup` (`notRunning`).
This additional failure is not silently classified as an old baseline failure.
Core 132, Ingress 33 and Mac 153 pass; all 46 focused correction regressions pass.
Both builds and guarded packaging pass again. Unchanged embedded-source Node
98/98 and Python 19/19 results remain applicable.

The final packaged Host passes the complete official 2.2.0 native structural
scenario again, with matching geometry/output proof and owned teardown. Final
Host SHA-256:
`5d54c4471dc9044b7de30a19ed76a133b5f170119f24e3a3ca1487d3fe169bde`.
Its identity is 0.1.0 (1), source aba8c1c, dirty=true for the correction pass,
status revision 3. The official OpenCode hash remains unchanged. The earlier
frozen-source hashes above are retained as historical intermediate evidence.

The additional direct-launch case passed once in an isolated rerun (0.156 seconds).
That focused pass does not erase its full-run failure or establish a root cause.
