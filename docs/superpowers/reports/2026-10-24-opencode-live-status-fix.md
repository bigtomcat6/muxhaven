# OpenCode live-status repair

Date: 2026-10-24, Australia/Sydney.

## Confirmed causes and behavior

The installed OpenCode **1.19.3** was exercised with an isolated HOME/XDG location, an empty working directory and a loopback-only synthetic OpenAI-compatible provider. No account credentials or paid provider requests were used.

- Default-model user and assistant messages omit `variant`. Requiring it discarded the user prompt, prevented session binding and discarded completion. The parser now accepts absent variant and optional token total while rejecting mistyped fields, mismatched session IDs and unknown message shapes.
- OpenCode sends `busy` and `idle` housekeeping after an assistant message with a completed timestamp and `finish: stop`. The monitor now preserves that explicit result until another captured user prompt starts a turn, including another prompt in the same session.
- Retry events now publish Retrying. `permission.replied` accepts once, always and reject. A reply means the request has been answered; rejecting one tool does not establish turn failure or cancellation.
- In the real reject scenario, the assistant finished with `tool-calls`, then the server reported idle without a success/cancellation event. This now returns to Idle without inventing an outcome. Explicit Completed/Failed/Cancelled results remain visible after subsequent idle events.
- One real TUI attempt exceeded the previous five-second subscription budget and stayed Monitoring lost. Initial subscription now has one **fifteen-second** total budget. Only initial connection refusals receive this grace; invalid HTTP/MIME/URLs and established stream loss still fail closed. Headers at or after the deadline cannot restore monitoring.

The completion check still requires the captured assistant shape, a valid completed timestamp and `finish: stop`. Summary updates, incomplete messages, unknown finish reasons and `tool-calls` alone are not success. No terminal-screen scraping or output-silence heuristic was added.

## Verification

Private local evidence is in `.superpowers/sdd/2026-10-24-opencode-live-status/`. It contains only isolated synthetic fixtures and diagnostic artifacts, not the user's OpenCode configuration contents or credentials.

- Initial RED: missing-variant binding/completion and retry/always regressions failed before the fix.
- Additional RED: idle mapping/rejected-tool regression failed with two issues; a six-second startup regression failed against the old five-second budget.
- Focused intermediate GREEN: 62 tests in nine suites passed before extending the startup budget.
- Final full suite: **520 tests in 56 suites PASS**, 109.660 seconds (`full-test-final.log`).
- `swift build` and `swift build --product MuxHavenMac`: PASS after the final source changes.
- Release bundle: `scripts/build-app.sh` PASS; final app and bundled hook passed strict codesign verification (`packaging-final.log`). The running app was quit before replacement and only reopened after publishing completed.
- `git diff --check`: PASS.

A disposable helper linked against the actual built Core/Host launched a real OpenCode TUI through the production zsh integration and bundled hook protocol. It observed catalogue updates from the real monitor and router:

| Scenario | Observed catalogue states | Result |
| --- | --- | --- |
| Normal response | Working → Completed | PASS |
| Allow Bash once | Working → Waiting for input → Working → Completed | PASS |
| Reject Bash | Working → Waiting for input → Idle | PASS; no fabricated outcome |
| Synthetic HTTP 400 | Working → Failed | PASS |
| Synthetic HTTP 429/retry | Working → Retrying → Working → Completed | PASS |
| Abort during response | Working → Cancelled | PASS |

Each final state stayed stable after server housekeeping and monitoring remained Live. Normal response and the next allow scenario reused the same OpenCode session, verifying another prompt can restart work after completion. The helper terminated and shut down only its owned terminal afterward. The Bash fixture executed only `printf synthetic-local` in the disposable directory.

Earlier probe attempts exposed two fixture limitations: JSON boolean responses required fragment decoding, and using a prior tool conversation suppressed the second synthetic tool call. These were corrected in the disposable helper, not by weakening production validation. Another attempt established the startup-budget failure described above. Raw diagnostic failure logs remain available; the final successful run is `host-live-final.log` with `host-status-transitions.json`.

## Native macOS verification

The final release bundle was launched through the native UI. A new shell terminal in the disposable directory started real OpenCode with the same isolated HOME/XDG locations and synthetic configuration. A prompt was submitted to that TUI's own loopback server; its permission was answered once through the same local API. The actual MuxHaven window showed:

1. **Waiting for you** and a **Needs you 1** toolbar badge while the synthetic Bash request was pending.
2. **Completed** after answering once and receiving the final response; the Needs you badge cleared.
3. The final result remained visible after housekeeping.

This verifies production Host → app model → native status/badge display. The prompt and permission were driven through OpenCode's local API, not by typing into its permission UI. Native system notification banners were not accepted.

The app then quit normally, ending only the newly created synthetic terminal. Its previous launch directory/tool were restored and the test directory was removed from recent choices using the real PreferencesStore; saved configuration references and the selected reference ID were checked unchanged. The local provider was stopped. A final reopen displayed the original saved configuration and retained workspace with no test sessions. Settings → Add configuration → Browse opened the system file panel and Cancel returned normally; the empty draft was cancelled. The repaired app remains open on Home.

## Limits and repository state

This validates the actual installed OpenCode version, the production Host pipeline and synthetic provider scenarios. It does not establish unrestricted future-version/provider compatibility. Permission parsing is still limited to the captured Bash structure; general questions and other permission metadata are not claimed supported. Selecting an older TUI conversation without submitting a prompt does not establish a new binding. A lost stream still needs authoritative recovery; reconnecting headers alone do not restore health.

The native macOS app check is separate from the helper's real Host catalogue observations. Notification banners/click-through, screen-sharing suppression, macOS 14 and all provider-specific errors remain outside this verification. Saved configuration references and original source files are not changed by these parser/monitor fixes. Changes remain uncommitted; no install, notarization or remote release is claimed.
