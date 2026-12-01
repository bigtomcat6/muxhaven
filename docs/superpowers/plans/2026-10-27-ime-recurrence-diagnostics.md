# IME recurrence evidence plan

Scope: diagnose the failure reported on installed `0.1.5 (28)` / `0537137`.
No second activation workaround is selected without a failing runtime trace.

1. Preserve the running GUI and Host; establish installed build provenance.
2. Correlate one physical-input sample with AppKit activation callbacks.
3. If debugger timing masks the issue, detach and use opt-in DEBUG unified logs
   for focus, visibility, refresh eligibility and composition callback boundaries.
   Log only metadata. Do not query the current/lazy input context from logging.
4. Run the existing lifecycle tests, the full suite, `swift build`, and
   `swift build --product MuxHavenMac` after instrumentation. Report every failure
   separately; do not claim diagnostics are a behavioral repair or a TDD fix.
5. Stage a distinct connect-only diagnostic GUI, with no Host or LaunchAgent.
   Exit the installed GUI through Keep running and quit, and compare Host
   generation and terminal lifetime metadata across the handoff.
6. Verify log emission, then retain the candidate for a real-keyboard recurrence.
   Capture the first failing transition before trying a recovery action.
7. For a supported root-cause hypothesis, add a failing behavioral regression
   before changing behavior. The user subsequently requested delivery of the
   opt-in DEBUG diagnostics as their own PR; reconsider the tracing when the
   intermittent failure has been explained.
