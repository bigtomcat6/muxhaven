# OpenCode startup after prompt initialization

## Failure and direct evidence

The user's retest of the first startup timing repair still showed an idle zsh instead of OpenCode. The actual running application contained that repair's generated `.zlogin` hook. Its OpenCode child and parent zsh both had stdin pointing at `/dev/null` and stdout/stderr pointing at Powerlevel10k's temporary output file. The selected configuration reference was present.

The first repair ran the TUI from `precmd`, while the prompt still owned redirected descriptors. Scheduling another callback from `precmd` also failed real-application acceptance. Prompt initialization must finish before normal command dispatch. The earlier successful isolated/user-environment launch was insufficient to prove this path.

## Final repair

The generated integration registers a one-shot widget through zsh's official `add-zle-hook-widget line-init` API. Existing user widgets run first. The one-shot widget removes itself and queues a fixed private command with `zle -U`; that command executes through normal shell command dispatch after line-editor initialization. Decoded harness arguments never become shell source.

The runner checks that stdin/stdout are terminals before launching. Otherwise it clears the pending startup and prints a fixed diagnostic to the controlling terminal instead of starting a hidden harness. It preserves original ZDOTDIR state, child isolation, exact arguments, selected configuration scope and status announcements. No user startup files or provider configuration files are modified.

The running application's generated temporary integration was synchronized to this implementation for native acceptance. A separately instantiated Host built from the final sources generated exactly the same `.zlogin` contents. The normal local application bundle has also been rebuilt so subsequent restarts generate the final integration automatically.

## Executed validation

- The final regression rejects the previous scheduler implementation: output restoration in a user line-init widget leaves no usable TTY at the old launch point.
- 28 shell integration tests passed, covering restoration in precmd, a scheduled callback and a user line-init widget. The fixture accounts for ZLE's own widget stdin handling and checks that the user's original widget still executes.
- The persistent-redirection negative case refuses hidden harness startup and exposes a diagnostic. Exactly-once startup, quoted/empty/Unicode arguments, child isolation, original ZDOTDIR and status behavior remain covered.
- Final `swift test`: **511 tests / 55 suites passed**, 118.495 seconds.
- Final `swift build`, Mac product build, Release app/helper builds, local packaging and strict signature validation passed. `git diff --check` passed.
- Actual user application, original configuration reference and original user shell: **three consecutive new OpenCode sessions** reached the OpenCode 1.19.3 welcome screen, with the selected configuration label and idle/running state. No prompt was submitted. Native screenshots are retained in the task scratch directory.
- After explicit user authorization, the previous stalled application was reopened. The saved configuration list and last selection survived. Later, six test processes were ended and their records cleared under explicit authorization; the latest working OpenCode session remains selected. The existing retained workspace was left intact.
- Final process verification: one application, one live shell, one OpenCode child; the OpenCode child's standard descriptors 0, 1 and 2 all reference the PTY. Live-generated integration matches a fresh final Host's generated integration exactly.

No commit, push, installation or provider update was performed. This confirms the reported startup path; it is not an unrestricted provider or shell-plugin compatibility claim.
