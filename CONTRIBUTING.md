# Contributing to MuxHaven

MuxHaven currently uses a single SwiftPM-based monorepo. Prefer a feature branch and a small pull request with an explicit acceptance test.

## Before changing behavior

1. Read `AGENTS.md` and the foundation design in `docs/superpowers/specs/`.
2. For a new subsystem, prepare/review an architectural design before implementation and add a task-sized plan under `docs/superpowers/plans/`.
3. Write a failing test for the new behavior, implement the smallest change, and run `swift test` plus `swift build`.
4. State which host platforms you tested. Linux success is not macOS UI verification.

## Code boundaries

- Core does not know about SwiftUI, PTYs or HTTP endpoints.
- The host manages terminal/harness ownership and translates version-specific signals into shared status events.
- The app renders state, never guesses execution status from text output.
- Handle PTY resize, read-only viewers, disconnect and process cleanup as separate responsibilities in future designs.

## Security and data handling

Terminal output and agent sessions can expose source code, environment variables or tokens. Do not log terminal content by default, commit snapshots, include secrets in fixtures, or expose host APIs publicly. Any remote feature needs an explicit threat model and access-control review before merging.

## Pull requests

Include scope, tests run (with platform), documentation changes, security implications and known limitations. Avoid claiming that a planned feature is implemented.

Pull requests from branches in this repository land through the MergeSpan merge queue: a maintainer adds the `queue` label, MergeSpan tests the change on top of the latest `main` and squash-merges it. The `mergespan` check and comments from `mergespan[bot]` come from that queue. Pull requests from forks are not queued; a maintainer reviews and merges them.
