# OpenCode TUI criterion and Codex notify diagnosis

Field observations were supplied on 2026-10-26 from an affected Mac inspected on 2026-10-25, Australia/Sydney. Its installed baseline was v0.1.1, build 16, source `7e95ff5fa6adf88ec37b3e27dea239e50fd76205`. The live Host's image, parent bundle build, Interactive job type, hello revision and generation were checked separately and stayed unchanged. The earlier six successful discovery/real-execution trials remain valid within their original scope.

## OpenCode: a new text predicate has both false negatives and false positives

The old observer was deleted; its exact predicate cannot be recovered. The new explicit predicate searched case-insensitively for the continuous string `opencode` in the ten-row preview. A neutral-directory sample displayed a normal welcome/input screen with a block-character logo while that predicate stayed false at both 80 by 24 and 93 by 34. Input markers were present. The same process was independently verified as the real OpenCode 1.18.35 image, in the foreground PTY, with all three standard descriptors on that PTY.

A separate sample whose private directory name contained the brand matched only the directory line. Removing that line removed the match. Thus the new predicate can miss a normal logo and accept an unrelated directory name. No renderer modification is supported by this evidence.

`HostedTerminal.preview` returns at most the last ten nonempty rows of the viewport, even when asked for 100. The neutral sample still contained block glyphs, so clipping the top of the screen is not needed to explain this observation. Its first snapshot was about 16.9 seconds after create began and the UI comparison about 86.6 seconds after create began: this is not a recording of either historical fifteen-second window. The historical exact screen and deleted predicate remain unknown.

Future acceptance must record the criterion, its input scope, observation times and same-sample UI evidence. A brand substring is insufficient for readiness; a visible welcome/input screen is also not proof of login, trust approval, prompt execution or task success.

## Codex: valid array-table headers prevent argument generation

The real CLI 0.161.0 executed, but three catalogue snapshots around 9.1, 14.4 and 19.6 seconds contained no activity. Its actual argument vector had one element and neither MuxHaven's notify override nor `tui.notifications=true`. The same process environment produced a query exit of 1, no output, in about 7.6 milliseconds.

In a separate private login shell, the generated wrapper markers were present, no alias was defined, the hook was executable, `ZSH_SUBSHELL` was zero and `CODEX_HOME` was empty. This establishes the separate shell's context, not an instruction trace of the earlier automatic invocation.

The real config was valid UTF-8 and valid TOML. Ownership, mode, link count and no-follow path checks passed. Only syntax/type metadata was retained: two array-table headers were present, with no observed multiline strings, inline tables, float or date values. Original notify contained two arguments; their values were not shared.

The installed hook was queried with a synthetic private HOME/runtime and no Host connection, CLI execution, announcement or notify execution. All configuration values were synthetic. Changing only one header produced this sequence in each of three rounds:

| Header | Exit | Protocol and notification overrides |
| --- | --- | --- |
| `[synthetic]` | 0 | NUL-terminated fields, `port=`, notify and TUI override present |
| `[[synthetic]]` | 1 | Empty output |
| `[synthetic]` restored | 0 | Valid protocol and overrides restored |

The same three rounds also reproduced in the independent query-only script. A separate successful synthetic notify-chain query preserved its original two arguments without executing them. Query durations were milliseconds, excluding the 250-millisecond deadline as the cause of these samples.

The reader deliberately accepted only a TOML subset and rejected array-table headers. Its unreadable result prevents `HarnessLaunchArguments` from generating overrides. The shell's query-failure branch then invokes plain Codex before the announcement step. The parsing defect is directly reproduced. The exact automatic-call guard was not intercepted, so connecting that launch to the query-failure fallback remains a strongly supported inference from the actual missing arguments and same-environment query.

The fix must support array-table identity and validation while preserving the top-level notify command, rather than treating unreadable as absent. Nested notify keys cannot replace the root command. Existing ownership, permissions, no-follow, byte/depth bounds and fail-closed behavior remain requirements. This scope does not add support for all TOML value syntax or invent shell/task activity after failed integration.

## Acceptance and cleanup limits

Shell lifetime start, Codex turn completion and TUI terminal notifications are separate observations. No model task was submitted, existing notify was not executed, and no start/completion event was forged. The account/security notice was observed without changing settings. Real turn-complete delivery remains unverified.

All four private Host sessions were ended and forgotten; the three original session identifiers were retained. Shell/configuration hashes and the formal Host identity/generation were unchanged. The observer did not read or input to existing terminals.

Cleanup was partial: one private working directory remained occupied by two app-server roles and five other/shared tool processes at the final snapshot. Shared use could not be excluded, so no signals were sent to them and the directory was retained. Backend images also changed during observation without an observer-issued upgrade; the initiator is unknown. Neither the retained processes nor that drift establish a MuxHaven lifecycle defect. Do not act on historical PIDs or claim complete cleanup.

The observer corrected a wire UUID comparison and an initially wrong runtime environment key. Invalid initial probes were excluded from the causal A/B/A results. No product, repository, user configuration, installation, signing, CI or release mutation was performed during field investigation.

## Repository verification

Test-only revision `4cdf74abe1d0e914e2a6720cd17732bfb55c1fd0` ran in Xcode Cloud build 17 (`a8f786c1-4d28-48c8-a0cf-3c10f3813861`). The complete native suite executed 583 tests in 69 suites in 397.541 seconds and failed with ten issues, all in the new regressions: seven reader assertions, two actual-hook query/protocol assertions and one zsh-wrapper missing-notify assertion. Compilation and the existing tests passed. These results were inspected before changing production code.

The candidate reader tracks table identity per array element and resolves ancestor arrays through their latest element. It preserves root notify separately and rejects duplicate definitions and type collisions. Cloud build 18 (`3b9908a3-7a02-42fb-ae02-9300e95989c8`, source `2ae2727`) passed all new regressions, but the complete 583-test suite failed one existing assertion: `realClockStartupBudgetIsBoundedToFifteenSeconds(hanging: true)` measured 16.008176291 seconds against an upper bound of 16 seconds. The 393.586-second run is retained as failed; neither the OpenCode timer nor the assertion was changed.

Independent review identified an additional array-scope issue: Swift's canonical String equality can collapse TOML-distinct quoted keys, letting one array replacement erase another key's type-conflict history. Cloud build 19 (`c9d955c0-843e-46d1-bf76-8199fd7ce72f`, test-only source `aa35acd`) reproduced both exact-key failures. Its complete 584-test run finished in 387.015 seconds with those two issues plus one existing hook timing assertion: `launchArgsPrintsPortThenArguments` measured 257.746208 milliseconds against a 250-millisecond limit. The previous OpenCode real-clock cases passed unchanged in this run. Build 19 remains failed; no timing threshold was widened.

After inspecting those failures, table-entry storage was changed to decoded UTF-8 bytes. Distinct Unicode spellings remain distinct when TOML requires it; differently escaped spellings of the same decoded key retain the same identity.

Final candidate `fce164aa9cd8c8f3e575c6ad8f4b782324cf6643` passed Xcode Cloud build 20 (`0e0ace2c-f4e1-4f1a-940f-71605b5173c7`): **584 tests in 69 suites passed in 400.786 seconds**, and the workspace **BUILD SUCCEEDED**. The exact-key, reader, actual-hook query, zsh announcement and both previously failed timing tests passed. The independent invocation fixture also passed in 3.196 seconds. A scoped reviewer approved the corrected code with no remaining Critical, Important or Minor findings. Static/model review is not substituted for these native results; earlier builds remain recorded as failed.

The existing BUILD validation workflow was restored to disabled after every owned build completed. Its production release counterpart's attributes were verified unchanged. Four exact-SHA owned, unpublished diagnostic tags were removed; the published v0.1.0 and v0.1.1 identities were preserved.

Production changes remain limited to the reader. No locally installed App, formal Host or user configuration was changed, and no new release was reserved or published. Affected-Mac acceptance with the actual configuration and a real Codex notify callback remain unverified. A separate retest prompt preserves those boundaries and the shared-process cleanup restrictions.
