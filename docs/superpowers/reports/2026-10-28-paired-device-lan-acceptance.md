> **Historical draft note (imported 2026-12-02):** This document was written on the old `feat/paired-device-lan` branch (head `94a8aa3`, based on `9afd3b9`) and describes that branch's full implementation and evidence. It is imported for reference into this public draft trial PR, not as a record of the current public main or of a completed merge. The public baseline `1078d7d` remains authoritative for existing app, wire, and local behavior. This checkpoint ports only self-contained Core/Host contracts, identity, transport, trust, and framing pieces; the owner-integrated gateway, service lifecycle, and UI described below are not present yet. The old branch reported independent code review READY after fixes, but that review and the signed two-Mac acceptance remain historical/deferred and must be repeated against the integrated public code. Remote access is not available on main and this draft does not authorize release or distribution.

# Paired-device LAN: local integration and deferred acceptance

Status on 2026-10-29: **code and available local verification COMPLETE; independent whole-branch review and scoped fix rereview READY; signed two-Mac acceptance DEFERRED by the user; distribution GATED**. This report does not accept risk or authorize release. Historical results and artifacts below retain their original source scope; the final clean source and verification are recorded separately.

The scope is directional A → B access to existing terminals, TLS 1.3 pairing and mutual TLS sessions, read-only viewing and exact owner-approved control. Sharing is disabled by default. No SSH, public route, relay, Bonjour, remote files or remote session creation is available. See the [design](../specs/2026-10-28-paired-device-lan-design.md) and [operating/acceptance runbook](../../runbooks/lan-access.md).

## Source and environment

Task 12 started from `1c3e556` on `feat/paired-device-lan`; the preceding native device UI implementation is `8d0e2d1`. This report belongs to the Task 12 commit containing the privacy metadata, integration tests, regenerated project and synchronized package locks. No product API changed in Task 12.

Local machine: Apple Silicon arm64, macOS 26.4.1 (25E253), Apple Swift 6.2.4 (`swiftlang-6.2.4.1.4`, clang 1700.6.4.2), macOS SDK 26.2, XcodeGen 2.45.3. Swift tests use command-scoped `caffeinate -is`, AC power and `--no-parallel`. Native Xcode builds/tests are Cloud-only and were not run or dispatched. Swift Testing's reported target triple is compiler metadata, not the actual installed OS version.

The local assembly is ad-hoc signed and was not launched. Its source receipt records `1c3e556087b9df1f83fcf70166cdd3626efb0ceb`, `dirty: true` (the intended precommit Task 12 changes), schema 1. It is a local candidate, not a clean final-commit release. Bundle identifier `org.muxhaven.local.app`, version 0.1.0 (1); all three executables are arm64, ad-hoc signed, with no Team Identifier. Bundled binary identities below do not establish an executing background Host identity. An ad-hoc app does not prove Developer ID identity, notarization, installation, `SMAppService` runtime attribution or Local Network permission behavior. No existing user Host was replaced or signaled; no permanent agent registration, global Keychain/search-list change, OS permission selection, public endpoint or capture-kit run was performed.

| Bundled binary | SHA-256 | Code-directory hash |
| --- | --- | --- |
| App | `3ee2153a9f6357b0c728253bcdd5aa4fd13dc0b4438cbe0a916745c3576bc0da` | `55fffc23e14e2a9d29ecdeb0b99e26a74737d139` |
| Host | `914248754c61138089063893044364060c94d3ee6f4275b4fbc72daf4a63cfc4` | `fbb1e70405f84a31361ad43c02c071944f342fe1` |
| Hook | `d6a207805621e7153aea3bd88445bf679f1c0d7ad0fd1db932dc58e1401748ed` | `6dd8f685be84bb1909069714d7158d8908240ee7` |

## Local integration proof

`Packages/MuxHavenHost/Tests/MuxHavenHostTests/LANAccessIntegrationTests.swift` runs production `DeviceIdentityStore`/`SecIdentity`, Network TLS, `PairingCoordinator`, `RemoteAccessStore`, `LANHostGateway`, the shared `HostAccessCoordinator`, real synthetic `/bin/cat` PTYs, canonical presentation and `LANDeviceClient`. Identities live in a private disposable Keychain and stores. Listener endpoints are owned loopback addresses, not physical LAN peers. A verified Unix socketpair supplies the local-owner capability. The only injected boundaries record real TLS/application writes or suspend their scheduling; no authentication, permission reducer or terminal implementation is copied into tests.

| Test | Observed contract and limits |
| --- | --- |
| `encryptedPairViewControlRevokeRoundTrip` | Trust starts absent, exact fingerprint approval commits inbound trust without reverse access, pairing and regular channel metadata both report `0x0304` (TLS 1.3), and early data is false. A complete 80×24 canonical reset contains the synthetic Host marker. Viewer input/focus/resize reject before transmission; Host grid/focus remain unchanged. Approved input reaches the PTY. Reconnect has no grant and transmits zero replayed input bytes. Revoke completes while one transport input is held and another is queued; neither forbidden marker reaches the PTY after the barrier, later input rejects, a local marker still round-trips, and the PTY stays live. |
| `plaintextAndUnpairedClientsNeverDispatch` | Plain TCP and a valid but unpaired identity target only the fixture's registered-peer listener. The listener yields zero admitted application channels, the gateway/controller roster remains empty, and local PTY input still succeeds. Broader TLS version/certificate/wrong-pin negatives remain in `LANTLSTests`. |
| `slowSnapshotDoesNotStarveLocalOwner` | A real gateway snapshot write is held while the local Host processes input and canonical preview within a bounded five-second assertion; one attachment remains and the client is unsynchronized until release. Afterwards it synchronizes. This is a local starvation regression, not a two-Mac latency or whole-process-memory benchmark. |
| `packagePrivacyAndBundledAgentMetadata` | Both actual package recipes contain a nonempty Local Network purpose, no Bonjour declaration, and the agent recipe uses the bundle-relative Host/expected namespace. The assembly test separately checks the effective built app, not only source templates. |

Revocation observations above are synthetic PTY/output and transport-admission evidence; they are not packet capture or physical keyboard evidence. Existing authority tests separately exercise a suspended PTY write and queued resize/focus against the completed revocation barrier. All fixture streams, gates, channels, listeners, PTYs and Unix sockets have explicit cleanup.

## Executed red and repair evidence

- First Swift invocation was blocked by the sandbox's normal compiler-module cache restriction, before test execution. Two subsequent test compilation failures were fixture-only noncopyable `Mutex` storage and Swift 6 capture corrections. These are not behavioral reds.
- The executed integration RED ran **4 tests / 1 suite**: `packagePrivacyAndBundledAgentMetadata` failed with exactly **2 issues**, one missing `NSLocalNetworkUsageDescription` in each recipe; all three real transport tests passed. The metadata was then added. The first GREEN ran **4 tests / 1 suite**, zero issues, **0.612s**, exit 0. Existing passing protocol behavior was not presented as newly fixed behavior.
- Initial release-policy run: **115 tests**, **1 failure and 6 errors**, exit 1. The native source-membership failure named the four missing `Remote/*.swift` app sources; one error reported root/workspace/project pins disagreeing. Five watchdog subprocess cleanup errors occurred under restricted process inspection. All original logs were retained. After regeneration/pin synchronization and approved scoped process execution, **115 tests PASS**, **26.843s**, exit 0.
- XcodeGen 2.45.3 regenerated the checked-in project from unchanged `release/project.yml`; the four new app files are members of the native app target. The native project owns no test target, so no artificial test target was added. Root workspace and inner project pins now mirror intentional root dependencies: Swift Certificates 1.21.1, Swift Crypto 5.0.3, Swift ASN.1 1.7.3. Helper copy destinations remain Host in `Contents/MacOS` and Hook in `Contents/Helpers`; generated phase/reference IDs may change without changing these destinations.

## Final local checks

All test/source changes were frozen before the focused runs and subsequent full Swift run. Test logs are retained as private scratch evidence; committed documentation contains only sanitized outcomes.

| Command | Result |
| --- | --- |
| `swift test --no-parallel --filter 'LANAccessIntegrationTests\|LANTLSTests\|PairingCoordinatorTests\|LANHostGatewayTests\|LANDeviceClientTests\|LANSharingServiceTests\|HostAccessCoordinatorTests'` | PASS, **102 tests / 6 suites**, **73.404s**, exit 0. `PairingCoordinatorTests` matched no suite; the real suite was explicitly run next. |
| `swift test --no-parallel --filter 'PairingTests\|DeviceIdentityTests'` | PASS, **18 tests / 2 suites**, **12.001s**, exit 0. Includes actual independent-process reload receipt and same-key renewal. |
| `swift test --no-parallel` | PASS, **1006 tests / 114 suites**, **392.799s**, exit 0. |
| `swift build` | PASS, **4.08s**, exit 0. |
| `swift build --product MuxHavenMac` | PASS, **2.68s**, exit 0. |
| `bash scripts/app/test-build-app.sh` | PASS, exit 0: running-output refusal test **1 PASS (1.672s)**; Release App/Hook/Host builds **69.03s / 2.87s / 2.36s**; effective privacy/agent assertions, deep strict signatures, relocation, both-language Strings and safe refusals. |
| `python3 -m unittest discover -s scripts/release/tests -v` | PASS, **115 tests**, **26.843s**, exit 0. |
| `python3 -B -m unittest discover -s release -p 'test_*.py'` | PASS, **4 tests**, **0.070s**, exit 0. |
| `git diff --check` | PASS, exit 0. Local documentation links, plist syntax, shell syntax and exact three-lock equality also pass. |

The full run contained no compiler warnings/errors or failed assertions. Three defensive cleanup diagnostics in existing unsafe/replaced-path regressions were expected and retained. Swift Testing's test/suite counts above, not the empty XCTest compatibility wrapper, are the executed counts. The broader Task 11 baseline was 1002 tests / 113 suites; that historical result is not substituted for Task 12's fresh full run.

The Release assembly retained five pre-existing compiler-warning sites: `OpenCodeVersionProbe.swift:49` (`posix_spawn_file_actions_addchdir_np` deprecation); `DeviceIdentityStore.swift:118`, `:140`, `:145` (Security API deprecations); and `RemoteAccessStore.swift:114` (unused `withLock` result). No warning suppression or unrelated cleanup was added. The warning-free incremental debug runs do not erase these Release warnings. Exact-output process/mapped-file checks passed immediately before and after assembly; the original candidate was not launched or installed.

## Static packaged UI smoke (simulated)

The controller exercised an owned copy of the ad-hoc candidate with a unique bundle identifier, existing `MUXHAVEN_DEMO=1` and an owned temporary directory in `LSEnvironment`. Only the copied LaunchAgent plist was removed so an ignored demo environment could not register a service; the copy was re-signed and verified. The original assembled artifact remained intact and unlaunched. This modified copy cannot establish the original package's agent or privacy behavior.

Actual native accessibility and rendered pixels showed the Chinese demo banner. Clicking Settings rendered Device access's unsupported state for the Demo Host. Using the actual Devices menu → Pair device opened the native import Form, showing trusted-channel/one-time-secret guidance with import disabled while empty; Cancel returned to Settings. No invitation was entered or copied, no setting/permission choice was changed, and no network/service action was performed. These observations establish static bundled Settings/menu/import/cancel rendering only.

An attempted click on an existing simulated Shell first hit the CUA 30-second timeout. After resetting the tool and rebinding the exact copied bundle, native accessibility confirmed the selected simulated zsh; a subsequent screenshot succeeded in 28.2 seconds and showed the Chinese demo banner and the local simulated terminal prompt `T $` on the rendered canvas. The initial timeout is retained as a recovered tool observation, without an established cause. Local DEMO terminal pixels were obtained; actual remote Scene/WindowGroup, canonical two-Mac rendering, remote-window command scope, physical mouse/grid/IME and transport/system acceptance remain DEFERRED.

The controller then used normal Command-Q, the actual quit dialog and **Keep running and quit**; the tool confirmed App quit. Exact mapped-file checks found no review App, original App or original Host executing from these three artifact paths. No process signals, service registration, real network, permission or clipboard actions occurred. Review-copy normal cleanup is verified; no real terminal lifecycle acceptance is inferred from this demo quit flow.

## Review scope and unresolved gates

This task's self-review checks integration and packaging, not final security approval. The whole-branch reviewer independently inspected identity and SPKI pin derivation; TLS/certificate validity and early-data policy; temporary pairing endpoint isolation; pending trust recovery; trust persistence/revocation; network-to-owner capability boundaries; operation authorization and grant epochs; queue, snapshot and catalogue limits; listener cleanup and interface selection; remote workspace ownership; and signed agent lifecycle. Named local evidence includes `PairingTests.lostAcknowledgementRecoversWithoutSecondApproval`, `HostAccessCoordinatorTests.localReclaimFencesQueuedInput`, `revokeDuringSuspendedWriteCannotRestoreFocus`, gateway slow-snapshot/resource tests, `DeviceIdentityTests.identitySurvivesReloadAndRenewal`, `LANSharingServiceTests` lifecycle failures/restarts, and Task 11 workspace/renderer isolation tests. These are supporting inputs to the completed code review, whose historical findings and final scoped verdict are retained in the [code review record](2026-10-29-paired-device-lan-code-review.md). Signed system/agent runtime acceptance remains unpassed.

No new production API or transport was added to obtain test evidence. The packaging defect found here was missing Local Network purpose metadata; it is fixed in both recipes and tested in the assembled artifact. Actual privacy attribution is still deferred. Earlier task review notes are retained; Task 11's deferred Minor1 is not silently repaired or marked resolved by this task.

| Acceptance gate | Status | Required later evidence |
| --- | --- | --- |
| Final independent whole-branch/security code review | **READY after fixes and scoped rereview** | I1–I3 and assigned Minors closed; no new findings. Deferred migrations and hardware/system gates remain explicit. |
| Two awake, logged-in physical Macs with signed app + bundled agent | **DEFERRED** | Both OS/App/Host/build/signing identities and exact source recorded. |
| Pair/relaunch, acknowledgement loss and directional trust | **DEFERRED** | Actual two-Mac owner approval and persistence. Local tests are supporting evidence only. |
| Same-key endpoint/port change and renewal; wrong-key rejection | **DEFERRED** | Signed app transitions on two Macs, without silent repinning. |
| Local Network attribution and allow/deny | **DEFERRED** | System prompt attributed to correct signed app/agent; denied network leaves local PTY healthy. |
| Keychain unavailable/locked and screen lock/login | **DEFERRED** | User-operated system decisions and signed agent behavior. |
| Older Host and selected-port conflict | **DEFERRED** | Actual package/service UX with refusal and retained terminals. |
| IPv4, IPv6/link-local scope, interface loss/return | **DEFERRED** | Owner-selected physical interfaces and reconnection with original pin. |
| Viewer/grant/deny/expiry/reclaim/revoke | **DEFERRED** | Two-Mac native UI/input and no stale-event admission. |
| Detach/quit, Host restart, connection loss, GUI absence | **DEFERRED** | Signed lifecycle and retained PTYs; reconnect read-only/no replay. |
| Remote window pixels, terminal grid and command scope | **DEFERRED** | Actual remote Scene/renderer/menu interactions. Native model/view assertions and static demo are limited evidence. |
| Alternate screen, scrollback, terminal mouse, Chinese IME/paste | **DEFERRED** | Physical input and grid fidelity in synthetic terminals. |
| Slow-reader latency and memory | **DEFERRED** | Recorded measurement method, duration, baseline/peak/recovery and local responsiveness on both Macs. |
| Pairing and regular-traffic packet capture | **DEFERRED** | Authorized synthetic traffic, TLS negotiation plus no plaintext payloads and negative tests; private evidence only. |
| Developer ID, notarization, installed agent and release | **DEFERRED / GATED** | Repository release workflow only after acceptance; no release dispatched here. |

Unavailable hardware/signing/system-permission/physical-input evidence remains deferred at the user's request. It is not PASS or risk acceptance. The user-operated capture kit was not run. No actual two-Mac, privacy, packet or performance gate is closed by a loopback test or simulated UI.

## Final review fix wave (local code gates verified; scoped rereview approved)

The whole-branch review of `f957c65` requested fixes for the unbounded outbound pairing lifetime (I1), connection-wide failure on unavailable retained-record attachment (I2), and lost typed TLS failure outcomes (I3). The same wave addresses stale control errors (M1), test-fixture descriptor cleanup on setup failure (M2), the unused lock result (M3 narrow cleanup), explicit listener accounting (M4), and stale hosting-address dependence of outbound-only construction (M5). These code changes passed the local gates below; scoped rereview closes the assigned findings, while signed/system/hardware gates remain open. Current-source guarded assembly is recorded separately below from the historical Task 12 artifact.

Binding transport accounting is eight pending handshakes and four established TLS channels **per listener**. One regular and one temporary invitation listener therefore permit sixteen pending handshakes plus four pairing and four regular established channels; regular session viewers remain four. The new actual-listener test holds 4 + 4 established channels while observing 8 + 8 pending handshakes simultaneously, within the application counters. It does not measure kernel backlog, whole-process memory, or two-Mac load.

Legacy Security ACL/API and existing `posix_spawn` migration, expected defensive-cleanup diagnostic capture, marker-write fault injection and the additional optional ACK-before-PTY-completion assertion remain explicitly deferred. No deprecated API is hidden or removed by warning suppression. No native project regeneration is needed because Apps source membership is unchanged.

First fix-wave frozen-source commands (`81bcf97`, before the later SDK enum completeness correction) ran from the repository root, with command-scoped `caffeinate -is` on Swift commands:

| Command | Result |
| --- | --- |
| `swift test --no-parallel --filter 'DeviceAccessModelTests\|RemoteWorkspaceTests\|LocalizationTests\|PairingTests\|LANTLSTests\|LANDeviceClientTests\|LANHostGatewayTests\|HostAccessCoordinatorTests\|LANAccessIntegrationTests\|LANSharingServiceTests'` | PASS, **146 tests / 10 suites**, **78.278s**, exit 0. |
| `swift test --no-parallel` | PASS, **1021 tests / 114 suites**, **386.176s**, exit 0. |
| `swift build` | PASS, **4.07s**, exit 0. |
| `swift build --product MuxHavenMac` | PASS, **2.71s**, exit 0. |
| `python3 -m unittest discover -s scripts/release/tests -v` | PASS, **115 tests**, **26.950s**, exit 0. |
| `python3 -B -m unittest discover -s release -p 'test_*.py'` | PASS, **4 tests**, **0.068s**, exit 0. |
| `git diff --check` | PASS, exit 0. |

The added real TLS regressions check pending approval timeout/cancellation/retry with retained trust; wrong SPKI, expired certificate, peer denial, refused endpoint and authenticated no-hello timeout; repeated unavailable retained-record/removal-race attachment with healthy authority/PTYS and connection preserved; and simultaneous listener admission counts. Native model tests separately check old import completion, old presentation dismissal, request/release error lifetime and typed initial/reconnect/localized outcomes. This is compositional local proof, not a signed two-Mac or actual remote Scene interaction. The existing lost-ACK and wrong-HostID cases also passed. A forced setup failure checks both fixture raw descriptors are closed. The final incremental debug logs have no compiler warnings; earlier Security fixture/compiler warnings remain in the retained iteration logs and are not erased by that result.

## Final current-source verification and artifact

The first fix commit is `81bcf97f47fdf8dd959e0dfef3dbb23536ea1b35`. Its clean-source guarded assembly passed, but Release log inspection exposed a new exhaustiveness warning for the SDK's known `NWError.wifiAware` case. Commit `2d68f4118eb68061f8e7c982414f5a3b9895e15f` explicitly maps that error to the existing unreachable outcome. This is error handling only: it adds no transport, discovery, configuration or privilege. The first artifact is historical and was not selected for runtime review.

The final source was refrozen, then verified again:

| Command | Result |
| --- | --- |
| Same focused Swift filter above, `--no-parallel` | PASS, **146 tests / 10 suites**, **76.283s**, exit 0. |
| `swift test --no-parallel` | PASS, **1021 tests / 114 suites**, **381.766s**, exit 0. |
| `swift build` | PASS, **3.88s**, exit 0. |
| `swift build --product MuxHavenMac` | PASS, **2.65s**, exit 0. |
| `bash scripts/app/test-build-app.sh` | PASS, exit 0. Running-output safeguard **1 PASS, 1.579s**; Release App **17.52s**, Hook **0.20s**, Host **1.22s**. Effective privacy/agent metadata, strict original/relocated signatures/resources, EN/ZH owner Strings, icon/layout/helper isolation and safe refusals pass. |
| `git diff --check` | PASS, exit 0. |

Final logs are retained under `/tmp/muxhaven-final-fix-{focused2,full2,build2,mac-build2,assembly2}.log`. Earlier policy and recipe checks remain **115 / 4 PASS**; their owning inputs did not change in the one-line SDK-case correction. Full verification retained the three expected existing unsafe/replaced-path cleanup refusal diagnostics and had no failing assertions or compiler warnings. Release retained exactly the three existing `DeviceIdentityStore.swift:118,140,145` Security API warning sites; the new enum warning and unused-lock warning are absent. The existing posix_spawn migration is still deferred; it was not recompiled in this incremental assembly and is not claimed fixed.

Exact-path process and mapped-file checks found neither the original feature App/Host nor the old owned review-copy App/Host running immediately before or after final assembly. No process was signaled. The final original artifact was not launched or installed by the fix implementer; any later controller smoke requires its own separately recorded source and scope.

`build/MuxHaven.app/Contents/Resources/runtime-build.json` records schema 1, commit `2d68f4118eb68061f8e7c982414f5a3b9895e15f`, **dirty: false**. All binaries are **arm64**, **ad-hoc signed**, with **no Team Identifier**. Later evidence-only documentation commits do not alter these executable inputs. This proves local clean-source provenance; it is not Developer ID, notarization, installed-service or distribution acceptance.

| Final bundled binary | SHA-256 | Code-directory hash |
| --- | --- | --- |
| App | `8a06c6435ff150c968f5ee6e588d3326463d6bd09df859049a844900c645d854` | `abac657fae2a75ac4ef48434dc4bfeec3dde7382` |
| Host | `fd8c4d2706d14262759c086745d46ce40a79665586b50ff6031ed34e05e113a0` | `a86e1743a28ac5c14333b7b660e6baea3d213296` |
| Hook | `d6a207805621e7153aea3bd88445bf679f1c0d7ad0fd1db932dc58e1401748ed` | `6dd8f685be84bb1909069714d7158d8908240ee7` |

I1–I3 and assigned Minors are implemented with the local proof described above. **Scoped independent rereview is READY**, with I1–I3 and assigned M1/M2/M4/M5 closed, M3 unused-result cleanup closed, and no new Critical/Important/Minor finding. The independently authored verdict is retained in the [code review record](2026-10-29-paired-device-lan-code-review.md); implementer self-review was not substituted for it. Every signed/two-Mac/system/physical/packet/performance/remote-Scene/distribution gate in the earlier table remains deferred or gated. No risk acceptance, Cloud dispatch, merge or release is implied.

## Controller closure and final-source static UI check

The whole-branch range was `9afd3b9..f957c65`; its single combined fix wave was `f957c65..bc9fc36`, with executable source `2d68f4118eb68061f8e7c982414f5a3b9895e15f`. Independent scoped rereview found every assigned finding addressed and no new Critical/Important/Minor issue. Legacy Security/posix_spawn migrations, expected diagnostic capture and the specified optional coverage remain deferred; signed/two-Mac/system/physical/packet/performance/actual remote Scene gates above stay unpassed. The controller inspected the final 1021/114 full-test summary, both build logs, source-only versus documentation changes and current clean artifact receipt. No source/test changes follow those verified commits; closure edits are documentation only.

A separate modified DEMO copy of the clean final artifact was re-signed with a fresh bundle identity, existing DEMO environment and owned temporary directory; only its copied LaunchAgent plist was removed to prevent registration even if the environment were ignored. The original artifact remained intact and unlaunched. Actual native accessibility/actions showed the Chinese demo banner and Devices → Pair form with empty import disabled. The controller typed only the nonsensitive label `Synthetic draft`, cancelled to Settings, reopened the form and observed the label/invitation empty with import disabled. It then cancelled and used normal Command-Q → Keep running and quit. The tool confirmed App quit; exact mapped-file checks found no final review App/Host, old review App, or original App/Host running. No invitation, real identity/network permission or service enablement action occurred. This establishes current static editor/presentation/cancel/menu wiring; it does not establish authenticated pairing cancellation in a signed remote window. Real TLS and model regressions provide the narrower composed proof described above.

The initial final-copy `getApp` call requested a 55-second timeout but the tool reported 4196.3404 seconds before returning the DEMO home state; the cause is unknown. Later actions succeeded in roughly 0.9–17.1 seconds. These are retained tool observations, not application/network performance measurements. No new terminal pixels, actual remote Scene or physical input acceptance is inferred from this check.
