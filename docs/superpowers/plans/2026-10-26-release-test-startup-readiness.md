# Release test startup readiness

Release run 22 attempts 1 and 2 stopped before reservation or Cloud start on
existing short subprocess deadlines. FIFO refusal exceeded its two-second
whole-process budget twice; blocked-output watchdog exit also exceeded its
three-second whole-process budget in attempt 2.

1. Reproduce each failure against unchanged tests using temporary interpreter
   startup delays, without changing the production operation.
2. Separate bounded fixture initialization from the original operation deadline:
   a ready/start handshake for FIFO refusal, and a writer-ready marker before
   timing blocked-output shutdown. Keep stdout blocked in the watchdog test.
3. Verify the delayed-start reproductions pass with unchanged two/three-second
   operation budgets; run the full policy and provenance suites normally.
4. Review and integrate the test-only correction, then run the normal release
   workflow. No v0.1.3 reservation was created by either failed preflight, so
   the authorized clean reservation remains available without another reset.

Do not modify production validation, watchdog timeouts, runner resource limits,
test assertions, signing, or source-identity policy.
