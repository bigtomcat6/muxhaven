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

`DeviceIdentityStore.enroll(_:)` authenticates the loaded desktop code and
requires its on-disk bundle to match. The package-only
`DeviceIdentityEnrollmentEvidence` handoff requires the namespace, bundle URL,
exact `HostSupportBundleTrust` (including the arm64 Host CodeDirectory hash),
and a check against the tree captured in the same deployment verification.
A later static code read must match that evidence; it cannot establish new
authority. Only the isolated development lane creates a nonextractable key.
The completed marker binds the key's SPKI to both exact code principals.

The background Host calls `loadEnrolled(namespace:)`: it opens the durable
settings directory and explicit Keychain handle. It verifies its loaded code
against a completed marker. It never locates the desktop, reads the roster,
creates a missing key or replaces an enrolled identity when access fails.
`renewEnrolled(namespace:now:)` renews the certificate with the same key.

Authenticated Developer ID code gets
`DeviceIdentityError.signedProductionACLUnverified` on enroll, reopen and
renew, before any settings or Keychain access. Unknown code also fails closed.
A path-derived `SecTrustedApplication` does not prove that the
effective ACL rejects a same-path executable with a different code hash. That
lane remains fail-closed until a disposable signed Keychain trial establishes the
exact effective ACL behavior.

## Desktop and Host call sites

Owner integration must carry the `trust` and `identity` from the same
`HostRuntimeDeployment.verifiedPublished` result into the handoff. The
`publicationIsUnchanged` closure must check the current tree against that
captured identity. `inspectPublished` alone drops this evidence; do not call
it and then recreate trust independently from the returned path. This fix does
not change deployment or add a desktop or Host LAN call site. Identity errors
must make LAN unavailable, not make local Host startup fail.

Background Host:

```swift
let identity = try store.loadEnrolled(namespace: managedNamespace)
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
- Developer ID code cannot select development by changing the requested
  namespace. Only the known development namespace is admitted with exact
  dynamically authenticated ad-hoc code.
- Unbound same-tag keys and legacy or interrupted markers are refused and
  preserved; the store does not repair, delete or replace them.

## First-pass verification (historical)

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
