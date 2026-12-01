# Terminal responsiveness workload

This directory contains the deterministic synthetic workload and the opt-in
structural trace used to compare MuxHaven App/Host builds. It is not a provider
probe and does not capture transcripts.

## Synthetic workload

```sh
python3 scripts/performance/terminal-workload.py \
  --lines-per-second 1000 --seconds 60 --columns 160
```

The command writes exactly `lines-per-second × seconds` ASCII records, paced at
the requested rate, with a final `MH-P1-MARKER <count>` record. The text is
derived only from the record index and the configured width, so two runs with
the same arguments produce identical bytes. Each visible row uses at most
`columns - 1` cells; a changing SGR color prefix exercises styled rows without
changing the visible width. No subprocess, provider, network request, file read
or terminal capture is used.

Bounds are deliberate: 1...100000 lines/second, 1...3600 seconds, 24...512
columns and at most 5,000,000 records. Invalid or unbounded arguments fail with
exit status 2 before any record is written.

Run the unit tests with:

```sh
python3 -B -m unittest discover -s scripts/performance/tests -v
```

## Structural trace

Both tracers are off by default. Enable them only in an owned disposable
runtime:

```sh
MUXHAVEN_PERFORMANCE_TRACE=1
```

The App and the Host are separate processes; setting the variable for one does
not enable the other. Do not edit a LaunchAgent, shell startup file or global
environment to enable the trace.

When disabled, each tracer returns before taking a lock, creating a sample UUID
or appending a record. No per-frame record is allocated and the renderer hook is
not installed.

When enabled, records contain only:

- an opaque sample UUID, shared by marks from one tracer instance (not an input ID);
- a monotonic timestamp;
- a phase (`inputSent`, `presentationApplied`, `encode` or
  `fullResync`);
- byte and row counts.

Input bytes, terminal output, titles, commands, paths, environment values and
provider text are never passed to the tracers. The in-memory store is bounded
to 4,096 marks; the oldest mark is discarded first. Each mark is also emitted as
an `os_signpost` event in the `org.muxhaven.local` / `TerminalPerformance`
category with phase and count fields only. Signpost events have fresh event IDs;
they do not carry the in-memory sample UUID. Neither mechanism establishes
per-input echo latency or cross-process App/Host pairing.

`inputSent` is recorded after the Host accepts the client input. `encode` and
`fullResync` mark completion of the Host's real presentation encoder; they are
timestamps, not encode durations. `presentationApplied`
is recorded when the client feeds Host presentation bytes into its display
emulator. These are structural application-to-feed observations only, not a
paired end-to-end timing measurement.

## Measurement limits

No `displayCompleted` marks are emitted. The pinned SwiftTerm revision
`37cc25eeb8f3a06a86b2f13179d3c570d61cf478` exposes a process-wide
`TerminalView.onFramePresented: (@Sendable () -> Void)?` with no view or content
identity. Another terminal or an older in-flight frame can trigger it after a
feed. MuxHaven therefore never installs or clears this hook, even with tracing
enabled, and keeps no pending-frame state. Marker-to-frame pairing, visible
latency, physical scan-out and compositor acceptance remain OPEN.

Do not report visible-latency, CPU, physical keyboard/IME or display acceptance
from unit tests, signpost existence or the synthetic workload alone. Runtime
gates stay open until an owned disposable App/Host baseline records both
executing build identities, grid, fonts, workload, session count and power or
display conditions. Do not attach to an active installed Host or capture a
user's terminals.

## Cleanup

The workload owns no process and leaves no file. A traced App/Host run must be a
disposable owned build with its own private runtime directory and HOME. Stop it
through its own lifecycle; do not kill a PID captured from an unrelated running
Host or leave a detached watchdog.

## Owned native runtime matrix (P3/P4)

On the selected macOS checkout, use the same interpreter with bytecode disabled:

```sh
python3 -B scripts/performance/runtime-benchmark.py build
python3 -B scripts/performance/runtime-benchmark.py smoke
python3 -B scripts/performance/runtime-benchmark.py run
python3 -B scripts/performance/runtime-benchmark.py analyze
```

The builder copies production Host and Mac bodies into this plan's ignored runtime
workspace, compiles optimized 120/60/30 prototypes with identical flags and shared
Core/Ingress/SwiftTerm objects, and records source/binary SHA-256 manifests. Only
the cadence constant differs across Host source variants. Benchmark-only cumulative
count calls augment the existing traces and actual HEAD-read boundary. GUI test
entrypoints supply a private Host/preferences endpoint, native test-window geometry
and the pinned fallback font/profile. No production cadence or persisted setting
changes. Mapped-executable checks refuse replacement of a live fixture; an exclusive
operation lock prevents concurrent build/run. The standard app is not installed,
registered, restarted or used as a fixture.

The runner launches the GUI bundle through LaunchServices, holds the launcher and
independent Host lifetimes, and never reads stdin to decide when to stop. Every
trial uses its own 0700 temporary HOME/repository/catalogue/socket namespace and
controlled Python PTYs. A child-confirmed tag appears in every subsequent styled
busy row, so terminal echo cannot produce a false latency observation. One producer
emits 1000 rows/second; remaining PTYs are idle. The fixture reads copied visible-row
values after production presentation feed; this is timing **from input dispatch to the client emulator**, not keyboard-to-render/display latency. Copied buffer access is bounded;
no user terminal or provider is read.

All 3 cadences x 1/8/32 PTYs x 80x24/160x50 x visible/ordered-out window x 5 repetitions
produce 180 trials. Each warms 30 seconds and measures 60 seconds. Rates are adjacent
and rotated within each comparison; condition order rotates across repetitions.
Three additional foreground returns follow 300 seconds ordered out each. A fresh
visible detach/reattach proves 2000 history rows after every measured window. Hidden
conditions do not request a session switch: SwiftUI defers hidden view replacement,
and no visible-switch latency is meaningful there. Visible multi-session trials
measure actual replacement-view adoption. The foreground metric requires a new
child-confirmed echo after the window returns; it remains a feed proxy.

App/Host CPU windows synchronize through benchmark-only acknowledgements and owned
signal-source snapshots. Snapshots contain cumulative CPU seconds, physical footprint,
thermal/low-power state and bounded counters. Process counts include only the owned
Host descendants and GUI. The reported footprint is the sum of each process's sampled
maximum, not an instantaneous system-wide peak. `caffeinate` supplies a temporary
display/idle-sleep assertion scoped to the runner; no power preferences are written.
Power source and background load are recorded. Do not compile or run other tests
during formal acquisition; external load and thermal/power changes still limit
comparability and must be reported.

Raw synthetic measurements, manifests, failed/excluded trials and cleanup receipts
for the corrected-workload cohort remain under
`.superpowers/sdd/2026-10-27-workspace-02-responsiveness/runtime-v2/`.
The original `runtime/` cohort, its 60 completed windows, two input timeouts, a
post-measurement teardown exclusion and byte-identical driver snapshots remain
separate historical evidence; they are never pooled into the corrected cohort.
Qualified resumption requires the same frozen source/build and condition; failed
trials stop for diagnosis rather than silently retrying or entering the result set.
Cleanup disconnects the GUI, explicitly ends only controlled PTYs, asks the owned
Host to stop if idle and joins both lifetimes. A failure is never a passing cleanup
claim. Completed measurements do not establish physical IME, VoiceOver, compositor
or real-provider acceptance.

The owned GUI join allows 35 seconds only after all measurement windows, matching
the existing 30-second ordinary RPC deadline plus bounded exit drain. This is a
direct call in the collector; it does not patch global subprocess behavior or
change any latency threshold. The original cohort's temporary supervisor is
preserved in its frozen-driver snapshots and Git history, rather than used for
the new cohort. The original teardown delay remains unexplained.

The synthetic child snapshots its shared numeric echo tag under a lock, then
writes output after releasing the lock. A blocking output write cannot hold up
arrived input processing at that lock. A deterministic regression exercises the
real workload body with blocked stdout. This fixes a proven workload defect;
it does not establish the exact cause of the original two native input timeouts.
Low-frequency child receipt/application counters are written only beside a copy
in a private fixture directory, using 0600 files. Non-numeric input text is never
recorded. The GUI retains a bounded input-origin/control audit; an error writes
that audit, metrics and the last six owned synthetic rows to the private fixture.
These observations remain separate from production tracing and public exports.

After all 180 completed windows and the foreground sequence exist, export with:

```sh
python3 -B scripts/performance/summarize-runtime.py --output /private/tmp/muxhaven-performance-summary
```

The exporter rejects incomplete/duplicate cells, changed build identities, wrong
measured grids, changed visibility, input-count mismatches and incomplete cleanup.
It exports sanitized numeric JSON, CSV and a full Markdown matrix; `--plots` adds
PNG/SVG heatmaps when Matplotlib is available. CPU is percent of one logical core.
Pooled nearest-rank echo percentiles and per-window p95 ranges remain explicitly
feed proxies. Aborted input attempts remain candidate failures after any explicit
replacement; they are never silently discarded. Standard packaged-app, coherent
visible-frame, physical keyboard/IME and real-provider acceptance remain separate.


The collector writes `machine-initial.json` exactly once, before acquisition, and
keeps it across resumption; `machine.json` records the latest invocation. The
exporter consumes that initial snapshot rather than inventing missing provenance.
Owned-child cleanup starts immediately at launch. A failed stop/log/receipt write
cannot skip the remaining safe cleanup attempts; the original acquisition error
is preserved with cleanup details. Host/controlled PTY cleanup is attempted even
when the owned GUI fails to join; that window remains explicitly unjoined. A
missing cleanup log uses discarded stderr only for the cleanup command and records
the logging failure. No active user process is targeted.
