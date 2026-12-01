# Release preflight fixture startup readiness

## Observed failures

After the source-project repair merged, release
[run 22](https://github.com/bigtomcat6/muxhaven/actions/runs/40314185218)
attempts 1 and 2 both stopped in the policy suite. The source inventory regression
passed. `test_nonregular_trust_file_is_refused_without_blocking` exceeded its
two-second subprocess deadline in both attempts; attempt 2 also exceeded the
three-second wait in `test_blocked_ci_output_pipe_does_not_block_watchdog`.
Neither attempt reserved v0.1.3 or started a Cloud build.

Production FIFO validation first requires a regular file, then opens it with
`O_NOFOLLOW | O_NONBLOCK` and checks the opened descriptor's type. No FIFO read
is expected. The old fixture's two-second wait also covered Python startup and
module imports. The blocked-output fixture similarly began its three-second
wait before the wrapper and writer interpreters initialized.

A read-only server observation found two CPUs and a load average of 4.23.
That supports execution-delay concerns but does not measure the exact import
duration during the failed jobs. Controlled reproductions establish the fixture
defect without claiming a measured CI import timeline:

- A temporary `sitecustomize` startup delay of 2.25 seconds reproduced the FIFO
  timeout against unchanged test and production code.
- A temporary 1.75-second delay for each interpreter reproduced the blocked-output
  timeout against unchanged test and production code.

The delayed-start experiments are local fixtures and do not modify global Python
configuration, repository implementation, or runner configuration.

## Correction and verification

- FIFO refusal now signals after module initialization and waits for the parent
  to start the operation. Setup has a separate bounded ten-second wait; the real
  validation call retains its original two-second deadline and exit-code assertion.
- The blocked-output test waits for the actual pipe writer's initialization
  marker, then retains its three-second exit deadline, exit code 125 and diagnostic
  assertion. Parent stdout remains undrained until the watchdog exits. Existing
  watchdog hard/silence/output-stall/buffer parameters are unchanged.
- Both exact delayed-start reproductions now pass (one test each, 2.341 and
  4.654 seconds of reported unittest time respectively).
- The complete normal policy suite passes: **109 tests**, 18.743 seconds.
- `git diff --check` passes. Production validator, production watchdog and native
  Xcode project are byte-for-byte unchanged by this follow-up.

Cloud archive and publication remain pending a normal release run from corrected
main. Existing failed attempts and their evidence are retained.
