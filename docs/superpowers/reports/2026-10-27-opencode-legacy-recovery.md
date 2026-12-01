# OpenCode legacy recovery verification

Date: 2026-10-27 (Australia/Sydney).

## Behavior

Old Hosts could retain a child-conversation ID. Native `session list` lists roots,
so the previous validator conflated a child ID with missing history or a wrong
directory. The GUI also displayed the raw English Host error.

Recovery review now queries only id, parent_id, project_id and directory in the
native SQLite database. It opens read-only, never creates/migrates the database,
and runs no OpenCode command or login shell. This also avoids the native list's
default 100-root limit. Ancestry is checked in one read transaction, bounded to
32 identities and two seconds, with cycle, directory and project checks.

A child yields a proposal showing the saved and verified main IDs. Confirming
rechecks the main ID; another changed root requires another confirmation. Cancel
does not call recover or update a retained record. The existing Host recovery path
independently validates the explicit root and commits it through normal recovery.

Shared error categories distinguish missing history, directory mismatch, a missing
parent, invalid ancestry/metadata, unavailable storage, and unavailable OpenCode
or login-shell discovery. The existing launchFailed string RPC remains unchanged.
The UI resolves both these reasons and known old Host reasons in English/Chinese;
unknown errors use the localized recovery-failed message.

## Verification record

- RED: new resolver/model APIs were absent; the localization coverage test found
  all 17 initially missing Chinese entries. The invalid-directory regression
  reproduced the incorrect native-start error before its fix.
- Review RED: a fixture forbidding native instance commands reproduced the unsafe
  native-list preflight. The executable-discovery regression reproduced the raw
  login-shell failure before normalization.
- Focused final metadata/recovery/model/localization checks passed: 12 Mac tests
  in two suites and 19 Host tests in two suites, including parameterized cases.
- Native project source inventory passed; full release-tooling tests passed
  109/109 with normal process-inspection access. The first sandboxed run failed
  three watchdog cases because their controlled process groups were inaccessible.
- `swift test --no-parallel` ran 758 tests across the four package targets:
  757 passed; `LocalTerminalHostTests.statusEventsStayOrderedAndCatalogueCoalesces`
  failed its existing 240 ms timing assertion. The unchanged test passed when
  rerun alone (0.685 seconds). This is not reported as a clean full-suite pass.
- `swift build` and `swift build --product MuxHavenMac` passed.
- `bash scripts/app/test-build-app.sh` passed: local release assembly, helper
  isolation, signatures, relocation, actual owner Strings resolution in both
  languages, running-bundle guards and unsafe-path refusal checks.
- The current Swift Build backend emits native resource bundles and aggregate
  module objects. The initial packaging check exposed its old flat-layout
  assumption; the test now supports both native SwiftPM and Swift Build layouts.
  Both signature/relocation and English/Chinese runtime resource checks passed.
- A missing intermediate ancestor does not prove the root was deleted. The
  packaged Strings regression first failed for that overstatement, then passed
  after both translations were changed to say the main conversation cannot be
  verified because an ancestor record is missing.

## Independent review and limits

A fresh reviewer identified the native CLI initialization side effect and missing
discovery localization. Both were reproduced by regressions and addressed. Native
CLI discovery has been removed from review entirely; static release-path rules
come from the pinned OpenCode 1.19.3/1.19.4 database implementation. Native commands
can initialize services even when only metadata is requested.

The first default full-suite run triggered concurrent process/timing failures and
a terminal-parser crash. Final full verification uses the release runbook's
`--no-parallel` mode. The initial implementation changed no terminal publication
logic. The follow-up below corrects the catalogue test that caused the failure.

The running app and Host have not been restarted, installed, updated or replaced.
No real-account provider was launched and no real conversation was recovered.
An isolated native SwiftUI preview compiled the production form, model and Strings
resolver with a synthetic SQLite database and a fake recovery action. Actual UI
clicks verified the Chinese child/root confirmation, cancel with no submission,
confirmed root-only submission, and distinct Chinese missing-ID/directory-mismatch
errors. The preview was explicitly labeled simulated and closed after the check.
No real provider/Host recovery or reboot acceptance is claimed.

The read-only path matches verified 1.19.x release storage using saved HOME/XDG
and an inherited OPENCODE_DB override. This does not retroactively capture custom
database/channel flags absent from old launch records. Other storage locations
are never searched or guessed. An old running Host retains its own post-confirmation
validation implementation until the user explicitly updates it; no compatibility
check authorizes replacing a busy Host.

See the [design](../specs/2026-10-27-opencode-legacy-recovery-design.md) and
[test-first plan](../plans/2026-10-27-opencode-legacy-recovery.md).

## Catalogue timing assertion investigation

The original serial-run failure measured 237.972625 ms against a 240 ms lower
bound. The Host enforces 250 ms between **publications**, using each subscriber's
lastEmission. The test instead started its second stopwatch after **receiving**
the previous snapshot. AsyncStream delivery and the helper task group's resumption
can occur later than publication, so the remaining time to the next valid
publication can be less than 240 ms. A 12.03 ms consumer delay is sufficient to
explain the original measurement without an early Host publication.

The publisher and original test files are byte-for-byte identical at the pre-change
base `f261989` and recovery implementation `9c455bf`. A temporary source snapshot
of the base was built independently, with its own hook, catalogue, runtime and
synthetic shell. The same diagnostic was applied to both versions: read the publisher’s recorded
lastEmission instants on the Host actor, and delay the consumer by 80 ms after the
first status snapshot. No OpenCode recovery function executes on this Claude
fixture path.

| Version | Consumer delay | Host-recorded publication gap | Old measured gap | Old assertion |
| --- | ---: | ---: | ---: | --- |
| Base f261989 | 0 ms | 251.732 ms | 251.465 ms | Pass |
| Base f261989 | 80 ms | 250.544 ms | 166.540 ms | Fail |
| Recovery 9c455bf | 0 ms | 252.403 ms | 252.043 ms | Pass |
| Recovery 9c455bf | 80 ms | 255.056 ms | 172.782 ms | Fail |

Both versions honor the publisher-clock limit while reproducing the old assertion
failure. This is a pre-existing consumer-time assumption, not a publication-rate
regression introduced by recovery. The temporary timestamp accessor was removed;
LocalTerminalHost.swift remains byte-for-byte identical to the base.

The test now starts each interval before registering its subscriber. A fresh
subscriber supplies a known origin for the stale-input phase. Both first-update
assertions require 250 ms. The original subscriber is consumed **before** waiting
for the fresh subscriber, and its second publication must not arrive before
500 ms from its own registration origin. The same final status must reach both
subscribers. Zero-delay and 80 ms slow-consumer cases are part of the regression.
No production publication behavior or period was changed.

An independent follow-up review identified that checking only the fresh
subscriber would lose coverage of successive emissions on the original
subscriber. This was reproduced: a temporary baseline with lastEmission updates
removed passed the initial replacement test. Adding the original-subscriber
500 ms check made that mutation fail in both cases (observed 254.74 ms and
344.39 ms). The corrected test passed with the real publisher on the recovery
branch (1.221 seconds) and base (1.738 seconds).

A second mutation shortened only the disposable baseline's period from 250 to
200 ms. The final test rejected both cases with six assertion failures covering
the first, second and fresh-subscriber publications. All temporary mutations were
restored. These checks retain coverage of both cadence and emission bookkeeping;
the follow-up changes only tests and verification notes.

## Ingress handoff deadline follow-up

A later complete Debug serial run passed both catalogue cases, but reported three
other failures: the ingress handoff test received 230 of 231 expected messages
when its batch-wide two-second deadline expired, and two unchanged zsh cases
timed out waiting four seconds for their synthetic `done` marker. That run is
also not a clean full-suite pass. The zsh failures were in the `custom` directory
and `suspend` cases; their exact timeout causes were not instrumented or inferred.

The original handoff test, ingress client and ingress server are identical at
the pre-change base and recovery commit. This test checks mailbox overflow while
the terminal queue is blocked; it does not specify throughput for 256 separate
connections. The two-second deadline was created once before all 256 sends.
Adding a controlled 12 ms delay to each synthetic server callback reproduced
that unrelated batch limit on both independently built versions: the base failed
at 136/137 received after 2.123 seconds, and the recovery branch at 133/134 after
2.140 seconds. Each client's existing 250 ms send deadline remained intact.

The test now applies the same two-second deadline to each handoff and covers both
zero delay and 12 ms delay. It retains all 256 sends, the blocked terminal queue,
monitoring-loss/disconnection checks and rejection of the replacement harness.
Cancellable one-millisecond polling and a one-minute test limit bound the fixture.
Neither the client nor server's 250 ms transport deadline changes. The delayed
case cannot drain the mailbox because the terminal gate remains closed until
all messages have been received. A follow-up independent code review found no
remaining code issues in either timing correction.

The corrected handoff test passed both cases on the independently built base
(5.295 seconds). A Debug focused run of TerminalStatusHandoffTests, the catalogue
test and the entire unchanged ZshIntegrationTests suite passed all 34 tests in
three suites (17.521 seconds), including the previously failing zsh cases.
The zsh test and production shell code have not been changed as part of this fix.

## Final follow-up verification

`swift test -c release --no-parallel` completed with exit code 0: 758 tests in
90 suites passed (122 Mac, 21 Ingress, 497 Host, 118 Core). The startup-budget
fixture's nested one-test subprocess is not counted twice. Both corrected timing
tests and the unchanged zsh integration suite passed in this complete run.
This is optimized-build full-suite evidence; the intermediate Debug full-run
failures and their narrower follow-up evidence remain recorded above.

Final `swift build` and `swift build --product MuxHavenMac` also completed with
exit code 0. The follow-up changes only two tests and their plan/report; the
earlier packaging and simulated UI evidence applies to the unchanged recovery
implementation. No running app, Host or existing terminal was updated or replaced.

## Pre-merge compatibility review

An independent review of PR #44 against the newer main found one minor diagnostic
regression: the existing discovery-revision refusal from an older Host was mapped
to generic directory/configuration retry guidance. The form now recognizes that
known refusal and localizes the instruction to finish current tasks, then use
Update Background Host in Settings. The Host refusal and update flow are unchanged.

A regression invokes the real HostHello discovery validator through the recovery
model. Before the mapping fix, both assertions failed: the form displayed generic
Chinese recovery guidance instead of the localized update instruction. After the
fix, all 13 model/localization tests in two suites passed. The packaged owner
Strings probe was extended to check this guidance in both English and Chinese.
A follow-up independent review found no remaining code issues.

At review time GitHub reported no PR checks, Actions runs, submitted reviews or
review threads. The repository only defines a manual release workflow, and the
release runbook disables automatic Xcode Cloud PR triggers. Absence of checks is
not reported as a successful Cloud CI run. Validation of the proposed merge uses
the native CI build/test commands in an isolated source snapshot; the final
pre-merge result is recorded in the PR description.
