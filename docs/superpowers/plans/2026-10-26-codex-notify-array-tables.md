# Codex notify array-table compatibility

## Confirmed problem and scope

The affected Mac's v0.1.1 query-only A/B/A evidence isolates a valid TOML array-table header as a cause of `launch-args codex` returning 1 with no output. The same runtime accepts an ordinary table. Actual Codex launches without notification overrides or activity, consistent with the shell wrapper's plain-command fallback; the exact automatic-call guard was not directly traced.

Support array-table headers in the existing bounded, read-only notify reader. Preserve top-level notify exactly, keep nested keys separate, and reject duplicate definitions and scalar/table/array collisions. Retain all filesystem checks and unsupported value syntax. Follow the [TOML array-of-tables rules](https://toml.io/en/v1.0.0#array-of-tables), including references to the most recent parent element. Do not add a dependency, rewrite global configuration, invent activity, or broaden process cleanup.

The new OpenCode brand predicate is independently disproven by a normal visible welcome screen with a block-character logo and a directory-name false positive. Record that observation and its timing limits; no renderer change is indicated.

## Execution

Use the existing isolated checkout and a dedicated fix branch. Execute native builds/tests only in the existing Xcode Cloud BUILD validation workflow. The current user request authorizes the confirmed fix and necessary validation; the earlier root-cause gate is satisfied for array-table parsing. Do not reserve or publish another release in this task.

- [x] Add reader regressions for absent/empty/existing top-level notify alongside repeated/nested/quoted array-table headers, per-element duplicate checks, collisions and malformed input.
- [x] Add actual hook query and real zsh-wrapper regressions using private synthetic configuration and fake executables; assert notify argv preservation and genuine shell announcements.
- [x] Run the test-only revision in Xcode Cloud and inspect the causal failures before changing production code.
- [x] Track table identity per array element; resolve ancestor arrays through their current element. Reject a final table/array kind change and preserve the existing read boundary.
- [x] Cover exact UTF-8 key identity: canonically equivalent Swift strings are distinct TOML keys; one array must not discard another array's conflict history. Observe the regression before changing key storage.
- [x] Run the full Swift build/test suite and workspace BUILD in Xcode Cloud, inspect the logs, and request a fresh scoped review.
- [x] Record field evidence, test results and acceptance limits; prepare the affected-Mac retest prompt. Restore the validation workflow's disabled state after its owned builds finish and remove only owned unpublished diagnostic tags.

## Review focus

- A nested `notify` must never be returned as the root command; quoted keys and repeated array elements cannot collide through an invented path encoding.
- Repeating a key in different elements is valid; repeating it in one element is invalid. Subtables attach to the latest element, including nested arrays.
- Static arrays, scalar keys and normal tables cannot be redefined as arrays of tables or vice versa. Duplicate/ambiguous root notify stays unreadable, even if it was parsed before a later error.
- Existing no-follow, ownership, mode, link-count, byte/depth bounds, no-write behavior and original notify command chaining must remain exercised.
- Cloud unit/integration success is not field runtime acceptance or a real Codex turn-complete result. No shared daemon is terminated to obtain a green result.
