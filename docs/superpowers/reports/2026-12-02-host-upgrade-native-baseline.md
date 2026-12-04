# Host upgrade native baseline — released v0.1.15 app (2026-12-02)

Status: **PARTIAL; not full baseline acceptance.** The signed released App and
Host completed the native baseline path in a disposable macOS guest, but the
real Harness/provider path is **BLOCKED**, native Login Items auto-start was
**NOT RUN**, and the full native upgrade matrix was **NOT RUN** pending a
testable build. This report does not claim all green and does not open a
failing-case issue for actively blocked or unrun items.

## Evidence provenance

- One finished disposable Tart job, exit 0. Its host-side gate passed and
  `critical_fail` was 0 in the guest summary; the VM/App/Host were not reused
  and the job was not repeated.
- The guest harness was built from public revision `1078d7d` on macOS 26 arm64
  with Xcode 27.2. Raw captures and the private artifact remain outside the
  repository and are not reproduced here.
- The tested artifact was the signed published v0.1.15 arm64 DMG. Its SHA-256
  matched the previously verified digest
  (`8f41bcdeeb8a9955fe6f5ce0614e8394a90ac8faa5a220be0975bed0a5f51bab`). It was
  mounted read-only and the App was copied into a fresh disposable guest root,
  not run from the live Mac.

## Distribution and running identities

| Item | Observed |
| --- | --- |
| App bundle | Version `0.1.15`, build `48`, arm64, minimum macOS 26.0 |
| App signature | Developer ID; strict/deep `codesign` verification passed for the App, nested Host and hook |
| Notarization | Ticket present and stapled; `spctl` accepted both the App and mounted DMG as Notarized Developer ID |
| Host hello | Protocol `1`, version `0.1.15`, build `48`, status revision `5`, OpenCode launch revision `4` |

The online notary-ticket lookup was unavailable in the disposable guest;
`codesign` reported the stapled ticket and `spctl` assessed the Notarized
Developer ID source. Signature provenance bound the configured bundle identity
without reproducing the developer name or team value.

The App was identified separately through the built bundle and LaunchServices
(`0.1.15`, build `48`). The running Host identity above came from its actual
hello, so the result does not infer a running Host from the on-disk bundle. The
selected hello fields exposed capability revision counters but no separate
owner metadata or named capability list; those are unobserved.

## Native interaction path

All twelve recorded harness phases exited 0. The 29 status checks reported
**27 PASS, 1 BLOCKED and 1 NOTRUN**.

| Step | Result |
| --- | --- |
| Disposable isolation | PASS — fresh `0700` HOME, `CFFIXED_USER_HOME`, `TMPDIR` and XDG roots |
| Launch and permissions | PASS — LaunchServices reported the running App; Accessibility and synthetic-event preflight passed; screen capture was available; no permission prompt was raised |
| Live terminal | PASS — the App opened a live zsh session over a confirmed real Host PTY |
| UI input | PASS — a unique nonsecret marker typed through the real App UI reached that PTY's presentation stream and the Host preview |
| Graceful quit | PASS — Cmd-Q with **Keep tasks running** completed a graceful App quit; no force termination |
| Continuity | PASS — the Host process, terminal child and its TTY/launch time were unchanged across the quit |
| Relaunch | PASS — the relaunched App rediscovered and reopened the same terminal; a second UI input reached the same child |
| Cleanup | PASS — the run's own App, Host, terminal child and mounted DMG were removed; no physical-Mac interaction |

## Blocked or not run

- **Real Harness/provider: BLOCKED.** No supported Harness executable or test
  account was configured in the disposable guest (OpenCode, Claude and Codex
  were absent). No install, login or trust approval was attempted. A shell
  session is not counted as provider evidence.
- **Native Login Items auto-start: NOT RUN.** Exercising SMAppService/Login
  Items would run outside the disposable HOME and can require human approval.
- **Full native upgrade matrix: NOT RUN.** It awaits a testable build; no
  pass/fail claim is made for its cases.

## Reproducibility and limits

- Command entry point: `./guest-acceptance.sh` in a disposable macOS guest, after
  copying the App from the read-only DMG into fresh disposable roots.
- Identity checks used `codesign --verify --deep --strict`, `spctl --assess`,
  `stapler validate` where the guest allowed it, and process/TTY inspection.
  UI interaction used LaunchServices and the guest Accessibility APIs.
- Screenshots, raw captures, marker strings, process/terminal identities, RPC
  requests, socket paths and machine paths are intentionally omitted. This is
  baseline runtime evidence for one released App/Host pair, not release-gate or
  full upgrade acceptance.

Related public documents: [release runbook](../../runbooks/release.md) and
[Host generation upgrades acceptance](2026-10-30-host-generation-upgrades-acceptance.md).
