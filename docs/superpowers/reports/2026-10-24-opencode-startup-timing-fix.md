# OpenCode startup timing repair

> Follow-up: user retest demonstrated this initial repair was incomplete. Powerlevel10k can defer PTY restoration beyond precmd. The recorded successful launch below did not prove that redirected-descriptor path was active. See [deferred-cleanup follow-up](2026-10-24-opencode-deferred-startup-fix.md) for the reproduced failure and subsequent validation.

## User-visible failure

A newly created OpenCode session with a valid saved configuration returned immediately to an idle zsh. The running application carried a valid startup argument payload, available hook executable and configuration reference. The user's shell uses Powerlevel10k instant prompt.

The generated integration started the harness at the end of `.zshrc`, before prompt hooks restored the terminal descriptors redirected by instant prompt. A regression test reproduces missing TTY input/output before the change. Prior isolated configuration acceptance did not exercise this user's prompt initialization.

## Change

Harness wrappers remain in `.zshrc`. Automatic launch is registered after the user's `.zlogin`, as a one-shot `precmd` hook appended after user initialization hooks. It unregisters itself before running. The pending payload is private to the shell while later startup files run child processes, is passed explicitly to the decoding helper and is unset before the harness runs. User startup files are not modified.

The no-prompt `-c` test fixture now explicitly dispatches first-prompt hooks. Startup-order expectations require `.zlogin` to have completed; exact argument handling, original ZDOTDIR state, child isolation and exactly-once invocation remain covered.

## Executed validation

- RED: the new redirected-descriptor regression failed on the previous startup timing.
- GREEN: 27 ZshIntegrationTests passed.
- Full `swift test`: 510 tests / 55 suites passed, 109.914 seconds.
- `swift build`, `swift build --product MuxHavenMac`, Release app/helper builds and `scripts/build-app.sh`: passed.
- `git diff --check`: passed.
- Real LocalTerminalHost, actual user shell initialization, selected original configuration file, Finder-like environment and installed OpenCode: live monitor, nonempty terminal presentation, matching configuration reference and resize succeeded. No prompt was submitted. Only the probe's own terminal was terminated.
- Separate signed Release application copy with a distinct bundle identifier: New Session preselected the saved configuration, Start opened the actual OpenCode 1.19.3 welcome screen, session title became OpenCode and status showed idle/running. Screenshot retained in the task's startup-fix scratch directory. The validation application and its sole session were then closed.

The normal local `build/MuxHaven.app` has been rebuilt. The user's original running process and sessions were not terminated; reopening the rebuilt application is necessary to use the repaired Host for new sessions. No commit, push or installation was performed. This validates the reported startup failure, not every third-party prompt plugin or provider operation.
