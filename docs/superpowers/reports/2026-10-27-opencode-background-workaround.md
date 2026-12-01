# OpenCode default-background workaround

## Scope and decision

The user approved a bounded visual workaround for gray margins and default cells
around OpenCode's near-black dark TUI. Use an opaque `#0A0A0A` default surface
while OpenCode owns a terminal. This does not establish the root cause of every
incremental-redraw or resize artifact, and is not theme autodetection.

Keep the Host authoritative: its OSC 11 answer and presentation default must
agree with the client's initial background and padding. Explicit cell colors and
program-selected OSC 11 defaults remain authoritative. Fonts, foreground, cursor,
selection, and the base ANSI palette continue to come from the user's profile.

The session policy follows authoritative harness handoffs, including OpenCode
started inside a shell. Returning to a shell restores the latest base profile.
An exited terminal retains its last harness surface. The client's recreation key
includes this policy so switching between two opaque profiles also recreates the
attachment with the correct initial padding color.

No PTY ownership, raw-output forwarding, status inference, transport, or process
lifecycle behavior changes. Existing terminals require the updated Host to use
the new canonical defaults; this change does not replace a running Host.

## Regression coverage

- OSC 11 reports near-black defaults for an OpenCode terminal; erased default
  cells and full presentation replicas agree with the Host.
- Explicit truecolor panel backgrounds and program OSC 11 overrides survive.
- A base-profile update keeps OpenCode's default surface while applying the
  other profile colors; an authoritative shell return restores that profile.
- Background-only handoffs preserve program OSC 4 overrides in both the first
  16 entries and extended palette. Actual profile changes retain their existing
  intentional palette-reset behavior.
- The macOS renderer paints opaque near-black margin pixels, preserves the
  base profile for other sessions, and recreates for an opaque policy change.
- The actual session page creates its OpenCode attachment with that background.

## Verification record

The two initial Host regressions failed against the old implementation with
five expected default-color mismatches. The first focused implementation run
passed. Independent review then identified an unintended palette reset on a
background-only handoff; dedicated handoff assertions cover that path.

The unmodified parallel baseline reported 21 timing issues in Host tests. All
27 affected router, handoff, and PTY tests passed when rerun serially before the
production changes. The palette regression then failed on both policy handoffs
before its correction; the final focused run passed all 21 selected tests.

Final checks on macOS, all exit 0:

- `swift test --disable-sandbox --no-parallel`: 71 Mac, 18 Ingress, 464 Host,
  and 114 Core tests passed (667 total across the four main targets). The nested
  one-test isolation runner also passed. Host tests took 290.247 seconds.
- `swift build --disable-sandbox`.
- `swift build --disable-sandbox --product MuxHavenMac`.
- `git diff --check`.

Independent review found no remaining actionable issue after the palette
correction. No installed application or running production Host was replaced;
real-session acceptance using the updated app and Host remains to be performed.
