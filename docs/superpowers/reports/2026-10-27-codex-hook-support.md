# Codex hook support evidence gate

Date: 2026-10-28 (Australia/Sydney). Plan task: S3 of the 2026-10-27 phase 1
plan.

Status: **evidence gate NOT closed — Codex enhanced status BLOCKED for this
execution. S3 OPEN. Phase 1 live completion OPEN.** Codex remains notify-only in
the repository; no Codex source, tests, launch configuration or adapter behavior
was changed by this record.

This is the S3 gate document required by
[the phase 1 plan](../plans/2026-10-27-workspace-01-agent-status.md) before any
`CodexHookAdapter`, launch-profile value, hook argv or capability upgrade may be
implemented. It records what the repository actually does today, which runtime
facts are missing, and the minimum operator-supplied evidence needed to continue.

## 1. Terms used here

- **Not established in this execution** — no authorized probe, capture, trust
  decision or configuration inspection was performed during this task, so the
  fact is unknown. It does not mean the runtime lacks the feature.
- **Verified from source** — asserted only from the committed code at the SHAs in
  §2, not from runtime behavior.
- **Runtime feature unavailable** — never asserted in this document. Absence of
  evidence here is not evidence of absence in the installed CLI.

No provider process, version/help/config probe, capture, login, trust, permission
decision, installation, App/Host operation or global configuration read/write was
performed for this record. Raw private captures were not read; only previously
committed sanitized reports were consulted.

## 2. Inspected source basis

Checkout: `552092f7851a3db007a3979e5e369b8143fd811c`
(`feat(status): explain attention and observed capabilities`). Working tree was
clean before this report was created. Blob SHAs pin the exact contents read.

| Relative path | Blob SHA-1 | Used for |
| --- | --- | --- |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/CodexAdapter.swift` | `e5f7c4b6309564fc922c6479a75392e336543118` | notify grammar, outcome identity, capabilities, transport |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/Harness/HarnessAdapter.swift` | `f4a9a4047137d8deb8f4d8e06325c8647433f608` | `HarnessLaunchContext` fields; no hook/trust/profile input |
| `Packages/MuxHavenIngress/Sources/MuxHavenIngress/HarnessLaunchArguments.swift` | `769981e8c9ca4b9109f4f4743f9045227132faec` | generated Codex argv, notify chaining, fail-closed cases |
| `Packages/MuxHavenIngress/Sources/MuxHavenIngress/CodexNotifyConfiguration.swift` | `b738ee75a81dbd177d02b28aadbcf6cfda4c8656` | read-only notify discovery; no write path |
| `Apps/MuxHavenHook/main.swift` | `c25d51deb3c472e5d4409b6d380abccf9a2cadb2` | `codex-notify` forwarding, user-chain launch, stdout discipline |
| `Packages/MuxHavenHost/Sources/MuxHavenHost/Status/TerminalStatusRouter.swift` | `16224d7456e7bf3cd935d760a12ba618b05cae5e` | source routing, evidence source, capability assignment |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/StatusEvidence.swift` | `717b0183c9c1c63f249bbeb70fa2defcd194d6e4` | structural evidence fields, wire compatibility |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/HarnessSignal.swift` | `01cbf8308330dd5d32682477a9f33fd9e0f8da74` | ingress `StatusSource`; `ParsedSignal.outcome` |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/TerminalStatusTracker.swift` | `c76bee94d23a65a8a527ad8b362442ae4f7d0280` | last-outcome replay check, session binding, last-turn result |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/NotificationPolicy.swift` | `e44540161cf02e0a9ed5ae5485c7a5994624efa4` | notification transitions and coalescing |
| `Packages/MuxHavenCore/Sources/MuxHavenCore/HarnessActivity.swift` | `9ace8bc513ffb44a335d8435c65457fd23ca9467` | `AdapterCapabilities` bits, published `HarnessActivity` |
| `Apps/MuxHavenMac/Strings.swift` | `066a2f536bb671a6b2be28dc1721baf22dfaa8f4` | “Completion only”, transport labels, source label |
| `Packages/MuxHavenIngress/Tests/MuxHavenIngressTests/HarnessLaunchArgumentsTests.swift` | `2fb46cb48d4a53a9d92cb5a2576f03db0d030428` | existing argv/quoting/fail-closed coverage |
| `Packages/MuxHavenHost/Tests/MuxHavenHostTests/CodexAdapterTests.swift` | `f6658229e9840af9f3e4a2a41e8b47b0eb1adf16` | existing strict-shape coverage |

Read-only sanitized evidence and governing documents:

| Relative path | Blob SHA-1 | Used for |
| --- | --- | --- |
| `docs/superpowers/reports/2026-10-20-harness-surfaces.md` | `1f55d3fdbd612201fcf34299876ccaef2bccab98` | captured notify shapes/counts; historical version caveats |
| `docs/superpowers/reports/2026-10-22-phase-2-capture-evidence.md` | `5cd0f0cb3fa8fa62221f61040bcf81dde50c8c71` | four completion-shaped notify records; zero OSC 9 candidates |
| `docs/superpowers/reports/2026-10-25-v0.1.1-field-acceptance.md` | `e25de95579904b048c3b2a1bf069b0d92bf6e96d` | last field-observed Codex CLI version |
| `docs/superpowers/reports/2026-10-26-opencode-codex-field-diagnosis.md` | `d7d12c92faf2fe9be6725781e792fb338f1d2bcd` | failed notify delivery, array-table defect, open real-delivery gate |
| `docs/superpowers/reports/2026-10-27-agent-status-reliability-acceptance.md` | `c4354470dc553884274428817a7a2b15fec4b9f1` | current status/reliability baseline |
| `docs/superpowers/plans/2026-10-27-workspace-01-agent-status.md` | `0d4fc306fa47133c2efd581a895de0d65e00cfdd` | task S3 scope and required gate |
| `docs/superpowers/specs/2026-10-27-workspace-improvements-design.md` | `35adfdfa3032e2684e8cde15c05f0d5e1282cb16` | design §3 Codex constraints |
| `scripts/harness-capture/README.md` | `6358e2bb46f7b7291062aae104aab842cbfac8ef` | operator capture procedure and stop rules |
| `README.md` | `21f2aec2c7ae939684a13d3cd2cf57aca333e1b1` | published “completion-only” limit |

## 3. Verified current Codex notify behavior (source only)

### 3.1 Launch

`HarnessLaunchArguments.make(for: .codexCLI, ...)` produces exactly:

```text
-c  notify=<JSON array: [<hook executable>, "codex-notify", ("--", <user argv>...)]>
-c  tui.notifications=true
```

- The notify array is the existing hook executable plus a `codex-notify`
  subcommand. When a user notify chain was read, its unchanged argv follows a
  literal `--` separator; otherwise no separator and no trailing user argv.
- The value is one JSON argument per `-c`, so no shell evaluates it and the user's
  program is not split or re-quoted.
- `.unreadable` notify configuration throws before launch. `absent` and
  `arguments([])` both yield no chained user command, while a nonempty user chain
  is preserved in order. Empty strings, NUL bytes, and over-budget argv are
  rejected.
- No Codex files are generated; `generatedFiles` is empty.
- `CodexNotifyConfiguration` is read-only and fail-closed: explicit path only,
  no-follow components, owner/single-link/mode checks, 1 MiB bound, unsupported
  TOML syntax unreadable. There is no write or restore path. The `launch-args`
  query also refuses a nonempty `CODEX_HOME`, so custom configuration discovery is
  not attempted; the only configuration consulted is the operator's default
  `~/.codex/config.toml`.
- **No hook configuration is generated at all.** The generated argv contains no
  `hooks`, no hook-trust switch, and no `--dangerously-bypass-hook-trust`
  (verified by inspection; the string does not exist in the sources read).
- `HarnessLaunchContext` exposes only runtime directory, status socket, hook
  path, harness executable, the notify snapshot, environment and the OpenCode
  profile. It has no Codex working-directory trust, hook profile or hook config
  input, so there is currently no place a per-launch hook profile could be
  selected from.

### 3.2 `codex-notify` delivery

The hook executable, for the `codex-notify` subcommand:

1. Requires at least three arguments and strips the **opaque final payload**
   before interpreting an optional `--` and the user command.
2. If the remaining prefix is neither empty nor `--`-prefixed, returns without
   forwarding (fail-closed on unexpected argv shape).
3. Forwards the payload to the status ingress with `--source codex` and
   `--payload-arg <payload>`, under the existing 250 ms shared budget and the
   65,536-byte payload bound.
4. Then starts the unchanged user notify command with the same final payload,
   detached with `/dev/null` stdio, after forwarding.
5. Writes nothing to stdout for this path, so it cannot inject permission
   decisions or hook context into the harness.

Terminal binding comes from the environment (`MUXHAVEN_TERMINAL_ID` and the
status socket set by `HarnessLaunchContext.launch`); the provider `thread-id` is
used only as the harness session identity.

### 3.3 Parsing

`CodexAdapter.parse` accepts only a JSON object whose keys are exactly
`type`, `thread-id`, `turn-id`, `cwd`, `client`, `input-messages`,
`last-assistant-message`, with `type == "agent-turn-complete"`, string
`cwd`/`client`/`last-assistant-message`, string-array `input-messages`, and
nonempty control-free `thread-id`/`turn-id` up to 1,024 UTF-8 bytes; at most
65,536 payload bytes. Everything else yields no signals. Emitted signals:

```text
ParsedSignal(.status(.executionSucceeded), session: thread-id, outcome: "turn:<turn-id>")
ParsedSignal(.evidence(StatusEvidence(source: .codexNotify, event: "turn.completed",
             selectedSession: thread-id, rootSession: thread-id, transport: "notify")))
```

Consequences of that strict shape: a payload without `client` (documented as
optional in the historical source reference) or with `last-assistant-message:
null` is ignored rather than inferred. That is current intended behavior, and it
is also a reminder that this grammar rests on the committed round-4 structural
record in [the surfaces report](2026-10-20-harness-surfaces.md), not on any
current-runtime observation.

### 3.4 Routing, session attribution, replay handling, capabilities

- `TerminalStatusRouter` parses `.codex` source only for a Codex-kind terminal:
  `case (.codexCLI, .codex): CodexAdapter.parse(payload)`. Other source kinds are
  dropped, and terminal text is never a status ingress.
- `evidenceSource` for a Codex terminal is `.codexNotify` — the catalogue
  `StatusEvidence.Source`, not the ingress `StatusSource` of §3.5 item 4;
  `Strings` labels it “Codex integration”, and S2 renders `transport` as `Notify`
  only when present.
- Session binding: the `thread-id` becomes `HarnessSessionID`. The tracker binds
  the first session, refuses a later different session, and refuses unattributed
  status once bound. The provider `turn-id` is not a terminal identity.
- Outcome replay is bounded, not a general dedup guarantee: the tracker remembers
  only `lastOutcome`. When an outcome-bearing status signal arrives, that one
  identity is compared before any state change, so an immediately repeated
  identical outcome returns early: no status, staleness, `lastTurnResult` or
  notification change follows from that status signal. This holds only for the
  immediately preceding outcome-bearing status signal in the same
  tracker/binding: outcomes A → B → A re-delivering A looks distinct from the
  remembered B, so it is applied again as a new result (a new `lastTurnResult`
  and, with a new `since`, a new completion transition — subject to
  `NotificationPolicy`'s three-second coalescing). The memory is per tracker and
  clears on rebind (`lastOutcome = nil`) or a new tracker at restart, so the same
  identity string arriving later in that new binding is not treated as a replay.
  A distinct outcome is a new result; a completed result is kept as
  `lastTurnResult` separately from current activity. The tracker implements no
  history or out-of-order window, and no framework is proposed here.
- That early return covers only the status signal. Because `CodexAdapter` emits a
  status and an evidence signal per payload, the sibling `.evidence` signal is
  still applied unconditionally by the tracker, so a payload whose status is
  ignored as a replay can still refresh `evidence` (with its `observedAt`) even
  though no status, result or notification changed. “Replay changes nothing” is
  therefore not accurate for a two-signal payload.
- Capabilities are the static `CodexAdapter.capabilities ==
  [.succeeded, .sessionBinding]`, assigned by the router when a Codex terminal
  starts. So a running session advertises completion and conversation binding
  only; `Strings.capabilitySummary` shows “Completion only”, not working or
  permission coverage.
- Notifications are derived from status transitions in `NotificationPolicy`
  (invisible, unmuted, coalesced within three seconds per session). Because a
  replayed outcome returns before `applyStatus`, it produces no transition and no
  second notification — but only while that outcome remains the remembered last
  one, as above. Reordered cross-transport delivery, a replay separated by another
  outcome, and the relationship between hook identity and notify `turn-id` are
  **not established in this execution**; see §3.5 and §4.

### 3.5 Coexistence requirements for any future hook transport

These are derived from the current code, not from runtime observation. They
constrain any later hook work and are recorded here so they are not rediscovered
mid-implementation:

1. Notify stays installed for every Codex launch; a hook transport must be
   additive and must not remove or reorder the user's notify chain.
2. The two transports must not each report a completion for one turn. Either
   notify remains the sole completion authority and the hook reports no
   completion, or both transports carry the same provider turn identity for that
   turn **and** the hook completion is delivered where the tracker's remembered
   `lastOutcome` is still that turn — which is not merely the same identity
   string, because the single-slot memory loses the identity as soon as another
   outcome intervenes, the terminal rebinds, or the tracker restarts. This
   identity relationship between hook events and notify `turn-id`, and the
   delivery ordering it depends on, are **not established in this execution**;
   they are required work for a future coexistence gate, not a guarantee the
   current code provides. Either way a hook `.evidence` signal can still update
   evidence on its own (see §3.4), so “exactly one result and one notification”
   does not by itself mean an observable payload had no effect.
3. Session identity must still resolve through `thread-id`-equivalent provider
   identity; a hook event without a stable conversation id cannot bind or speak
   for a bound session.
4. Two different enums must not be confused. The ingress `StatusSource` in
   `Packages/MuxHavenCore/Sources/MuxHavenCore/HarnessSignal.swift`, carried
   inside the local `StatusIngressMessage` that the hook sends to the Host status
   socket, is **not** the catalogue `StatusEvidence.Source` serialized to GUIs.
   S3 explicitly permits ingress-only `StatusSource` cases (per the approved S3
   files/interfaces) so a hook can be routed and parsed distinctly; that value is
   decoded by the Host and never reaches a GUI. Such a value would still need a
   Host that knows it, so a new hook helper and an older Host remain a separate
   pairing question; it does not affect catalogue decoding in a GUI. What remains
   forbidden is a new serialized `StatusEvidence.Source` discriminator: hook
   evidence must reuse `source: .codexNotify` (already in the catalogue and
   labeled “Codex integration”) and may set the optional `transport: "hook"`.
   Reusing an existing source case keeps older decoders working, because a client
   whose `StatusEvidence` predates the optional `transport` field simply ignores
   that extra key. An unrecognized serialized source value would instead fail to
   decode, which is what the older-GUI restriction protects.
5. Capabilities may only be widened per launch after the hook transport is
   verified working for that launch; configured-but-untrusted hooks must keep the
   completion-only set and the “Completion only” label.
6. The hook path must keep the 65,536-byte bound, launch-scoped private files and
   cleanup, and must write nothing to stdout that a harness could interpret as a
   permission decision or context injection.

## 4. Verified versus unverified

| Item | Status |
| --- | --- |
| Notify remains the only implemented Codex integration; no `CodexHookAdapter` exists | Verified from source |
| Generated Codex argv is exactly the two `-c` overrides in §3.1; no hooks, trust or bypass flag | Verified from source |
| User notify chain is preserved as separate argv and runs after forwarding with the same payload | Verified from source (synthetic tests cover argv/quoting) |
| Strict completion grammar, outcome identity `turn:<turn-id>`, 65,536-byte bound | Verified from source |
| Outcome replay cannot re-apply status, `lastTurnResult`, staleness or a notification | Verified from source, only for an immediately repeated identical outcome in the same tracker/binding; it does not survive an intervening different outcome, a rebind or a restart |
| A replayed two-signal notify payload leaves the tracker wholly unchanged | **Not true**; the sibling `.evidence` signal is still applied (verified from source) |
| Capabilities are `[.succeeded, .sessionBinding]`; no working/request coverage is advertised | Verified from source |
| `codex-notify` writes nothing to stdout and returns no decision JSON | Verified from source |
| A new ingress-only `StatusSource` case is compatible with older GUIs | Verified from source for that boundary; not a claim about an older Host decoding a new ingress value |
| A new `StatusEvidence.Source` value is compatible with older GUIs | **Not established**; the serialized source is a closed enum today, so hook evidence must reuse `.codexNotify` plus optional `transport` |
| Installed Codex CLI version/build and its upstream source SHA **today** | **Not established in this execution** (no probe authorized). Historical field observations differ: 0.163.0 in the 2026-10-20/22 acceptance records and 0.161.0 on 2026-10-25/26. Neither identifies the current install |
| Official hook/trust documentation matching that installed build | **Not established in this execution**; only plan/spec links, with no version-pinned comparison |
| Per-launch **additive** hook configuration that leaves user/project hooks and notify intact | **Not established in this execution**; only notify overrides are generated, and `HarnessLaunchContext` exposes no hook input |
| Hook trust model, trust prompt/state location, and whether trust is grantable per launch directory without global edits | **Not established in this execution** |
| Whether hook events carry ids that correlate with notify `thread-id`/`turn-id` | **Not established in this execution**; no committed Codex hook capture was found in the repository |
| Observed start / prompt-submit / permission-request / resume / interrupt / end event shapes for any installed version | **Not established in this execution**; no committed Codex hook capture was found |
| Coexistence: hook delivery alongside the existing notify chain, without duplicate results | **Not established in this execution** |
| Reordered cross-transport replay (hook after notify, or notify after hook) suppressed by the single `lastOutcome` slot | **Not established**; requires provider ordering evidence and the future coexistence gate |
| Hook event identity versus notify `turn-id` proving one shared turn identity | **Not established**; an equal provider id is not itself evidence that delivery is adjacent in the tracker |
| Real end-to-end notify completion delivery through the fixed array-table reader | **Still unverified**; the 2026-10-26 field report says real turn-complete delivery was not proven |
| Runtime feature availability of Codex hooks | **Not assessed**; this document makes no claim either way |

## 5. Why the gate cannot be closed in this task

Closing the gate requires facts that only the operator's runtime can supply. This
execution had no authorization to launch Codex, read its configuration, accept a
trust prompt, or capture events, and inventing schema from documentation is
explicitly forbidden. Specifically missing:

1. **No pinned runtime.** Without the installed version/build and its matching
   documented hook contract, a frozen payload table would be a guess.
2. **No injection path evidence.** The repository currently has no launch-time
   hook configuration and no context field for one. Whether Codex can accept an
   additive per-launch hook definition through documented overrides — while
   preserving user/project hooks and the notify chain — is unobserved here.
3. **No trust evidence.** Configured-but-untrusted hooks must not advertise
   coverage. How trust is granted, where it is recorded, and whether it can be
   scoped to a throwaway launch directory without editing global configuration is
   unknown. A bypass-trust flag is prohibited and must never be added.
4. **No event identity or correlation evidence.** Start/request/resume/interrupt/
   end identities and their relationship to notify `turn-id` are unknown, and no
   observed delivery ordering exists either. A shared turn id alone would not
   prove cross-transport deduplication: the tracker remembers only the last
   outcome, so suppression also depends on the two completions being adjacent in
   that tracker. Without both facts a hook completion cannot be deduplicated
   safely against the notify completion for the same turn, and sibling requests
   cannot be cleared safely.
5. **No capture support for this target.** The operator kit documents Claude hook
   collection and Codex notify/approval collection only; it has no Codex hook
   mode. Extending it would need its own authorization and disposable-HOME tests,
   which are outside S3's documentation-only scope.

Therefore S3's evidence gate is recorded as **BLOCKED**, and the smallest correct
product state is the current notify-only adapter with its limits visible.

## 6. Minimum operator evidence inputs required

All of the following are user-operated, under
[the capture kit's stop rules](../../../scripts/harness-capture/README.md). Return
only the printed capture directory path and blocked-step names; raw payloads stay
private and are not pasted into chat or the repository. Raw captures may contain
prompts, paths, file contents, account names and identifiers.

1. **Runtime identity, stated by the installed tool itself.** The version/build
   string the operator sees from the installed Codex (its own displayed version
   or version command), with the release/tag it corresponds to, plus the upstream
   source SHA if the build reports one. No agent-run probe; no upgrade to obtain a
   version.
2. **Version-pinned hook and trust documentation** for exactly that build
   (official hooks/trust and configuration pages), so the documented contract can
   be compared with observed behavior rather than assumed.
3. **Per-launch additive configuration evidence.** A comparison of the user's
   configuration before/after a launch that adds MuxHaven hooks, showing that
   existing user/project hooks and the notify array are unchanged; the operator
   performs the edit decision, and the kit's existing checksum comparison is used
   as limited evidence only.
4. **Trust behavior evidence.** Whether the launched directory's hooks require a
   trust decision, where that decision is recorded, and whether the operator can
   grant it for the throwaway directory only. Stop at every login, upgrade, trust
   and global-configuration gate; never accept a bypass-trust or auto-approval
   route to obtain evidence, and never allow the agent to answer the prompt.
5. **Sanitized event captures** for one ordinary turn that naturally exercises:
   session start, prompt submit, one permission request left pending then
   manually allowed once, one pending request denied, an interrupt, and a normal
   end. Per event, the privately reviewed sanitized result must establish the
   event name, its closed field set, which fields are stable identifiers, and
   their relationship across events.
6. **Coexistence capture** proving the existing notify chain still fires for a
   normal completion while hooks are also delivering, whether the two completions
   share an identity, and the observed delivery order/adjacency between them. The
   ordering matters because the tracker's replay suppression covers only an
   immediately repeated outcome; identity equality alone is not sufficient.
7. **Blocked-step report.** Any step that auto-allows, never prompts, or is gated
   by trust/login/upgrade must be reported as blocked by name; absent events are
   never substituted with invented payloads, and Bash evidence is never
   substituted for a missing file/approval tool.

If items 1–7 cannot be obtained, S3 and the richer Codex capability remain open
and notify-only stays in place; independent phases 2–5 may still proceed.

## 7. If the gate is later satisfied

Only then, and before implementation, append to this report: the exact pinned
version and source, the closed payload schemas, the additive argv/config merge,
the trust scope, and an event-to-signal table with correlation and dedup rules.
The frozen table must also state: configured-but-untrusted emits no claimed
coverage; malformed/foreign/stale events are ignored; notify plus hook completion
for one turn yields exactly one result and one notification **under the verified
ordering, identity and rebind assumptions the table records**, not by identity
alone; requests without stable identities never clear sibling requests; a replayed
payload's separate evidence signal is accounted for rather than assumed inert;
stdout remains free of decision JSON; the 65,536-byte bound and launch-scoped
cleanup are preserved; capabilities are raised only per verified launch; and the
existing serialized evidence source `codexNotify` (labeled “Codex integration”)
plus optional `transport` keeps older GUIs readable, while any new ingress-only
`StatusSource` case stays local to the Host socket.

No design beyond that approved contract is proposed here.

## 8. What this record does not claim

- It does not claim Codex hooks are unavailable, unsupported by the installed
  CLI, or documented incorrectly.
- It does not claim notify end-to-end delivery is proven; the last field evidence
  is that it was not.
- It does not claim any version, payload field, captured sequence, fixture, test
  result, trust mechanism or capability that was not listed as verified above.
- It does not claim a general replay-deduplication guarantee. Only an immediately
  repeated outcome in the same tracker/binding is suppressed, and a two-signal
  notify payload can still refresh `evidence`.
- It does not close S3, task completion or phase 1 live acceptance, and it is not
  an acceptance report.

## 9. Documentation checks

- All referenced paths were opened or hash-checked in the checkout named in §2;
  report-relative links resolve from `docs/superpowers/reports/`.
- `git diff --check` passes, and the new untracked report was checked with
  `git diff --no-index --check /dev/null <file>`.
- Replay wording was re-checked against `TerminalStatusTracker.apply` and
  `CodexAdapter.parse` on 2026-10-28: the tracker keeps a single `lastOutcome`
  slot that resets on rebind, and the parser's separate `.evidence` signal is not
  covered by that early return. The report now states that limit instead of a
  general dedup guarantee; no source was changed to match the text.
- The two source types were also re-checked: the ingress `StatusSource` enum is
  local to the Host status socket, while `StatusEvidence.Source` is the catalogue
  enum that older GUIs decode. The report keeps the ingress relaxation permitted
  by approved S3 and still requires hook evidence to reuse `.codexNotify` with an
  optional `transport`.
- No Swift, Python or packaging command was run, because this change is
  documentation only and no product behavior changed.
