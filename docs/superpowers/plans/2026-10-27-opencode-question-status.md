# OpenCode question status repair

This is a bug fix in the existing v1 adapter and turn reducer, not a new subsystem.
The v0.1.4 SSE adapter ignores question lifecycle events. A completed result can
therefore remain visible while OpenCode is waiting for an answer. The newer TUI
bridge already tracks questions; its authority and v2 protocol remain unchanged.

1. Reproduce with complete synthetic OpenCode 1.19.4 question events through the
   production parser, ordered turn reducer and status tracker. Cover a previous
   completion, idle/busy/replayed messages while blocked, independent requests,
   replies, rejection, foreign sessions and malformed known events.
2. Validate the v1 question schema and retain request identities inside the Host
   adapter. A pending request takes precedence over activity and success candidates;
   only the matching reply/rejection releases that blocker. Rejecting a question
   answers the request; it does not establish cancellation of the whole turn.
3. Run the focused Swift regressions, executable production bridge tests, complete
   Swift suite and required build. Record any baseline/environment limitations.
   Do not replace the installed app/Host or operate existing user conversations.

Protocol references: OpenCode v1.19.4 `packages/schema/src/v1/question.ts` and
`packages/opencode/src/question/index.ts` in the upstream anomalyco/opencode repo.
