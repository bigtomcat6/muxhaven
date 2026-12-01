# Managed LAN identity Keychain boundary

Date: 2026-12-02
Status: code and synthetic tests only; signed production trial outstanding
Base: public `8ac07cc`

## Problem

The previous `DeviceIdentityStore` derived its Keychain ACL from
`ProcessInfo.processInfo.arguments[0]` and required both
`Contents/MacOS/MuxHavenHostRuntime` executables inside one desktop bundle. The
managed Host runs from its published
`Application Support/.../Runtimes/<build>/MuxHavenHostRuntime.app`, so it could
not open the enrolled key. That also made the process's own argv/layout an
implicit authority instead of an explicitly verified publication.

## Boundary

`DeviceIdentityStore` now consumes `DeviceIdentityEnrollmentEvidence`:

- `namespace`;
- the running desktop App bundle and its verified `HostCodeSignatureTrust`;
- the exact published managed Host bundle and the `HostSupportBundleTrust`
  returned by `HostCodeSignatureVerifier.supportBundle(at:expectation:)`,
  including the arm64 Host CodeDirectory hash.

`enroll(_:)` re-verifies both bundles, requires one consistent publisher/package,
derives the desktop main executable from the signed bundle's `Info.plist`, and
derives only `Contents/MacOS/muxhaven-host` from the verified Host publication.
The development lane creates one nonextractable key whose ACL contains exactly
those two executable paths. The marker records the two principal identities so
a later enrollment cannot silently claim different principals.

The background Host calls `loadEnrolled(namespace:)`: it opens the durable
settings directory and Keychain handle, never locates the desktop, never creates
a missing key, and never replaces an enrolled identity when access fails.
`renewEnrolled(namespace:now:)` renews the certificate with the same key.

The signed production lane validates the same evidence and then throws
`DeviceIdentityError.signedProductionACLUnverified` before any settings or
Keychain write. A path-derived `SecTrustedApplication` does not prove that the
effective ACL rejects a same-path executable with a different code hash. That
lane remains fail-closed until a disposable signed Keychain trial establishes the
exact effective ACL behavior.

## Desktop and Host call sites

Desktop, on an explicit owner-scoped LAN enrollment:

```swift
let desktopTrust = try HostCodeSignatureVerifier.trust(
    of: Bundle.main.bundleURL,
    expectation: HostCodeSignatureExpectation(
        identifier: namespace, kind: expectedKind, teamIdentifier: nil))
let published = try await deployment.inspectPublished(publishedBundleURL)
let hostIdentifier = "\(published.namespace).hostruntime.\(published.key.rawValue)"
let hostTrust = try HostCodeSignatureVerifier.supportBundle(
    at: published.bundleURL,
    expectation: HostCodeSignatureExpectation(
        identifier: hostIdentifier,
        kind: expectedKind, teamIdentifier: desktopTrust.teamIdentifier))
let identity = try store.enroll(DeviceIdentityEnrollmentEvidence(
    namespace: published.namespace,
    desktopBundle: Bundle.main.bundleURL,
    desktopTrust: desktopTrust,
    hostBundle: published.bundleURL,
    hostTrust: hostTrust))
```

The published runtime and its build identity must first come from
`HostRuntimeDeployment`, which remains responsible for the exact publication
path, manifest and staged tree. The identity store does not reimplement that
deployment policy.

Background Host:

```swift
let identity = try store.loadEnrolled(namespace: signedNamespace)
```

## Invariants

- One key per enrollment namespace; the settings file and Keychain tag hash the
  namespace only. Active build, runtime registration and deployment selection do
  not move the key, pairings or grants.
- No argv, environment or caller-selected executable path becomes an ACL
  principal.
- No all-applications or empty trusted-application ACL is created.
- A changed build's principals fail with `enrollmentMismatch` while the original
  key remains usable. Automatically rewriting an existing key's ACL is not
  implemented: a disposable `SecKeychainItemSetAccess` probe did not return
  within 120 seconds, so the signed trial must settle whether an unattended
  owner-driven update exists at all.
- Production Developer ID and development ad-hoc lanes cannot cross: the
  production namespace requires a Developer ID publisher, and every other
  namespace requires ad-hoc principals.

## Verification

- Focused: `swift test --filter DeviceIdentityTests` — 15 tests passed.
- Focused: `swift test --filter 'LANTLSTests|PairingTests'` — 25 tests passed.
- Full host target under `swift test`: 2,127 tests in 146 suites passed.
- Full suite has 22 unrelated `MuxHavenMacTests` `ConversationComposer`/
  `ConversationTimeline` string-locale failures in this environment (system
  strings resolve to Simplified Chinese); the same tests fail in isolation and
  do not touch identity code.
- `swift build` and `git diff --check` passed.

## Remaining

- A disposable signed Keychain trial must establish the effective ACL's
  code-hash behavior and whether an owner-authorized ACL update is possible.
- Owner integration still has to wire the desktop enrollment call and Host
  reopen call into the gateway/service lifecycle. This branch does not modify
  routing, assembly, signing workflows or bundle policy.
- No signed two-Mac, live desktop/Host, install, personal Keychain or permission
  validation was performed here.
