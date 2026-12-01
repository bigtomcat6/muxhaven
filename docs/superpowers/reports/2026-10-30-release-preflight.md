# Release preflight before formal version tags

## Implemented behavior

Automatic tests remain exclusive to the owner-dispatched `release.yml`; no PR,
push, merge, automatic tag or scheduled test trigger is added. Local agent
regression checks remain required.

The workflow runs portable code/tooling suites, pins the dispatch source in a
create-only candidate branch, and requests a separate required native Release
BUILD. SwiftPM Debug/Release builds, serial Swift tests and macOS performance-tool
fixtures run in native preflight. Formal tag/draft creation requires the owning
GitHub run/attempt/check and actual same-SHA Cloud success. Archive start and
publication independently re-read that proof. Distribution retains signing,
notarization and downloaded-byte checks, while omitting duplicate package tests.

Native preflight checks persist intent before the paid Cloud POST, including a
provisional check-ID receipt that can recover an interrupted first PATCH.
Candidate indexing and provisional SHA metadata get bounded settling windows;
wrong references, changed receipts and terminal mismatches fail closed. Explicit
recovery preserves the original source even if orchestration main advances.

The legacy failed v0.1.12 tag/draft is preserved. New releases skip occupied
versions; schema-1 reservations cannot bypass the new gate.

Two reported Xcode 26.3 compile failures were reproduced and repaired locally:
explicit watcher selection avoids the actor-isolated nil-coalescing autoclosure;
an explicit String argument array resolves strdup parameter inference.

## Executed verification

- Full standard-path serial Swift suite: 1,171 tests, 152 suites, passed.
- `swift build`: passed; native Release BUILD through `MuxHavenRelease`: passed, arm64.
- Release Python suite: 137 passed on macOS and in an isolated Linux runner image.
- Source-receipt Python tests: 4 passed on macOS and Linux.
- Bridge Python tests: 30 passed on macOS and Linux; Node bridge tests: 112 passed.
- Performance-tool Python tests: 23 passed on macOS with Python 3.12 and the
  system Python 3.9 used by Cloud scripts; deliberately routed to native preflight.
  The receipt-failure assertion covers both exception notes and the older stderr
  fallback instead of assuming Python 3.11 exception attributes.
- Private-capture synthetic tests: 63 passed on macOS and Linux with disposable HOME.
- actionlint, shell syntax and `git diff --check`: passed.
- Read-only code review: no unresolved critical or important findings.

The first local scratch-path Swift test attempt used stale default-path helpers:
these integration fixtures explicitly execute `.build/debug/muxhaven-hook`.
The successful full run rebuilt and used the standard repository build path.
Thin-container missing tools and restricted local process/socket access were
resolved by checking in a qualified Linux runner image and normal local process
permissions. No test filter or watchdog deadline was weakened.

## Activation boundary

Saved Cloud workflow `54e31d1a-cc56-4319-9a3e-19a2c72fe89d` and read back the
matching repository variable `XCODE_CLOUD_PREFLIGHT_WORKFLOW_ID`. The UI confirms
enabled, restricted edits, clean builds, Xcode 26.3 (17C529), manual-only
`release-candidates/` branch starts, and one macOS BUILD using `MuxHavenRelease`.
The existing distribution workflow remains manual-tag-only with Archive. Both
reuse the indexed scheme; its Run configuration now selects Release. A local green suite is not Cloud release authorization.
No Cloud build, formal tag, release draft, signing/notarization or public release
was initiated by this change. Final same-SHA Cloud acceptance occurs through the
manual release flow after the reviewed implementation is merged into main.
