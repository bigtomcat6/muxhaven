> **Historical draft note (imported 2026-12-02):** This document was written on the old `feat/paired-device-lan` branch (head `94a8aa3`, based on `9afd3b9`) and describes that branch's full implementation and evidence. It is imported for reference into this public draft trial PR, not as a record of the current public main or of a completed merge. The public baseline `1078d7d` remains authoritative for existing app, wire, and local behavior. This checkpoint ports only self-contained Core/Host contracts, identity, transport, trust, and framing pieces; the owner-integrated gateway, service lifecycle, and UI described below are not present yet. The old branch reported independent code review READY after fixes, but that review and the signed two-Mac acceptance remain historical/deferred and must be repeated against the integrated public code. Remote access is not available on main and this draft does not authorize release or distribution.

# Paired-device LAN access

This implementation lets Mac A view existing terminals on Mac B over an explicitly selected local-network endpoint. B must approve each control grant. Sharing starts disabled. Reverse access requires a separate pairing. There is no SSH, public fallback, relay, Bonjour discovery, remote file access or remote terminal creation.

Implementation and local tests are available on the feature branch. Distribution remains gated by the [acceptance report](../superpowers/reports/2026-10-28-paired-device-lan-acceptance.md), final security review and signed two-Mac evidence. Local loopback and ad-hoc assembly do not satisfy those gates. The [paired-device design](../superpowers/specs/2026-10-28-paired-device-lan-design.md) supersedes the earlier SSH roadmap for this delivery.

## Transport admission accounting

Each listener reserves at most eight pending handshakes, each with a ten-second timeout, and at most four established TLS channels. A regular listener and one temporary invitation listener can coexist, giving an aggregate application limit of sixteen pending handshakes plus four pairing and four regular established channels. Regular session viewers remain limited to four. Invitation expiry bounds the temporary listener lifetime. These are application counters, not a kernel backlog or whole-process memory guarantee. The combined-listener local regression observes both established and pending allocations simultaneously; it is not physical LAN/load acceptance.

## Pair and connect

1. Keep both Macs awake and logged in. Check Settings for the executing App and background Host identities on both Macs. An older Host requires the existing explicit **Update Background Host** flow; preserve active terminals and handle any refusal. Rebuilding the GUI does not update a running Host.
2. On B, open Settings → Device access. Select the intended active interface/address, enable LAN sharing, and verify the displayed endpoint. The regular port is persisted; port conflicts or a lost address produce visible unavailability. Do not select a wildcard or configure a public route.
3. On B, choose **Add device**, then explicitly **Copy invitation**. An invitation expires after 120 seconds on B's monotonic clock. Transfer it privately to A; do not include it in a screenshot, report, issue or log. Creating or observing an invitation does not copy it automatically.
4. On A, use the Devices menu or Device access settings to import the invitation. Compare the full device fingerprints on the two Macs. On B, approve the exact pending attempt and A's fingerprint. A enforces its own 120-second monotonic deadline for the complete outbound attempt, including waiting for approval. Cancel or dismiss the import sheet to close that attempt; this does not disable sharing or cancel B’s invitation. Timeout/cancellation retains pending trust for recovery. If the acknowledgement is lost, use the saved pending device to reconnect: regular mutual TLS can recover the already committed directional trust without another approval. Never substitute another key to work around an error.
5. Connect the saved device on A. Its dedicated window shows B's existing catalogue and terminal presentation. Retained history can remain visible after its in-memory screen is gone; selecting such an item reports unavailable for that request while the connection and other attachments remain usable. Exited terminals whose in-memory screens remain are still viewable. Paths are display text, with no local filesystem/Git probing. A synchronized viewer can select, scroll and explicitly copy text; it cannot input, resize B's grid, report focus, mark a session read, edit metadata or administer the Host.
6. A requests control for one terminal attachment. B sees the requesting device, terminal and current controller and explicitly approves or denies that exact request. Requests expire after 30 seconds. Only a synchronized current grant enables keyboard, paste, terminal mouse, focus and resize. B can reclaim control at any time.

Closing a remote window disconnects its client without ending B's terminals. GUI absence never grants consent automatically. Reconnect starts read-only with a fresh connection and snapshot; uncertain or queued input is discarded rather than replayed. Heartbeats are sent every five seconds; missing valid responses for 20 seconds closes the connection, while observed transport loss invalidates control immediately.

## Change endpoints, revoke and recover

- Edit A's saved label/address/port when B's endpoint changes. This retains the expected key and Host namespace. For IPv6 link-local addresses, select A's own outgoing interface; B's interface index is not portable to A. The software does not discover or guess replacement endpoints.
- **Identity changed** is a stop condition: verify which Mac and identity should be trusted. Changing the address does not authorize a key change. A changed Host namespace also needs review. There is no certificate-error bypass or automatic pin replacement.
- On B, revoke A in the inbound roster to persist distrust, close its connections and invalidate pending requests/grants. On A, forget B in the saved outbound list to close A's connection and remove A's saved pin. Forgetting outbound access does not revoke the separate inbound direction.
- Disable sharing on B to close the listeners and remote attachments while preserving local PTYs and saved pairings. Re-enable only with the intended interface/address. A conflict, vanished interface, unavailable Keychain or network denial must not stop local terminals or select another transport automatically.
- Certificate validity uses wall-clock time; invitation/control expiry uses monotonic time. Correct an incorrect system clock through the owner's normal system workflow. Identity loading renews certificates within 30 days of expiry using the same existing P-256 key; `DeviceIdentityStore.renewEnrolled(namespace:now:)` exercises the same production path after an explicit enrollment. The SPKI fingerprint stays unchanged. There is no separate renewal button or key-export step. Missing enrolled keys, enrollment mismatches or unavailable Keychain fail visibly instead of creating a replacement identity. The background Host reopens only the enrolled namespace and never needs the desktop. Signed production enrollment remains closed until a disposable signed trial proves the effective Keychain ACL pins the exact code hash; ad-hoc development enrollment is a separate lane. Unlock/login/permission decisions belong to the user; do not delete Keychain items or change global trust to bypass a failure.

## Connection failure recovery

A changed pinned key is reported as identity changed and is never automatically replaced. Invalid certificates or an ambiguous peer authentication rejection report access denied; an ambiguous TLS alert does not prove revocation. Unreachable endpoints and timeouts have separate localized recovery messages. A remembered local hosting address does not gate ordinary outbound IPv4/global-IPv6 access: the outbound-only coordinator uses a validated, unused loopback binding, while an explicitly selected interface supplies local scope for IPv6 link-local destinations. The real inbound listener continues to require the selected active address/interface.

## Packaging and privacy

Both `scripts/app/Info.plist` and `release/Info.plist` declare `NSLocalNetworkUsageDescription`. Neither declares Bonjour services. The local assembly test checks the effective packaged purpose and the bundled `Contents/Library/LaunchAgents/MuxHavenHost.plist`: `BundleProgram` must resolve to `Contents/MacOS/muxhaven-host` in the app, with a namespace matching the app identifier. This is structural attribution evidence only. A per-user `SMAppService` agent is not assumed exempt from Local Network privacy.

Run from the repository root:

```sh
swift test --no-parallel --filter LANAccessIntegrationTests
swift test --no-parallel
swift build
swift build --product MuxHavenMac
bash scripts/app/test-build-app.sh
python3 -m unittest discover -s scripts/release/tests -v
git diff --check
```

The assembly command produces an ad-hoc signed `build/MuxHaven.app` without installation. Its running-bundle checks must remain enabled. If the exact app/Host output is in use, leave it intact and resolve ownership/idle state through the existing authorized flow; never force-stop user terminals. New app sources require the prescribed XcodeGen 2.45.3 regeneration and synchronized root/workspace/project package pins. Native Xcode builds/tests run in Xcode Cloud only; local SwiftPM and assembly checks do not authorize Cloud dispatch, signing, release or publication.

## Later two-Mac acceptance

The user deferred this stage. Record PASS, FAIL or DEFERRED for each row in the acceptance report, with source commit, App/Host identities, both OS versions, signed bundle identity/team and sanitized evidence references. Use only owned synthetic terminals and explicitly authorized peers. Do not automate permission, login, Keychain or screen-lock choices.

1. Use the signed app and its bundled agent on both awake, logged-in Macs. Verify actual Local Network prompt attribution and allowed/denied behavior, Keychain access and screen lock, GUI quit/relaunch and agent persistence. Repeat with an old Host and a deliberately occupied selected port.
2. Exercise pair/relaunch, lost acknowledgement recovery, same-key endpoint change and certificate renewal, wrong-key rejection, IPv4, IPv6/link-local scope, interface loss/return and connection loss/Host restart. Confirm visible failures without replacement identity, public fallback or local PTY loss.
3. Exercise viewer restrictions, explicit grant/denial/expiry, local reclaim, revocation, detach/quit, GUI absence and reconnect read-only behavior. Use synthetic alternate-screen, scrollback, terminal mouse and Chinese IME/paste cases; compare physical grid fidelity and focus behavior. Programmatic Unicode/preedit tests are not physical IME evidence.
4. Delay a remote reader under authorized synthetic output. Record measurement method, duration, local response latency and process-memory baseline/peak/recovery on both Macs. Code byte caps and a five-second local liveness assertion are not a measured process-memory/performance acceptance result.
5. For pairing and regular sessions, privately inspect an authorized packet capture for actual TLS negotiation and the absence of plaintext invitation/session/input payloads, alongside negative TLS/authentication tests. Marker absence alone does not prove encryption. The [private capture kit](../../scripts/harness-capture/README.md) is user-operated; do not run it automatically or record real terminal payloads. Keep captures private and commit only sanitized outcomes/evidence identifiers.

Final security review must cover trust transitions, certificate/Keychain lifecycle, network-to-owner boundaries, every permitted operation, resource bounds and revocation races. Resolve findings and finish the deferred gates before remote control enters a distributable build. This runbook does not accept risk on the owner's behalf.
