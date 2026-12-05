> **Historical draft note (imported 2026-12-02):** This document was written on the old `feat/paired-device-lan` branch (head `94a8aa3`, based on `9afd3b9`) and describes that branch's full implementation and evidence. It is imported for reference into this public draft trial PR, not as a record of the current public main or of a completed merge. The public baseline `1078d7d` remains authoritative for existing app, wire, and local behavior. This checkpoint ports only self-contained Core/Host contracts, identity, transport, trust, and framing pieces; the owner-integrated gateway, service lifecycle, and UI described below are not present yet. The old branch reported independent code review READY after fixes, but that review and the signed two-Mac acceptance remain historical/deferred and must be repeated against the integrated public code. Remote access is not available on main and this draft does not authorize release or distribution.

# Paired-device access: LAN-first design

Date: 2026-10-28

Status: Approved by the user on 2026-10-28. The [implementation plan](../plans/2026-10-28-paired-device-lan.md) was approved on 2026-10-28; code implementation and available local verification are complete, with independent code review READY after fixes. Signed two-Mac acceptance remains deferred; see the [acceptance report](../reports/2026-10-28-paired-device-lan-acceptance.md).

Source baseline: `9afd3b9` on `main`.

## 1. Intent and scope

The user wants to pair two Macs, then view or control one Mac's MuxHaven sessions from the other. A saved device represents a trusted identity, independently of the network address used to reach it. The intended future connection order is local network first, then an explicitly configured remote route. The current delivery implements only the local network route. All cross-device pairing and application traffic must be encrypted and authenticated.

For this delivery, Mac A initiates access to Mac B. B owns the terminal processes, canonical terminal screens, session records and provider monitoring. Pairing A with B authorizes A to view B; it does not authorize B to access A. A control grant is a separate, session-specific decision made on B.

Success means the user can pair once, select the saved device, view its existing sessions over the LAN, request control of a selected terminal, and reconnect safely after a network interruption. Ordinary connection failures preserve the pairing record. Host restart preserves device identity but changes the runtime generation and invalidates attachments and control grants.

Included:

- Local-network sharing, disabled by default, on an explicitly selected interface/address.
- One-time pairing and saved device identities, with local device revocation.
- Saved-device connection using a numeric IPv4 or IPv6 endpoint.
- Read-only session catalogue, observed status and terminal presentation.
- Explicit per-session control request, approval, release and local reclaim.
- Safe reconnection and preservation of the owning Host's terminals.
- English and Simplified Chinese UI through the existing strings system.

Deferred:

- Remote-route discovery, public listeners, NAT traversal, relay servers and SSH transport.
- Bonjour/mDNS discovery, which would introduce unencrypted discovery traffic.
- Remote terminal creation/recovery, record deletion, metadata mutation and Host maintenance.
- File browsing/transfer, automatic clipboard synchronization, screen sharing and browser/mobile clients.
- Unattended control approvals and availability before user login or while the owning Mac sleeps.

This specification changes the planned first dual-Mac transport from SSH to authenticated LAN TLS. It preserves the PTY ownership, canonical-screen, single-controller and explicit remote-write authorization requirements of the [local Host lifecycle design](2026-10-16-local-host-lifecycle-design.md). Historical documents remain implementation history; this specification does not claim LAN access already exists.

## 2. Architecture and ownership

```mermaid
flowchart LR
    C[Mac A: device connection and remote window] <-->|TLS 1.3| N[Mac B: network endpoint in muxhaven-host]
    N --> R[Shared Host authorization and control arbitration]
    L[Mac B: local GUI] -->|Existing private Unix IPC| R
    R --> H[PersistentTerminalHost and canonical terminal state]
```

The regular LAN listener runs in B's existing per-user background Host. It must not create a second PTY owner or depend on the GUI staying open. The GUI owns user interaction for enabling sharing, pairing approval, control approval and revocation. B's existing explicit quit/end-task choices remain authoritative for its own terminals.

Both verified local-owner requests and network requests enter one control authority. A network endpoint cannot construct a local-owner request context, and the legacy Unix socket must not be forwarded to another machine. Device authentication happens before session operations can be dispatched.

Implementation boundaries:

| Location | Responsibility |
| --- | --- |
| `Packages/MuxHavenCore` | Foundation-only device/session references, permissions, control state and typed remote data contracts |
| `Packages/MuxHavenHost` | Device trust, network transport, remote protocol, session projections and shared control arbitration; no AppKit/SwiftUI |
| `Apps/MuxHavenHostService` | Host startup and opt-in listener lifecycle wiring |
| `Apps/MuxHavenMac` | Device management, pairing/control confirmations and a dedicated remote workspace model/window |

Reuse the existing canonical screen, presentation encoder and renderer attachment. New code remains in focused `Remote`/service files. A dedicated transport framework, plugin registry or second status adapter system is outside this change.

## 3. Device identity and connection policy

Keep these concepts distinct:

| Concept | Meaning |
| --- | --- |
| `DeviceID` | Identity derived from the SHA-256 fingerprint of a device's canonical DER SubjectPublicKeyInfo; only an authenticated key establishes this identity |
| `HostID` | Existing identity of the owning Host namespace/catalogue, bound to the authenticated peer by its hello response |
| Host generation | Identity of the current Host runtime; changes after Host restart |
| Saved device | Peer identity pin, display label, trust state and last configured LAN endpoint; the label and address are not authority |
| LAN endpoint | Numeric address, port and IPv6 scope where required; replaceable connection information |
| Remote session reference | `(HostID, TerminalSessionID)` for route/window identity |
| Control grant | Permission for one peer connection and attachment in one Host generation and control epoch |

B maintains the authoritative inbound trust and permission record. A saves B's identity pin and endpoint. An endpoint update preserves pairing only if the peer proves possession of the previously trusted key. Key loss or replacement requires a new pairing in this delivery; neither the display name nor a familiar IP can repair trust.

The client entry point connects a saved device rather than an arbitrary unscoped Host address. This delivery resolves that device's saved LAN endpoint and makes a TLS connection. If the route is unavailable, show the device as unreachable and preserve its pairing. The user can update its address independently of pairing, but connection still requires the original identity.

Future policy, recorded as a boundary rather than implemented fallback:

1. Attempt known LAN candidates with a bounded attempt budget.
2. On network reachability/timeout failure, attempt that same device's explicitly configured remote route.
3. Require the same peer identity and permissions on every route; never pair again merely because the route changed.
4. Identity mismatch, revocation, authorization denial and incompatible protocol are actionable errors, not triggers to try another route silently.
5. Replace an active connection explicitly, invalidate its grants, obtain a new snapshot and require new control authorization. Route switching must not replay input.

Do not add an unused remote endpoint implementation or claim fallback in the current UI. The LAN connector reports typed network, identity, authorization, compatibility and cancellation outcomes so future connection selection can distinguish them without changing terminal ownership.

## 4. Encrypted pairing and trust

Each participating installation has an application-scoped TLS identity with a P-256 signing key and an X.509 certificate. Private keys live in Keychain and are never embedded in the application, exported in invitations or stored in ordinary preferences. Certificates are trusted by their paired public-key pin within MuxHaven, not by installing a system-wide root certificate.

TLS is provided by Network framework, with TLS 1.3 as the minimum version. Disable early data. Use `NetworkConnection`/`NetworkListener` where they support the required bounds and lifecycle; preserve explicit framing and resource validation. `swift-certificates` is the selected X.509 construction library, with the reviewed compatible release pinned during implementation. Security/Keychain supplies the TLS identity. Certificate/key generation and background `SecIdentity` access must be proven in the first implementation slice before session access is connected.

Pairing flow:

1. B's local owner enables sharing, chooses a LAN interface/address and selects **Add device**.
2. The Host opens a temporary TLS pairing listener and issues a single-use invitation valid for 120 seconds by B's monotonic clock. It contains a format version, numeric pairing and regular service endpoints, B's public-key pin and a cryptographically random 256-bit invitation secret.
3. The user transfers the invitation from B to A through a trusted user-operated channel. A validates B against the invitation pin before transmitting pairing data. Address entry without a trusted pin is insufficient for initial pairing.
4. A supplies its device certificate during TLS. The pairing endpoint checks certificate validity/usage and TLS proof of private-key possession; this does not yet make A trusted. On this temporary endpoint, only the pairing exchange is accepted, with the invitation secret sent inside TLS. Session requests are rejected.
5. B shows a local confirmation naming the proposed device and fingerprint. Confirmation binds to that exact public key and invitation attempt; a client-supplied display name cannot identify or approve a device.
6. B atomically records A as a viewer allowed to request control, consumes the invitation and acknowledges pairing with B's Host identity and regular endpoint. A commits B's pin after the acknowledgement. Until then A retains that pin as pending pairing state. If the acknowledgement is lost, a regular mutually authenticated connection to the endpoint already present in the invitation can confirm the existing trust; success promotes the pending record, without creating another identity or replaying approval.
7. Close the pairing connection. Subsequent application connections use the regular endpoint and require mutual TLS with registered device identities. Expiry, cancel or success closes the temporary listener. Limit pairing to one pending attempt and rate-limit invalid secrets.

The regular endpoint rejects unknown, invalid or revoked identities. There is no accept-any-certificate setting, unencrypted connection mode or TLS downgrade path. A generic certificate validation callback must not bypass these policies. Certificate replacement with a different key cannot silently update a pin. Expired certificates are connection errors; the implementation must support local certificate renewal with the same key so an existing public-key pairing can remain valid.

Revocation is stored on B and immediately closes that device's connections, cancels pending requests and invalidates its control grants. Removing a device on A closes A's connection and removes A's trust record for B; the UI distinguishes this from revoking A on B. Disabling sharing closes the LAN listeners and network attachments while retaining B's local terminals and saved pairings for later explicit re-enablement.

All cross-Mac pairing, catalogue, presentation, heartbeat, input and control traffic travels inside TLS terminated in the owning Host. IP/port/traffic metadata and portions of a TLS handshake remain observable network metadata. Existing same-machine GUI/Host Unix IPC retains its private-directory and peer-UID protection; it is not described as an encrypted network connection.

## 5. Listener and macOS lifecycle

Sharing is off by default. Enabling it binds only to the owner-selected active LAN interface/address; do not bind to `0.0.0.0` or wildcard IPv6. IPv6 link-local endpoints carry an explicit scope. Record the selected policy and regular service port in protected per-user storage. Initially allocate an available regular port, then reuse that port on Host restart; a conflict is a visible error requiring an explicit endpoint change.

If the interface disappears or its address changes, stop the old listener, mark sharing unavailable and display the new endpoint when the same selected interface can be rebound. Do not silently broaden to another interface. The peer's cached address may require a manual update; automatic address discovery is deferred. LAN locality is a routing choice and never an authentication mechanism.

Use `NSLocalNetworkUsageDescription` and the existing `SMAppService` ownership. Validate the signed app and its bundled agent, including permission denial, Keychain unavailable, screen lock and network changes. A denied or unavailable network feature must leave the local Host operational. Never switch to plaintext or generate a replacement identity to bypass a Keychain failure.

The Host runs in the logged-in user's session. Testing establishes behavior on awake, logged-in Macs; reboot-before-login and sleep availability are not promised. An older running Host reports that LAN access is unavailable; the app uses the existing explicit Host update flow rather than replacing an active Host automatically.

## 6. Remote protocol and permissions

Define a versioned remote envelope with explicit message tags. Do not expose the complete synthesized local `HostRequest.Operation` schema as a network API. Reuse suitable presentation/status value data after an allowlist projection. The network transport creates an authenticated peer context from TLS and B's trust store; client-supplied device IDs or role fields cannot grant authority.

Hello carries the supported remote protocol range, negotiated capabilities, authenticated Host ID, current generation, a fresh connection ID and build identity. Reject incompatible peers visibly. Session requests refer to the connection/generation and existing terminal identity, never a PID. Use Host-generated IDs, monotonic deadlines and per-connection sequences instead of trusting the other Mac's wall clock.

Initial remote operations:

| Operation | Authorization |
| --- | --- |
| Hello, catalogue subscription, bounded history pages, preview | Verified viewer |
| Attach/detach terminal presentation | Verified viewer; always read-only at attach |
| Request/release control | Viewer allowed to request control; request creates no input grant |
| Keyboard, paste, mouse, focus, resize | Current synchronized attachment with current control grant and expected input sequence |
| Pair/revoke/approve/reclaim/sharing settings | Local-owner context only; pairing messages use the isolated temporary endpoint |
| Create/recover/terminate/forget/metadata/appearance/Host update or stop | Unavailable in this remote protocol revision |

A read-only viewer cannot change B's dimensions, application focus reports, metadata/read acknowledgements, appearance or processes, including when the control slot is vacant. Enforce this at the Host for every request, even if the GUI already disabled an action. Terminal input can itself run destructive commands; a control grant is not a sandbox for shell execution.

The catalogue projects only fields needed for display: terminal identity, labels/group display, display-only working directory, observed activity/process state and timestamps. Do not send launch environment, command argv, provider credentials, recovery/configuration file references or local executable paths as incidental catalogue fields. Provider status retains its existing evidence and compatibility limits. Remote viewing does not create new approval/completion evidence.

## 7. Shared control authority

One arbiter owns the control state for local and network attachments. Preserve verified local-owner behavior and add explicit remote read-only attachment. Network code must not maintain an independent controller map outside the local RPC authority.

Remote request behavior:

- A names one attached, live terminal. B receives one pending request for that device/terminal, valid for 30 seconds by B's monotonic clock.
- B's local confirmation includes device, terminal and existing controller; acceptance atomically revokes the previous grant before granting the new one. Rejection or expiry leaves control unchanged.
- A grant binds device, TLS connection ID, Host generation, terminal, attachment and a new control epoch. Subsequent input/focus/resize validates all of these and the next expected sequence.
- Keyboard, paste, mouse and PTY resize move together in this delivery while remaining distinct permissions in the contract. A viewer displays the canonical character grid with scrolling/letterboxing.
- B can reclaim control immediately through an explicit local action. Ordinary local focus or merely viewing a terminal does not silently approve a remote takeover.
- Release, detach, device revocation, connection loss, generation change and sharing disable invalidate the grant. No old request or queued input becomes valid again if the same device reconnects.

Send an authenticated heartbeat every 5 seconds; after 20 seconds without a valid response, close the connection and invalidate its control grants. Transport closure revokes immediately when observed. B's reclaim action does not wait for heartbeat expiry. The client disables input as soon as it detects loss or loss of synchronization.

Reconnection creates a fresh connection and read-only attachment. It never restores control automatically. When B's GUI is absent, existing read-only access can continue; new control approval remains pending until expiry unless the local owner opens the GUI. Unattended-control policy is deferred.

## 8. Presentation, ordering and bounded resources

The Host remains the sole PTY reader, canonical emulator and terminal-generated device responder. The client receives Host-generated presentation data, not raw PTY output. Copy/select and local scroll position belong to the viewing client.

Attach acknowledgement includes attachment identity, canonical columns/rows, generation and snapshot identity. Send a complete reset snapshot followed by strictly ordered presentation updates. Snapshot creation and subscription registration must preserve the existing gap-free attachment contract. Snapshot chunks have bounded declared lengths and sequence; apply the completed snapshot only after validation. Keep input disabled until synchronization and any control grant are both confirmed.

Initial protocol bounds:

- Maximum encoded frame: 1 MiB, checked before allocation/decoding; maximum input payload per operation remains 64 KiB.
- Snapshot chunks: at most 256 KiB of decoded presentation bytes each; one snapshot in progress per connection, at most 64 MiB total decoded presentation, within the existing terminal limits.
- Queued network presentation data: at most 1 MiB per attachment; queued input: at most 64 KiB per control grant. On exhaustion, disable that input connection or invalidate/resynchronize the presentation; do not silently drop a middle VT update.
- At most four authenticated network clients and two attachments per client in the initial delivery, with separate bounded pre-authentication admission. Reserve local-owner responsiveness regardless of remote admission pressure.

Use chunked scheduling so catalogue/control/heartbeat traffic can progress between snapshot chunks. A slow peer must not block canonical parsing or local terminal interaction. Oversized messages, impossible sequence, generation mismatch and malformed messages fail visibly and close or invalidate only the affected remote connection/attachment as appropriate.

Deliver input, focus and resize in order through a bounded pipeline. Do not wait for an application round trip before transmitting every individual key event. Server acknowledgements report the highest accepted sequence; they do not prove a shell command finished. Only coalesce consecutive resize events when no intervening input/focus ordering is changed.

Connection/control epoch changes discard unsent input. An uncertain acknowledgement never triggers automatic replay of keyboard, paste or mouse bytes. A sequence gap or unknown input result disables the affected input path and requires explicit reconnection/control review. There is no promise of exactly-once shell-command execution.

## 9. Remote workspace behavior

Use a dedicated remote workspace model/window and reuse terminal/pure display components. Do not reuse local `AppModel.start`, global appearance setup, local Git probing, recovery offers, background Host refresh or end-all-on-quit behavior for a remote Host.

Device UI flow:

1. B: Settings → Device access → Enable LAN access → Add device → copy invitation → approve the presented device.
2. A: Devices → Pair device → import invitation → connect to the saved device.
3. A: device window shows B's session list and selected terminal, initially **Read-only**.
4. A: **Request control** → **Waiting for approval** → **Controlling**, or a visible rejection/expiry.
5. B: show watching/controlling device identities and **Reclaim control** / **Revoke device** actions.

Show pairing, reachability, synchronization and control as separate state. Device status includes **Connecting on local network**, **Connected on local network**, **Unavailable**, **Identity changed**, **Access revoked** and **Incompatible Host**. Do not present remote fallback as operational in this delivery. A saved device can be relabelled without changing its identity.

Remote directory strings are display data, never A's local filesystem paths. The first delivery omits remote Git branch probing and external file-opening actions. Viewing does not mark B's sessions read or change B's organization. Closing A's remote window/GUI releases its attachments and control, while B's process lifecycle follows B's own Host actions. No terminal content is persisted on A by default.

## 10. Delivery structure and acceptance

First land shared contracts and an identity/TLS slice. Then Host authorization, encrypted transport and remote UI can be developed independently against those contracts and fakes. A single integrator owns shared changes to `HostRPCServer.swift`, local control arbitration, `TerminalHost`, `Package.swift` and app scene wiring.

The implementation plan must cover these slices in order:

1. Foundation contracts and the saved-device/LAN connection outcome model.
2. Keychain identity, certificate generation, pinned TLS pairing and regular mutual TLS, with malformed/unknown/revoked peer rejection.
3. Shared Host authorization and controller arbitration, explicit remote read-only attachments and local consent lifecycle.
4. Versioned catalogue/presentation transport, bounds and safe reconnection/input ordering.
5. Device management and a remote window using the actual service through an opt-in listener.
6. Native two-Mac and signed-bundle acceptance, with performance observations and residual limits recorded.

Observable acceptance requirements:

- Pairing survives app/Host relaunch; changed IP can be updated without changing trusted identity. A different key at the old address is rejected.
- Pairing and all session traffic are TLS protected. Tests reject plaintext, old TLS, wrong pins, unknown peers and revoked peers. Use synthetic content for packet-capture verification without recording real user sessions.
- A viewer's direct protocol attempts to input, resize, focus, take control or call excluded operations fail at the Host, including when no controller is attached.
- Local and remote control cannot coexist. Pending approval, denial, expiry, stale consent, reclaim, revoke, disconnect and old-epoch input are exercised through the production authority.
- Detach/disconnect/sharing disable preserve the owning PTY/session identity. Loss of connectivity never becomes a successful Agent result.
- Reconnect first verifies identity and generation, then resynchronizes. Queued input and stale grants never resume automatically.
- Host restart, network switch, address/port conflicts, permission denial, locked/unavailable Keychain, slow readers, truncated frames, large snapshots, sequence gaps and clock differences have bounded, visible failure behavior.
- A never probes B's paths on A or invokes local-only appearance/maintenance/quit mutation as a remote client.
- Character-grid fidelity, alternate screens, scrollback, terminal mouse, resize and Chinese input/paste are accepted on actual Macs; both local and remote sessions remain responsive under an artificially delayed client.
- Documentation and UI describe only the LAN route as available. Future LAN-first/remote-second selection can consume the typed connection outcomes without changing device trust, Host ownership or permission checks.

Run the repository's required Swift/package/UI/assembly checks for the affected implementation. A simulated transport, a single-Mac loopback connection or unit tests alone do not establish two-Mac, signed-app or system-permission acceptance. This documentation change itself requires only reference verification and whitespace checks.

## 11. Security review and references

Before enabling remote control in a distributable build, review the implemented pairing trust transition, network-to-local-owner boundary, per-operation permissions, control revocation races, certificate/Keychain lifecycle and resource limits. Keep an evidence record of the reviewed implementation and remaining two-Mac acceptance; a design document alone is not security validation.

- [Existing TerminalHost boundary](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/TerminalHost.swift)
- [Existing local RPC authority](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Service/HostRPCServer.swift)
- [Existing socket trust boundary](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Service/HostSocket.swift)
- [Existing GUI-side Host client](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Service/RemoteTerminalHost.swift)
- [Existing terminal input delivery](../../../Packages/MuxHavenHost/Sources/MuxHavenHost/Client/TerminalConnection.swift)
- [Existing local presentation/Git probing](../../../Apps/MuxHavenMac/SessionPresentationStore.swift)
- [Apple: structured concurrency with Network framework](https://developer.apple.com/videos/play/wwdc2025/250/)
- [Apple: TLS options](https://developer.apple.com/documentation/network/tls)
- [Apple TN3213: identity and Network framework guidance](https://developer.apple.com/documentation/technotes/tn3213-moving-from-multipeer-connectivity-to-network-framework)
- [Apple TN3179: local network privacy and agents](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
- [Swift Certificates and ASN.1](https://www.swift.org/blog/swift-certificates-and-asn1/)
- [TLS 1.3: early-data replay considerations](https://www.rfc-editor.org/rfc/rfc8446.html#section-2.3)
- [mDNS protocol and discovery visibility](https://www.rfc-editor.org/rfc/rfc6762.html)
