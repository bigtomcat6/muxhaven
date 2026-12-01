# File picker recovery and running-app packaging protection

## Observed failure

Settings → OpenCode configurations → Add configuration → Browse did not display its open panel. The application main thread was waiting normally in its event loop, and the empty editor could still be cancelled; this was not an observed main-thread deadlock.

The affected process was still running an older executable UUID while `build/MuxHaven.app` contained a newer executable UUID. Its logs repeatedly reported `Unable to display open panel` and an interrupted connection to `com.apple.appkit.xpc.openAndSavePanelService`. Earlier development packaging had replaced the bundle while the old process remained alive.

After the user explicitly authorized ending the one live terminal and reopening the app, the exact same Add → Browse flow opened the native file panel. Selecting an existing configuration returned its path to the editor. No file-picker or sheet-presentation source changes were needed. This implicates stale live application state after bundle replacement; the exact internal XPC rejection mechanism was not independently established.

## Prevention

The local packaging script now checks for an executable running at its output app path before building, and checks again immediately before publication. It refuses replacement with a message to quit first and does not terminate sessions. Process inspection failures also refuse publication. This prevents the observed ordinary development workflow; it is not an atomic exclusion protocol against an app launched in the interval after the final check.

A regression launches a signed, test-owned native waiting executable from a temporary app path containing spaces, an apostrophe and Unicode. It verifies that packaging refuses before creating a build lock, the process stays alive and the signed executable bytes remain unchanged. The packaging acceptance script includes this regression.

## Executed checks

- RED: the previous builder did not refuse the live executable and proceeded to building the synthetic checkout instead.
- GREEN: running-app regression passed with the new guard.
- `bash -n` for the packaging and packaging-test scripts passed.
- The full existing app packaging acceptance script passed with the real local app stopped: Release app/helper build, signatures, relocation, English/Chinese resources, metadata, icon, hook isolation, short PATH and refusal cases.
- All seven publication tests passed.
- Native UI: original failure reproduced; after authorized restart, Browse displayed the native panel and selecting a JSON returned to the editor. The test edit was cancelled; saved configuration references remain unchanged.

No Swift product sources were changed for this repair. No commit, push or installation was performed. The application is reopened after packaging so its loaded executable matches its bundle on disk.

After the packaging acceptance run, the rebuilt local app was reopened and the same Browse flow displayed its native open panel again. That panel is left open for the user. Invoking the new builder against this real running app refused replacement; the executable SHA-256 remained unchanged. The previously proposed separate verification copy could not be controlled because Computer Use did not approve that target, so acceptance used the actual application after the user's authorized restart instead. No remaining action is blocked on that separate copy.
