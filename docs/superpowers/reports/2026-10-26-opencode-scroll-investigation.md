# OpenCode trackpad scrolling investigation

Date: 2026-10-26 (Australia/Sydney). Investigation started on October 25.

## Finding

The Host's fixed 16 ms presentation batching delay is a confirmed source of latency and reduced update cadence. An isolated release-mode A/B experiment changed only that delay: input-to-presentation median fell from **20.044 ms to 0.595 ms**. This establishes a scheduling problem independently of OpenCode, provider requests, trackpad settings, or expensive screen encoding.

This is a diagnostic finding, not a shipped fix or complete live OpenCode acceptance. The original source was restored byte-for-byte after the experiment. No running app, Host, OpenCode configuration, or conversation was replaced by the candidate.

## Investigation boundaries

The user reported a Mac trackpad and delayed/stuttering content refresh. The active local app build was `build/SessionOrderFinal/MuxHaven.app`, version 0.1.0; its OpenCode processes were owned by the production Host. The installed Homebrew OpenCode symlink identifies version 1.19.3. Current source pins SwiftTerm to `37cc25eeb8f3a06a86b2f13179d3c570d61cf478`.

Read-only stack samples and bounded UI scrolling were attempted. The captured sampling windows contained too little sustained terminal refresh to attribute the live user's stutter to a particular drawing stack. They are not evidence that CPU rendering is either the bottleneck or free of problems. The causal measurements below use disposable synthetic PTYs and the current workspace source, rather than attaching a debugger or candidate binary to the user's running terminal.

## Source trace

1. `Apps/MuxHavenMac/Terminal/TerminalAttachmentView.swift`: SwiftTerm-generated input goes through the coordinator and `TerminalConnection`; presentation updates feed the display emulator.
2. `Packages/MuxHavenHost/Sources/MuxHavenHost/Client/TerminalConnection.swift`: input/resize/focus are ordered; each input operation awaits completion. Production remote input also traverses a local RPC request/acknowledgment.
3. `Packages/MuxHavenHost/Sources/MuxHavenHost/Terminal/HostedTerminal.swift:542`: `scheduleEncode()` schedules the first pending encode at `now + 16 ms`. It resets the pending flag when encoding begins. This is an additional producer-side wait before transport and the view's display cadence; a 16 ms timer is not equivalent to displaying at 60 Hz.
4. `Packages/MuxHavenHost/Sources/MuxHavenHost/Presentation/PresentationEncoder.swift`: a changed visible row is re-encoded in full.
5. `Packages/MuxHavenHost/Sources/MuxHavenHost/Presentation/VTWriter.swift:62`: any non-ASCII cell selects reverse, individually positioned cell painting to preserve independent graphemes. This increases presentation bytes and parsing cost, but the measured cost is substantially smaller than the fixed scheduling wait at the tested sizes. Removing this path indiscriminately would risk Unicode correctness.

The pinned SwiftTerm wheel path also has a six-report burst and 100 reports/second budget. That can affect accelerated gestures, but this investigation did not measure budget exhaustion during the user's gesture. It is not needed to reproduce the output-side limitation and is not established as the primary cause of refresh stutter.

## Release measurements

The diagnostic source and raw logs are retained in the ignored local directory `.superpowers/sdd/2026-10-25-opencode-scroll/`. No transcript or raw OpenCode PTY output was captured for the benchmark. The probe uses only generated text.

### Input acknowledgment versus presentation

A disposable raw/no-echo PTY runs `/bin/cat`, which immediately returns each input byte. After a READY handshake, the probe sends 30 individual bytes, awaiting each presentation update. The observation ends when Host presentation bytes arrive, before UI drawing. It excludes the production socket RPC and OpenCode's own work.

| Measurement | Original 16 ms delay | Diagnostic 0 ms delay |
| --- | ---: | ---: |
| Input acknowledgment, median | 0.122 ms | 0.076 ms |
| Input to presentation bytes, median | 20.044 ms | 0.595 ms |
| Input to presentation bytes, p95 | 20.943 ms | 0.984 ms |

An earlier independent baseline run measured 19.328 ms median / 20.422 ms p95, consistent with the final baseline. The A/B uses the final baseline and the subsequent single-variable experiment; samples were not pooled or selected for best performance.

### Sustained alternate-screen output

A disposable Python PTY generates Chinese 160-column by 48-row screen rewrites at a monotonic 60 or 120 updates/second for two seconds. A continuously consuming replica parses every delivered presentation and verifies the final DONE marker. No real OpenCode prompt or provider call is involved.

| Source rate | Original Host updates/second | Diagnostic 0 ms Host updates/second |
| --- | ---: | ---: |
| 60 screen rewrites/second | 33.7 | 64.5 |
| 120 screen rewrites/second | 40.0 | 139.9 |

These are **presentation delivery rates, not rendered display FPS**. The source does not bracket rewrites in synchronized-output mode; PTY reads may split a rewrite, so the diagnostic can deliver more updates than complete source rewrites. This is also why zero-delay delivery is not a production-ready fix. Baseline median delivery intervals were 31.225 ms and 24.934 ms; the diagnostic medians were 16.375 ms and 8.069 ms respectively.

### Encoding and replica parsing

Thirty successive alternate-screen updates per workload, release optimization. Canonical parsing, encoding, and replica parsing are clocked separately; setup, correctness snapshots and final convergence checks are outside the clocks. These are parser measurements, not AppKit/GPU draw timings.

| Grid / content | Source bytes | Presentation bytes | Encode median | Replica parse median |
| --- | ---: | ---: | ---: | ---: |
| 100 x 32, ASCII | 4,087 | 4,293 | 0.184 ms | 0.010 ms |
| 100 x 32, Chinese | 5,495 | 13,637 | 0.192 ms | 0.279 ms |
| 160 x 48, ASCII | 9,207 | 9,510 | 0.483 ms | 0.015 ms |
| 160 x 48, Chinese | 12,855 | 34,182 | 0.471 ms | 0.704 ms |
| 240 x 64, ASCII | 17,399 | 17,798 | 0.922 ms | 0.022 ms |
| 240 x 64, Chinese | 24,823 | 68,614 | 0.962 ms | 1.423 ms |

Full canonical/replica convergence includes cells, attributes, dimensions, cursor, palette and input/pointer modes, with zero client-generated replies. Chinese presentation amplification is measurable, but it does not explain the roughly 20 ms latency of an otherwise immediate one-byte echo.

## Recommended repair

Prioritize the Host scheduler: publish the first eligible interactive update promptly, then coalesce sustained output against a bounded monotonic cadence instead of adding a fresh 16 ms wait to each pending batch. Preserve synchronized-output handling, per-attachment convergence, bounded slow-consumer recovery and the Host-owned screen model. Do not ship the zero-delay experiment: its split-frame delivery demonstrates why coalescing and backpressure still matter.

After that change, verify real trackpad scrolling in the same OpenCode conversation against Terminal.app, including gentle movement, fast flicks, reversal and momentum. Measure actual display frames and input-to-visible latency. Evaluate Unicode row encoding or the wheel-report budget separately only if a remaining issue is measured; do not combine unrelated changes into the scheduler fix.

## Validation and cleanup

- Final baseline release probe: 3 tests passed; causal zero-delay release probe: 3 tests passed. Timing values are measurements, not flaky timing assertions.
- The temporary test copy was removed from `MuxHavenHostTests`; its reusable diagnostic source and logs remain in the ignored evidence directory.
- `HostedTerminal.swift` was restored with a byte comparison against its pre-experiment copy and a clean path-specific Git diff.
- Restored baseline builds passed: `swift build -c release --product muxhaven-host` (51.04 s), `swift build` (2.28 s), and `swift build --product MuxHavenMac` (1.74 s). Existing `Text` concatenation deprecation warnings remain. No full repository test-suite pass is claimed; only the diagnostic suites were executed.
- Process inspection after cleanup found both original OpenCode processes and their Host still alive, with no disposable `/bin/cat` or `/usr/bin/python3` benchmark processes remaining. No deployment, process-wide kill, commit or push is part of this investigation.
- Pre-existing work on project/session ordering and other dirty files was preserved.
