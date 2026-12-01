//! Decode-only shapes for discarded Host payloads. Mirror Swift's Codable keys;
//! no values from these shapes survive decoding or become SSH reply fields.

use serde_json::Value;

use super::{Uuid, parse_host_session, parse_process};
use Shape::*;

type Fields = &'static [(&'static str, Shape)];

enum Shape {
    Object(Fields),
    Cases(Fields),
    StringEnum(&'static [&'static str]),
    Array(&'static Shape),
    Optional(&'static Shape),
    Check(fn(&Value) -> bool),
}

impl Shape {
    fn accepts(&self, value: &Value) -> bool {
        match self {
            Object(fields) => {
                let Some(object) = value.as_object() else {
                    return false;
                };
                fields.iter().all(|(key, shape)| match object.get(*key) {
                    None => matches!(shape, Optional(_)),
                    Some(value) => shape.accepts(value),
                })
            }
            Cases(cases) => {
                let Some(object) = value.as_object() else {
                    return false;
                };
                if object.len() != 1 {
                    return false;
                }
                let (name, payload) = object.iter().next().expect("one case");
                accepts_case(cases, name, payload)
            }
            StringEnum(names) => value.as_str().is_some_and(|name| names.contains(&name)),
            Array(element) => value
                .as_array()
                .is_some_and(|items| items.iter().all(|item| element.accepts(item))),
            Optional(shape) => value.is_null() || shape.accepts(value),
            Check(check) => check(value),
        }
    }
}

fn accepts_case(cases: Fields, name: &str, payload: &Value) -> bool {
    cases
        .iter()
        .any(|(key, shape)| *key == name && shape.accepts(payload))
}

macro_rules! object {
    ($($key:ident: $shape:expr),* $(,)?) => { Object(&[$((stringify!($key), $shape)),*]) };
}

macro_rules! cases {
    ($($key:ident: $shape:expr),* $(,)?) => { Cases(&[$((stringify!($key), $shape)),*]) };
}

const EMPTY: Shape = Object(&[]);
const STR: Shape = Check(Value::is_string);
const BOOL: Shape = Check(Value::is_boolean);
const DATE: Shape = Check(Value::is_number);
const I64: Shape = Check(Value::is_i64);
const U64: Shape = Check(Value::is_u64);
const I32: Shape = Check(|value| value.as_i64().is_some_and(|n| i32::try_from(n).is_ok()));
const U32: Shape = Check(|value| value.as_u64().is_some_and(|n| u32::try_from(n).is_ok()));
const UUID: Shape = Check(|value| value.as_str().and_then(Uuid::parse).is_some());
const WRAPPED_UUID: Shape = object!(rawValue: UUID);
const HARNESS_ID: Shape = object!(rawValue: STR);
const SURFACE: Shape = StringEnum(&["tui", "conversation"]);

pub(super) fn valid_other(name: &str, payload: &Value) -> bool {
    let Cases(cases) = OTHER else { unreachable!() };
    accepts_case(cases, name, payload)
}

const OTHER: Shape = cases!(
    ok: EMPTY,
    session: object!(_0: Check(|value| parse_host_session(value).is_ok())),
    attachment: object!(_0: UUID, _1: BOOL),
    update: object!(_0: PRESENTATION),
    endAndForgetReview: object!(_0: Optional(&object!(route: ROUTE))),
    worktree: object!(_0: WORKTREE),
    worktrees: object!(_0: Array(&WORKTREE)),
    repositorySnapshot: object!(_0: REPOSITORY),
    repositoryDiff: object!(_0: object!(text: STR, isBinary: BOOL, isTruncated: BOOL)),
    repositoryFailure: object!(_0: REPOSITORY_PROBLEM),
    conversation: object!(_0: CONVERSATION_UPDATE),
    conversationToolDetail: object!(_0: TOOL_DETAIL),
    conversationFiles: object!(_0: Array(&STR)),
    recreateContext: object!(_0: RECREATE),
    sourceEndReceipt: object!(_0: SOURCE_END),
    upgradeStatus: object!(_0: UPGRADE_STATUS),
    retirementReceipt: object!(_0: object!(host: HOST, directoryRevision: U64)),
    maintenanceEffectStatus: object!(_0: MAINTENANCE_STATUS),
);

pub(super) fn valid_failure(payload: &Value) -> bool {
    payload.as_object().is_some_and(|object| object.len() == 1)
        && object!(_0: HOST_ERROR).accepts(payload)
}

const HOST_ERROR: Shape = cases!(
    unknownTerminal: EMPTY, notRunning: EMPTY, stillRunning: EMPTY, tooManyTerminals: EMPTY,
    invalidSize: EMPTY, openCodeConfigurationUnavailable: EMPTY, surfaceSwitchOutcomeUnknown: EMPTY,
    launchFailed: object!(_0: STR),
    openCodeTabs: object!(_0: StringEnum(&["unsupported", "unavailable", "staleTarget", "readOnly", "cancelled", "unconfirmed"])),
    endAndForget: object!(_0: StringEnum(&["unsupported", "ineligible", "staleReview", "exitUnconfirmed", "endedNotCleared"])),
);

const PRESENTATION: Shape = cases!(
    bytes: object!(_0: Check(valid_base64)), title: object!(_0: STR), bell: EMPTY,
    attention: object!(_0: STR), process: object!(_0: Check(|value| parse_process(value).is_ok())),
    control: object!(_0: BOOL),
);

fn valid_base64(value: &Value) -> bool {
    let Some(text) = value.as_str() else {
        return false;
    };
    let content = text.trim_end_matches('=');
    text.len().is_multiple_of(4)
        && text.len() - content.len() <= 2
        && content
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'/')
}

const CONFIGURATION: Shape = object!(id: UUID, name: STR, path: STR);
const LAUNCH: Shape = object!(
    workingDirectory: STR, home: STR, dataHome: Optional(&STR), configHome: Optional(&STR),
    stateHome: Optional(&STR), bridgeID: Optional(&UUID), reportedVersion: Optional(&STR),
    profile: Optional(&StringEnum(&["v1", "v2_1_4"])), databaseOverride: Optional(&STR),
);
const RESUME: Shape = object!(
    sessionID: HARNESS_ID, launch: LAUNCH, configuration: Optional(&CONFIGURATION), observedAt: DATE,
    evidence: StringEnum(&["lastPrompt", "managedResume", "explicitSelection"]),
);
const GROUP: Shape = cases!(repository: object!(commonDirectory: STR), directory: object!(path: STR), workspace: object!(_0: UUID));
const METADATA: Shape = object!(
    group: Optional(&GROUP), customName: Optional(&STR), pinned: BOOL,
    read: object!(readAttentionSequence: U64, unreadSince: Optional(&DATE), attentionNoticedAt: Optional(&DATE)),
);
const NATIVE_TAB: Shape = object!(
    sessionID: STR, title: STR, active: BOOL, busy: BOOL, attention: BOOL,
    unread: Optional(&StringEnum(&["activity", "error"])),
);
const NATIVE_TABS: Shape = object!(
    bridgeID: UUID, reportSequence: U64, controlsAvailable: BOOL,
    presentation: StringEnum(&["native", "preparing", "external"]),
    snapshot: object!(layoutGeneration: U64, enabled: BOOL, route: Check(valid_native_route),
        tabs: Array(&NATIVE_TAB), canCreate: BOOL, canReopen: BOOL, complete: BOOL),
);

fn valid_native_route(value: &Value) -> bool {
    match value.get("type").and_then(Value::as_str) {
        Some("home" | "other") => true,
        Some("session") => value.get("sessionID").is_some_and(Value::is_string),
        _ => false,
    }
}

pub(super) fn valid_session_extras(value: &Value) -> bool {
    object!(
        openCodeNativeTabs: Optional(&NATIVE_TABS), openCodeConfiguration: Optional(&CONFIGURATION),
        surface: Optional(&SURFACE), openCodeConversationTabs: Optional(&Array(&HARNESS_ID)),
        openCodeConversationSelected: Optional(&HARNESS_ID), recordID: Optional(&WRAPPED_UUID),
        metadata: Optional(&METADATA), openCodeResume: Optional(&RESUME),
        retentionReason: Optional(&StringEnum(&["naturalExit", "userEnded", "quit", "interrupted", "failedToStart"])),
        retentionWarning: Optional(&STR), harnessSessionID: Optional(&HARNESS_ID),
    ).accepts(value)
}

pub(super) fn valid_build_identity_extras(value: &Value) -> bool {
    const SHA256: Shape = Check(|value| {
        value.as_str().is_some_and(|key| {
            key.len() == 64
                && key
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        })
    });
    object!(sourceRevision: Optional(&STR), sourceDirty: Optional(&BOOL),
        hostBuild: Optional(&object!(key: SHA256, inputsSchema: I64)),
    )
    .accepts(value)
}

const HOST: Shape = object!(hostID: UUID, generation: UUID);
const TERMINAL: Shape = object!(host: HOST, terminalID: WRAPPED_UUID);
const ROUTE: Shape = object!(recordID: WRAPPED_UUID, current: TERMINAL, revision: U64);
const LIFECYCLE_ISSUE: Shape = StringEnum(&[
    "unsupported",
    "unavailable",
    "approvalRequired",
    "staleReview",
    "wrongOwner",
    "incompatibleSchema",
    "capacityExceeded",
    "sourceEndUnconfirmed",
    "targetOutcomeUnknown",
    "recoveryUnavailable",
    "invalidRuntime",
    "storageUnavailable",
    "cleanupIncomplete",
]);
const RECREATE: Shape = object!(
    recordID: WRAPPED_UUID, metadata: METADATA, sourceRevision: U64,
    restoration: cases!(
        shell: object!(directory: STR), openCode: object!(_0: RESUME),
        openCodeConversation: object!(_0: object!(launch: LAUNCH, configuration: Optional(&CONFIGURATION),
            tabs: Array(&HARNESS_ID), selected: Optional(&HARNESS_ID))),
        freshHarness: object!(_0: Check(|value| value.as_str().and_then(crate::ssh_wire::HarnessKind::parse).is_some()),
            directory: STR, configuration: Optional(&CONFIGURATION)),
    ),
);
const STOP_IDENTITY: Shape = object!(
    recordID: WRAPPED_UUID, allocationID: UUID, operationID: UUID, terminal: TERMINAL, surface: SURFACE,
    purpose: StringEnum(&["replacementRelease", "provisionalDiscard", "userEnd", "upgrade", "maintenance"]),
    ticket: object!(hostGeneration: UUID, serviceGeneration: UUID, leaseID: UUID,
        launch: object!(terminalID: UUID, bridgeID: UUID)),
);
const STOP: Shape = object!(identity: STOP_IDENTITY, actionAdmissionClosed: BOOL, ownedWorkQuiesced: BOOL, callbacksFenced: BOOL);
const SOURCE_END: Shape = object!(
    operationID: UUID, source: TERMINAL, context: RECREATE, conversationStop: Optional(&STOP), sourceSurface: Optional(&SURFACE),
);
const UPGRADE_STATUS: Shape = object!(
    id: UUID, source: TERMINAL, target: Optional(&TERMINAL), issue: Optional(&LIFECYCLE_ISSUE),
    phase: StringEnum(&["prepared", "endingSource", "sourceEnded", "authorizedRecovery", "importingTarget", "startingTarget", "committed", "failed", "cancelled"]),
);
const CLEANUP: Shape =
    cases!(unconfirmed: EMPTY, confirmed: EMPTY, failed: object!(_0: LIFECYCLE_ISSUE));
const MAINTENANCE_STATUS: Shape = object!(
    identity: object!(reviewID: UUID, effectID: UUID, recordID: WRAPPED_UUID, terminal: TERMINAL),
    admission: StringEnum(&["notAdmitted", "admitted", "revokedBeforeAdmission"]),
    pty: StringEnum(&["unconfirmed", "ended"]), cleanup: CLEANUP, issues: Array(&LIFECYCLE_ISSUE),
    evidenceRevision: U64, conversation: Optional(&object!(stop: STOP, cleanup: CLEANUP, issues: Array(&LIFECYCLE_ISSUE))),
);

const WORKTREE: Shape = object!(path: STR, branch: Optional(&STR), commit: Optional(&STR), isBare: BOOL,
    isDetached: BOOL, isLocked: BOOL, isPrunable: BOOL);
const REPOSITORY: Shape = object!(
    worktreeRoot: STR, commonDirectory: STR, gitDirectory: STR, observedAt: DATE,
    head: Optional(&cases!(branch: object!(_0: STR), detached: object!(_0: STR))),
    changes: Array(&object!(path: STR, originalPath: Optional(&STR), indexStatus: STR, worktreeStatus: STR,
        staged: BOOL, unstaged: BOOL, untracked: BOOL, conflicted: BOOL)),
);
const REPOSITORY_PROBLEM: Shape = cases!(
    unsupported: EMPTY, notRepository: EMPTY, unsupportedPath: EMPTY, changed: EMPTY,
    cancelled: EMPTY, busy: EMPTY, timedOut: EMPTY, tooLarge: EMPTY, invalidRequest: EMPTY,
    gitFailed: object!(exitCode: I32), partialCreation: object!(destination: STR, reason: STR),
);

const TOOL_DETAIL: Shape = object!(
    input: STR, error: Optional(&STR), locallyLimited: BOOL, providerCompleteness: cases!(unknown: EMPTY),
    content: Array(&cases!(text: object!(_0: STR), file: object!(uri: STR, mime: STR, name: Optional(&STR)))),
    files: Optional(&Array(&object!(path: STR, additions: I64, deletions: I64, lines: Array(&object!(
        kind: StringEnum(&["added", "removed", "context", "header"]), text: STR,
    ))))),
);
const CONVERSATION_UPDATE: Shape = cases!(
    snapshot: object!(sequence: U64, _1: CONVERSATION_STATE),
    entries: object!(sequence: U64, upserts: Array(&ENTRY), removed: Array(&STR),
        messages: Array(&MESSAGE), replyFooters: Array(&FOOTER)),
    textDelta: object!(sequence: U64, entryID: STR, delta: STR),
    bottom: object!(sequence: U64, _1: BOTTOM),
);
const CONVERSATION_STATE: Shape = object!(
    sessionID: Optional(&HARNESS_ID), entries: Array(&ENTRY), messages: Array(&MESSAGE), replyFooters: Array(&FOOTER),
    location: Optional(&object!(owner: cases!(home: EMPTY, session: object!(_0: HARNESS_ID)), directory: STR)),
    hasOlder: BOOL, revertedAt: Optional(&STR), bottom: BOTTOM, gap: BOOL, parent: Optional(&HARNESS_ID),
    options: object!(agents: Array(&object!(name: STR, colour: Optional(&U32))),
        models: Array(&object!(providerID: STR, providerName: STR, id: STR, name: STR, variants: Array(&STR))),
        commands: Array(&object!(name: STR, description: Optional(&STR)))),
    currentTurn: Optional(&object!(line: TURN_LINE, startedAt: Optional(&DATE))), pendingCompactionID: Optional(&STR),
    selectionGeneration: U64, genericOmissionBlocksCopy: BOOL,
    syncReasons: Array(&StringEnum(&["recovering", "readFailed", "locallyOmitted", "ephemeralTextUnavailable"])),
);
const TURN_LINE: Shape = object!(agent: Optional(&STR), providerID: Optional(&STR), modelID: Optional(&STR),
    variant: Optional(&STR), tokensPerSecond: Optional(&DATE));
const FOOTER: Shape = object!(boundaryMessageID: STR, lastEntryID: STR, nextMessageID: Optional(&STR),
    finished: DATE, line: TURN_LINE, duration: Optional(&DATE), interrupted: BOOL);
const MESSAGE: Shape = object!(
    id: STR, created: DATE, assistantCompleted: Optional(&DATE), assistantStreamed: Optional(&DATE),
    kind: StringEnum(&["agentSwitched", "modelSwitched", "locationSwitched", "user", "synthetic", "system", "skill", "shell", "assistant", "compaction", "idle", "unknown"]),
    compaction: Optional(&cases!(running: object!(summary: STR), completed: object!(summary: STR, native: BOOL),
        failed: object!(error: STR), cancelled: EMPTY)),
    generatedTokens: Optional(&I64), compactionTokens: Optional(&object!(input: I64, output: I64)),
);
const ENTRY_STATE: Shape = StringEnum(&["streaming", "running", "completed", "failed", "denied"]);
const ENTRY: Shape = object!(
    id: STR, messageID: STR, created: Optional(&DATE), reasoningCompleted: Optional(&DATE),
    kind: cases!(user: object!(text: STR, canRevert: BOOL), text: object!(_0: STR), reasoning: object!(_0: STR), unknown: EMPTY,
        tool: object!(_0: object!(toolID: STR, name: STR, summary: STR, state: ENTRY_STATE, display: StringEnum(&[
            "shell", "glob", "read", "grep", "webfetch", "websearch", "write", "edit", "subagent", "execute", "patch", "todowrite", "question", "skill", "generic",
        ]))),
        subagent: object!(_0: object!(toolID: STR, sessionID: Optional(&HARNESS_ID), agent: Optional(&STR),
            description: Optional(&STR), model: Optional(&STR), continued: BOOL, background: BOOL, state: ENTRY_STATE)),
        completion: object!(_0: object!(source: StringEnum(&["subagent", "shell"]), agent: Optional(&STR),
            state: cases!(completed: EMPTY, failed: EMPTY, cancelled: EMPTY, other: object!(_0: STR)),
            description: STR, childSessionID: Optional(&HARNESS_ID))),
        notice: object!(_0: object!(text: STR, retry: Optional(&object!(attempt: I64, at: DATE)),
            resetAt: Optional(&DATE), instructionPaths: Optional(&Array(&STR)),
            kind: StringEnum(&["error", "retry", "compaction", "freeLimit", "info", "agentSwitched", "modelSwitched", "moved"]))),
    ),
);
const BOTTOM: Shape = object!(
    agent: STR, agentColor: Optional(&U32), model: STR, provider: STR, variant: Optional(&STR), running: BOOL,
    backgroundHint: BOOL, subagents: Array(&object!(id: HARNESS_ID, title: STR, running: BOOL)), shells: I64,
    contextTokens: Optional(&I64), contextPercent: Optional(&I64), cost: Optional(&DATE), location: STR,
    queued: Array(&object!(id: STR, text: STR)), permission: Optional(&object!(id: STR, sessionID: HARNESS_ID,
        title: STR, body: STR, allowAlways: BOOL, toolID: Optional(&STR))), form: Optional(&FORM),
);
const FORM: Shape = object!(
    id: STR, owner: cases!(session: object!(_0: HARNESS_ID), global: EMPTY, unknown: object!(_0: STR)), title: STR,
    presentation: cases!(supported: object!(_0: Array(&FORM_FIELD)), unsupported: object!(reason: STR)),
);
const FORM_FIELD: Shape = object!(
    key: STR, title: Optional(&STR), description: Optional(&STR), required: BOOL,
    type: StringEnum(&["string", "boolean", "multiselect"]),
    options: Optional(&Array(&object!(value: STR, label: STR, description: Optional(&STR)))),
    defaultValue: Optional(&cases!(text: object!(_0: STR), choices: object!(_0: Array(&STR)), bool: object!(_0: BOOL))),
);
