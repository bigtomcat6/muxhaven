use std::fmt;

use serde::Serialize;
use serde::ser::{SerializeTuple, Serializer};
use serde_json::{Map, Number, Value};

use crate::display::display_text;
use crate::ssh_wire::HarnessKind;
use crate::uuid::{Uuid, WrappedString, WrappedUuid};

mod reply_shape;

/// Host request bound (the Host server admits up to 1 MiB per request body).
pub const MAX_REQUEST_BODY_BYTES: usize = 1_048_576;
pub const MAX_RESPONSE_BODY_BYTES: usize = 67_108_864;

/// Host wire request; exactly the `hello`, `list` and `preview` operations.
#[derive(Clone, Debug)]
pub struct Request {
    pub id: Uuid,
    pub generation: Option<Uuid>,
    pub issued_at: f64,
    pub operation: Operation,
}

#[derive(Clone, Debug)]
pub enum Operation {
    Hello,
    List,
    Preview { session: WrappedUuid, lines: i64 },
}

/// Host response values the helper needs. `Other` is a structurally valid
/// response for another operation: it is not an observation reply and must
/// become a protocol violation when correlated to this helper's request.
#[derive(Clone, Debug)]
pub enum Body {
    Hello(Hello),
    Sessions { sessions: Vec<HostSession> },
    Preview(Vec<String>),
    Failure,
    Other,
}

#[derive(Clone, Debug)]
pub struct Hello {
    pub version: i64,
    pub host_id: Uuid,
    pub generation: Uuid,
    pub build_identity: Option<BuildIdentity>,
}

#[derive(Clone, Debug)]
pub struct BuildIdentity {
    pub version: String,
    pub build: String,
    pub status_revision: i64,
}

#[derive(Clone, Debug)]
pub struct HostSession {
    pub id: WrappedUuid,
    pub title: String,
    pub working_directory: String,
    pub harness: HarnessKind,
    pub process: ProcessState,
    pub activity: Option<Activity>,
    pub metadata_custom_name: Option<String>,
    pub metadata_pinned: bool,
    pub recovery_harness: Option<HarnessKind>,
    pub created_at: Number,
    pub last_activity_at: Number,
    pub attention: Option<Attention>,
}

/// Typed `TerminalProcessState`; unknown fields inside a case are dropped.
#[derive(Clone, Debug)]
pub enum ProcessState {
    Starting,
    Running,
    Interrupted,
    Terminating,
    Exited { code: Option<i32> },
    FailedToStart { reason: String },
    Unavailable,
}

impl ProcessState {
    pub fn is_live(&self) -> bool {
        matches!(self, Self::Starting | Self::Running | Self::Terminating)
    }

    pub fn to_value(&self) -> Value {
        match self {
            Self::Starting => process_case("starting", Map::new()),
            Self::Running => process_case("running", Map::new()),
            Self::Interrupted => process_case("interrupted", Map::new()),
            Self::Terminating => process_case("terminating", Map::new()),
            Self::Unavailable => process_case("unavailable", Map::new()),
            Self::Exited { code } => {
                let mut payload = Map::new();
                if let Some(code) = code {
                    payload.insert("code".into(), Value::from(*code));
                }
                process_case("exited", payload)
            }
            Self::FailedToStart { reason } => {
                let mut payload = Map::new();
                payload.insert("reason".into(), Value::from(reason.clone()));
                process_case("failedToStart", payload)
            }
        }
    }
}

fn process_case(name: &str, payload: Map<String, Value>) -> Value {
    Value::Object(single(name, Value::Object(payload)))
}

/// Typed `HarnessActivity`; nested status, evidence and durations are rebuilt
/// from admitted fields so private or unknown Host members cannot pass through.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Activity {
    pub harness: HarnessKind,
    pub capabilities: u16,
    pub status: Status,
    pub ended: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    pub agent: AgentStatus,
    pub monitoring: MonitoringState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bound_session: Option<WrappedString>,
    pub is_stale: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attention: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub since: Option<Number>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_turn_duration: Option<DurationRepr>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_turn_result: Option<TurnResult>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub evidence: Option<Evidence>,
    pub attention_sequence: u64,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TurnResult {
    pub status: AgentStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session: Option<WrappedString>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outcome: Option<String>,
    pub finished_at: Number,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration: Option<DurationRepr>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Evidence {
    pub source: EvidenceSource,
    pub event: String,
    pub observed_at: Number,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_session: Option<WrappedString>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub root_session: Option<WrappedString>,
    pub pending_requests: i64,
    pub background_tasks: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ignored_reason: Option<EvidenceReason>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permission_tool: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub transport: Option<String>,
}

/// Swift `Duration` encodes as `[seconds, attoseconds]`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DurationRepr {
    pub seconds: i64,
    pub attoseconds: i64,
}

impl Serialize for DurationRepr {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut tuple = serializer.serialize_tuple(2)?;
        tuple.serialize_element(&self.seconds)?;
        tuple.serialize_element(&self.attoseconds)?;
        tuple.end()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub enum AgentStatus {
    #[serde(rename = "idle")]
    Idle,
    #[serde(rename = "working")]
    Working,
    #[serde(rename = "retrying")]
    Retrying,
    #[serde(rename = "waitingForInput")]
    WaitingForInput,
    #[serde(rename = "completed")]
    Completed,
    #[serde(rename = "failed")]
    Failed,
    #[serde(rename = "cancelled")]
    Cancelled,
    #[serde(rename = "disconnected")]
    Disconnected,
}

impl AgentStatus {
    fn parse(value: &str) -> Option<Self> {
        Some(match value {
            "idle" => Self::Idle,
            "working" => Self::Working,
            "retrying" => Self::Retrying,
            "waitingForInput" => Self::WaitingForInput,
            "completed" => Self::Completed,
            "failed" => Self::Failed,
            "cancelled" => Self::Cancelled,
            "disconnected" => Self::Disconnected,
            _ => return None,
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub enum MonitoringState {
    #[serde(rename = "unavailable")]
    Unavailable,
    #[serde(rename = "pushOnly")]
    PushOnly,
    #[serde(rename = "live")]
    Live,
    #[serde(rename = "lost")]
    Lost,
}

impl MonitoringState {
    fn parse(value: &str) -> Option<Self> {
        Some(match value {
            "unavailable" => Self::Unavailable,
            "pushOnly" => Self::PushOnly,
            "live" => Self::Live,
            "lost" => Self::Lost,
            _ => return None,
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub enum EvidenceSource {
    #[serde(rename = "openCodeSSE")]
    OpenCodeSse,
    #[serde(rename = "openCodeTUI")]
    OpenCodeTui,
    #[serde(rename = "claudeHook")]
    ClaudeHook,
    #[serde(rename = "codexNotify")]
    CodexNotify,
    #[serde(rename = "shell")]
    Shell,
}

impl EvidenceSource {
    fn parse(value: &str) -> Option<Self> {
        Some(match value {
            "openCodeSSE" => Self::OpenCodeSse,
            "openCodeTUI" => Self::OpenCodeTui,
            "claudeHook" => Self::ClaudeHook,
            "codexNotify" => Self::CodexNotify,
            "shell" => Self::Shell,
            _ => return None,
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub enum EvidenceReason {
    #[serde(rename = "wrongLaunch")]
    WrongLaunch,
    #[serde(rename = "staleSequence")]
    StaleSequence,
    #[serde(rename = "staleSelection")]
    StaleSelection,
    #[serde(rename = "invalidSnapshot")]
    InvalidSnapshot,
    #[serde(rename = "monitoringGap")]
    MonitoringGap,
    #[serde(rename = "snapshotIncomplete")]
    SnapshotIncomplete,
    #[serde(rename = "unsupportedSchema")]
    UnsupportedSchema,
    #[serde(rename = "awaitingPrompt")]
    AwaitingPrompt,
    #[serde(rename = "bridgeUnavailable")]
    BridgeUnavailable,
}

impl EvidenceReason {
    fn parse(value: &str) -> Option<Self> {
        Some(match value {
            "wrongLaunch" => Self::WrongLaunch,
            "staleSequence" => Self::StaleSequence,
            "staleSelection" => Self::StaleSelection,
            "invalidSnapshot" => Self::InvalidSnapshot,
            "monitoringGap" => Self::MonitoringGap,
            "snapshotIncomplete" => Self::SnapshotIncomplete,
            "unsupportedSchema" => Self::UnsupportedSchema,
            "awaitingPrompt" => Self::AwaitingPrompt,
            "bridgeUnavailable" => Self::BridgeUnavailable,
            _ => return None,
        })
    }
}

#[derive(Clone, Debug)]
pub struct Attention {
    pub since: Number,
    pub confirmed: bool,
}

#[derive(Clone, Debug)]
pub struct Response {
    pub id: Uuid,
    pub generation: Uuid,
    pub body: Body,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WireError {
    MalformedRequest(String),
    MalformedResponse(String),
    MalformedFrame,
    MessageTooLarge(usize),
}

impl fmt::Display for WireError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MalformedRequest(reason) => write!(formatter, "malformed request: {reason}"),
            Self::MalformedResponse(reason) => write!(formatter, "malformed response: {reason}"),
            Self::MalformedFrame => formatter.write_str("malformed frame"),
            Self::MessageTooLarge(count) => write!(formatter, "message too large: {count}"),
        }
    }
}

impl std::error::Error for WireError {}

impl Request {
    pub fn build(id: Uuid, generation: Option<Uuid>, issued_at: f64, operation: Operation) -> Self {
        Self {
            id,
            generation,
            issued_at,
            operation,
        }
    }

    pub fn encode(&self) -> Result<Vec<u8>, WireError> {
        let body = encode_request(self)?;
        if body.is_empty() || body.len() > MAX_REQUEST_BODY_BYTES {
            return Err(WireError::MessageTooLarge(body.len()));
        }
        Ok(encode_frame(&body))
    }
}

fn encode_request(request: &Request) -> Result<Vec<u8>, WireError> {
    let mut root = Map::new();
    root.insert("id".into(), Value::from(request.id.to_text()));
    if let Some(generation) = &request.generation {
        root.insert("generation".into(), Value::from(generation.to_text()));
    }
    root.insert(
        "issuedAt".into(),
        Value::Number(
            Number::from_f64(request.issued_at)
                .ok_or_else(|| WireError::MalformedRequest("issuedAt".into()))?,
        ),
    );
    root.insert("operation".into(), encode_operation(&request.operation));
    let value = Value::Object(root);
    serde_json::to_vec(&value).map_err(|error| WireError::MalformedRequest(error.to_string()))
}

fn encode_operation(operation: &Operation) -> Value {
    match operation {
        Operation::Hello => Value::Object(single(
            "hello",
            Value::Object(single("_0", Value::from(1i64))),
        )),
        Operation::List => Value::Object(single("list", Value::Object(Map::new()))),
        Operation::Preview { session, lines } => {
            let mut payload = Map::new();
            payload.insert(
                "_0".into(),
                Value::Object(single("rawValue", Value::from(session.0.to_text()))),
            );
            payload.insert("_1".into(), Value::from(*lines));
            Value::Object(single("preview", Value::Object(payload)))
        }
    }
}

fn single(key: &str, value: Value) -> Map<String, Value> {
    let mut map = Map::new();
    map.insert(key.into(), value);
    map
}

fn encode_frame(body: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(body.len() + 4);
    frame.extend_from_slice(&(body.len() as u32).to_be_bytes());
    frame.extend_from_slice(body);
    frame
}

#[cfg(test)]
pub fn body_length(header: &[u8]) -> Result<usize, WireError> {
    if header.len() != 4 {
        return Err(WireError::MalformedFrame);
    }
    let length = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
    if length == 0 || length > MAX_REQUEST_BODY_BYTES {
        return Err(WireError::MalformedFrame);
    }
    Ok(length)
}

pub fn response_body_length(header: &[u8]) -> Result<usize, WireError> {
    if header.len() != 4 {
        return Err(WireError::MalformedFrame);
    }
    let length = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
    if length == 0 || length > MAX_RESPONSE_BODY_BYTES {
        return Err(WireError::MalformedFrame);
    }
    Ok(length)
}

/// Decode an envelope-shaped Host response from raw JSON. Any missing, mistyped
/// or unknown shape is a decode failure; a structurally valid body of another
/// known variant is `Other` and becomes a protocol violation at correlation.
pub fn decode_response(raw: &[u8]) -> Result<Response, WireError> {
    let value: Value = serde_json::from_slice(raw)
        .map_err(|error| WireError::MalformedResponse(error.to_string()))?;
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("root".into()))?;
    let id = parse_id(object.get("id"), "id")?;
    let generation = parse_id(object.get("generation"), "generation")?;
    if let Some(sequence) = object.get("sequence")
        && !sequence.is_null()
        && sequence.as_u64().is_none()
    {
        return Err(WireError::MalformedResponse("sequence".into()));
    }
    let body_value = object
        .get("body")
        .ok_or_else(|| WireError::MalformedResponse("body".into()))?;
    let body_object = body_value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("body".into()))?;
    if body_object.len() != 1 {
        return Err(WireError::MalformedResponse("body".into()));
    }
    let (name, payload) = body_object.iter().next().expect("one body key");
    let body = match name.as_str() {
        "hello" => Body::Hello(parse_hello(payload)?),
        "sessions" => {
            let sessions = parse_sessions(payload)?;
            required_bool(payload, "_1")?;
            Body::Sessions { sessions }
        }
        "preview" => Body::Preview(parse_preview(payload)?),
        "failure" => {
            parse_failure(payload)?;
            Body::Failure
        }
        other if reply_shape::valid_other(other, payload) => Body::Other,
        _ => {
            return Err(WireError::MalformedResponse(format!(
                "body.{}",
                display_text(name, 64)
            )));
        }
    };
    Ok(Response {
        id,
        generation,
        body,
    })
}

fn parse_failure(payload: &Value) -> Result<(), WireError> {
    if !reply_shape::valid_failure(payload) {
        return Err(WireError::MalformedResponse("failure._0".into()));
    }
    Ok(())
}

fn parse_id(value: Option<&Value>, field: &str) -> Result<Uuid, WireError> {
    let text = value
        .and_then(Value::as_str)
        .ok_or_else(|| WireError::MalformedResponse(field.into()))?;
    Uuid::parse(text).ok_or_else(|| WireError::MalformedResponse(field.into()))
}

fn required_bool(value: &Value, key: &str) -> Result<bool, WireError> {
    value
        .get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| WireError::MalformedResponse(key.into()))
}

fn parse_hello(value: &Value) -> Result<Hello, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("hello".into()))?;
    let object = object
        .get("_0")
        .and_then(Value::as_object)
        .ok_or_else(|| WireError::MalformedResponse("hello._0".into()))?;
    let version = required_i64(object, "version")?;
    let host_id = parse_id(object.get("hostID"), "hostID")?;
    let generation = parse_id(object.get("generation"), "generation")?;
    for key in [
        "discoveryRevision",
        "openCodeTabAttentionRevision",
        "openCodeNativeTabsRevision",
        "openCodeLaunchRevision",
        "repositoryRevision",
        "worktreeRevision",
        "openCodeSharedServiceRevision",
        "openCodeConversationRevision",
        "hostLifecycleRevision",
        "recordTransferRevision",
        "maintenanceRevision",
        "surfaceLifecycleRevision",
        "endAndForgetRevision",
    ] {
        if let Some(value) = object.get(key)
            && !value.is_null()
            && !value.is_i64()
        {
            return Err(WireError::MalformedResponse(key.into()));
        }
    }
    let build_identity = match object.get("buildIdentity") {
        None | Some(Value::Null) => None,
        Some(value) => Some(parse_build_identity(value)?),
    };
    Ok(Hello {
        version,
        host_id,
        generation,
        build_identity,
    })
}

fn parse_build_identity(value: &Value) -> Result<BuildIdentity, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("buildIdentity".into()))?;
    if !reply_shape::valid_build_identity_extras(value) {
        return Err(WireError::MalformedResponse("buildIdentity".into()));
    }
    Ok(BuildIdentity {
        version: required_string(object, "version")?,
        build: required_string(object, "build")?,
        status_revision: required_i64(object, "statusRevision")?,
    })
}

fn parse_sessions(value: &Value) -> Result<Vec<HostSession>, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("sessions".into()))?;
    let array = object
        .get("_0")
        .and_then(Value::as_array)
        .ok_or_else(|| WireError::MalformedResponse("_0".into()))?;
    array
        .iter()
        .map(parse_host_session)
        .collect::<Result<Vec<_>, _>>()
}

fn parse_preview(value: &Value) -> Result<Vec<String>, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("preview".into()))?;
    let array = object
        .get("_0")
        .and_then(Value::as_array)
        .ok_or_else(|| WireError::MalformedResponse("_0".into()))?;
    array
        .iter()
        .map(|value| {
            value
                .as_str()
                .map(String::from)
                .ok_or_else(|| WireError::MalformedResponse("line".into()))
        })
        .collect()
}

fn parse_host_session(value: &Value) -> Result<HostSession, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("session".into()))?;
    if !reply_shape::valid_session_extras(value) {
        return Err(WireError::MalformedResponse("session".into()));
    }
    let id = required_wrapped_uuid(object.get("id"), "id")?;
    let title = required_string(object, "title")?;
    let working_directory = required_string(object, "workingDirectory")?;
    let harness = HarnessKind::parse(&required_string(object, "harness")?)
        .ok_or_else(|| WireError::MalformedResponse("harness".into()))?;
    let process = parse_process(
        object
            .get("process")
            .ok_or_else(|| WireError::MalformedResponse("process".into()))?,
    )?;
    let activity = parse_activity(object.get("activity"))?;
    let metadata = object.get("metadata");
    let (custom_name, pinned) = parse_metadata(metadata)?;
    let recovery_harness = parse_optional_harness(object.get("recoveryHarness"))?;
    let created_at = required_number(object, "createdAt")?;
    let last_activity_at = required_number(object, "lastActivityAt")?;
    let attention = parse_attention(object.get("openCodeAttention"))?;
    Ok(HostSession {
        id,
        title,
        working_directory,
        harness,
        process,
        activity,
        metadata_custom_name: custom_name,
        metadata_pinned: pinned,
        recovery_harness,
        created_at,
        last_activity_at,
        attention,
    })
}

fn parse_process(value: &Value) -> Result<ProcessState, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("process".into()))?;
    if object.len() != 1 {
        return Err(WireError::MalformedResponse("process".into()));
    }
    let (name, payload) = object.iter().next().expect("one process variant");
    let payload = payload
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("process".into()))?;
    Ok(match name.as_str() {
        "starting" => ProcessState::Starting,
        "running" => ProcessState::Running,
        "interrupted" => ProcessState::Interrupted,
        "terminating" => ProcessState::Terminating,
        "unavailable" => ProcessState::Unavailable,
        "exited" => {
            let code = match payload.get("code") {
                None | Some(Value::Null) => None,
                Some(value) => {
                    let code = value
                        .as_i64()
                        .filter(|code| (i64::from(i32::MIN)..=i64::from(i32::MAX)).contains(code))
                        .ok_or_else(|| WireError::MalformedResponse("code".into()))?;
                    Some(code as i32)
                }
            };
            ProcessState::Exited { code }
        }
        "failedToStart" => ProcessState::FailedToStart {
            reason: required_string(payload, "reason")?,
        },
        _ => return Err(WireError::MalformedResponse("process".into())),
    })
}

fn parse_activity(value: Option<&Value>) -> Result<Option<Activity>, WireError> {
    let Some(value) = value else { return Ok(None) };
    if value.is_null() {
        return Ok(None);
    }
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("activity".into()))?;
    let harness = HarnessKind::parse(&required_string(object, "harness")?)
        .ok_or_else(|| WireError::MalformedResponse("activity.harness".into()))?;
    let capabilities = object
        .get("capabilities")
        .and_then(Value::as_u64)
        .filter(|capabilities| *capabilities <= u64::from(u16::MAX))
        .ok_or_else(|| WireError::MalformedResponse("capabilities".into()))?
        as u16;
    let status = parse_status(
        object
            .get("status")
            .ok_or_else(|| WireError::MalformedResponse("status".into()))?,
    )?;
    let ended = object
        .get("ended")
        .and_then(Value::as_bool)
        .ok_or_else(|| WireError::MalformedResponse("activity.ended".into()))?;
    Ok(Some(Activity {
        harness,
        capabilities,
        status,
        ended,
    }))
}

fn parse_status(value: &Value) -> Result<Status, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("status".into()))?;
    let agent = AgentStatus::parse(&required_string(object, "agent")?)
        .ok_or_else(|| WireError::MalformedResponse("status.agent".into()))?;
    let monitoring = MonitoringState::parse(&required_string(object, "monitoring")?)
        .ok_or_else(|| WireError::MalformedResponse("status.monitoring".into()))?;
    let bound_session = optional_wrapped_string(object.get("boundSession"))?;
    let is_stale = object
        .get("isStale")
        .and_then(Value::as_bool)
        .ok_or_else(|| WireError::MalformedResponse("status.isStale".into()))?;
    let attention = optional_string(object.get("attention"))?;
    let since = optional_number(object.get("since"))?;
    let last_turn_duration = optional_duration(object.get("lastTurnDuration"))?;
    let last_turn_result = match object.get("lastTurnResult") {
        None | Some(Value::Null) => None,
        Some(value) => Some(parse_turn_result(value)?),
    };
    let evidence = match object.get("evidence") {
        None | Some(Value::Null) => None,
        Some(value) => Some(parse_evidence(value)?),
    };
    let attention_sequence = object
        .get("attentionSequence")
        .and_then(Value::as_u64)
        .ok_or_else(|| WireError::MalformedResponse("status.attentionSequence".into()))?;
    Ok(Status {
        agent,
        monitoring,
        bound_session,
        is_stale,
        attention,
        since,
        last_turn_duration,
        last_turn_result,
        evidence,
        attention_sequence,
    })
}

fn parse_turn_result(value: &Value) -> Result<TurnResult, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("lastTurnResult".into()))?;
    Ok(TurnResult {
        status: AgentStatus::parse(&required_string(object, "status")?)
            .ok_or_else(|| WireError::MalformedResponse("lastTurnResult.status".into()))?,
        session: optional_wrapped_string(object.get("session"))?,
        outcome: optional_string(object.get("outcome"))?,
        finished_at: required_number(object, "finishedAt")?,
        duration: optional_duration(object.get("duration"))?,
    })
}

fn parse_evidence(value: &Value) -> Result<Evidence, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("evidence".into()))?;
    Ok(Evidence {
        source: EvidenceSource::parse(&required_string(object, "source")?)
            .ok_or_else(|| WireError::MalformedResponse("evidence.source".into()))?,
        event: required_string(object, "event")?,
        observed_at: required_number(object, "observedAt")?,
        selected_session: optional_wrapped_string(object.get("selectedSession"))?,
        root_session: optional_wrapped_string(object.get("rootSession"))?,
        pending_requests: required_i64(object, "pendingRequests")?,
        background_tasks: required_i64(object, "backgroundTasks")?,
        ignored_reason: match object.get("ignoredReason") {
            None | Some(Value::Null) => None,
            Some(value) => Some(
                EvidenceReason::parse(
                    value
                        .as_str()
                        .ok_or_else(|| WireError::MalformedResponse("ignoredReason".into()))?,
                )
                .ok_or_else(|| WireError::MalformedResponse("ignoredReason".into()))?,
            ),
        },
        permission_tool: optional_string(object.get("permissionTool"))?,
        transport: optional_string(object.get("transport"))?,
    })
}

fn optional_string(value: Option<&Value>) -> Result<Option<String>, WireError> {
    match value {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_str()
            .map(|value| Some(String::from(value)))
            .ok_or_else(|| WireError::MalformedResponse("string".into())),
    }
}

fn optional_number(value: Option<&Value>) -> Result<Option<Number>, WireError> {
    match value {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_number()
            .cloned()
            .map(Some)
            .ok_or_else(|| WireError::MalformedResponse("number".into())),
    }
}

fn optional_duration(value: Option<&Value>) -> Result<Option<DurationRepr>, WireError> {
    match value {
        None | Some(Value::Null) => Ok(None),
        Some(value) => {
            let array = value
                .as_array()
                .filter(|array| array.len() == 2)
                .ok_or_else(|| WireError::MalformedResponse("duration".into()))?;
            let seconds = array[0]
                .as_i64()
                .ok_or_else(|| WireError::MalformedResponse("duration.seconds".into()))?;
            let attoseconds = array[1]
                .as_i64()
                .ok_or_else(|| WireError::MalformedResponse("duration.attoseconds".into()))?;
            Ok(Some(DurationRepr {
                seconds,
                attoseconds,
            }))
        }
    }
}

fn optional_wrapped_string(value: Option<&Value>) -> Result<Option<WrappedString>, WireError> {
    match value {
        None | Some(Value::Null) => Ok(None),
        Some(value) => Ok(Some(WrappedString {
            raw_value: parse_wrapped_string(Some(value), "rawValue")?,
        })),
    }
}

fn parse_metadata(value: Option<&Value>) -> Result<(Option<String>, bool), WireError> {
    let Some(value) = value else {
        return Ok((None, false));
    };
    if value.is_null() {
        return Ok((None, false));
    }
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("metadata".into()))?;
    let custom_name = match object.get("customName") {
        None | Some(Value::Null) => None,
        Some(value) => Some(
            value
                .as_str()
                .ok_or_else(|| WireError::MalformedResponse("customName".into()))?
                .to_string(),
        ),
    };
    let pinned = match object.get("pinned") {
        None | Some(Value::Null) => false,
        Some(value) => value
            .as_bool()
            .ok_or_else(|| WireError::MalformedResponse("pinned".into()))?,
    };
    Ok((custom_name, pinned))
}

fn parse_optional_harness(value: Option<&Value>) -> Result<Option<HarnessKind>, WireError> {
    let Some(value) = value else { return Ok(None) };
    if value.is_null() {
        return Ok(None);
    }
    let name = value
        .as_str()
        .ok_or_else(|| WireError::MalformedResponse("recoveryHarness".into()))?;
    HarnessKind::parse(name)
        .map(Some)
        .ok_or_else(|| WireError::MalformedResponse("recoveryHarness".into()))
}

/// `openCodeAttention` keeps the oldest target by (firstObservedAt, admissionOrder)
/// and only confirms a complete, navigable set. The original number representation
/// is retained so the SSH reply reproduces the Host's value.
fn parse_attention(value: Option<&Value>) -> Result<Option<Attention>, WireError> {
    let Some(value) = value else { return Ok(None) };
    if value.is_null() {
        return Ok(None);
    }
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedResponse("openCodeAttention".into()))?;
    let bridge_id = object
        .get("bridgeID")
        .and_then(Value::as_str)
        .ok_or_else(|| WireError::MalformedResponse("bridgeID".into()))?;
    Uuid::parse(bridge_id).ok_or_else(|| WireError::MalformedResponse("bridgeID".into()))?;
    object
        .get("scopeGeneration")
        .and_then(Value::as_u64)
        .ok_or_else(|| WireError::MalformedResponse("scopeGeneration".into()))?;
    let complete = object
        .get("complete")
        .and_then(Value::as_bool)
        .ok_or_else(|| WireError::MalformedResponse("complete".into()))?;
    let navigation_available = object
        .get("navigationAvailable")
        .and_then(Value::as_bool)
        .ok_or_else(|| WireError::MalformedResponse("navigationAvailable".into()))?;
    let targets = object
        .get("targets")
        .and_then(Value::as_array)
        .ok_or_else(|| WireError::MalformedResponse("targets".into()))?;
    let mut oldest: Option<(Number, f64, u64)> = None;
    for target in targets {
        let target = target
            .as_object()
            .ok_or_else(|| WireError::MalformedResponse("target".into()))?;
        let since = target
            .get("firstObservedAt")
            .and_then(Value::as_f64)
            .ok_or_else(|| WireError::MalformedResponse("firstObservedAt".into()))?;
        let since_number = target
            .get("firstObservedAt")
            .and_then(Value::as_number)
            .cloned()
            .ok_or_else(|| WireError::MalformedResponse("firstObservedAt".into()))?;
        let admission_order = target
            .get("admissionOrder")
            .and_then(Value::as_u64)
            .ok_or_else(|| WireError::MalformedResponse("admissionOrder".into()))?;
        parse_wrapped_string(target.get("rootSessionID"), "rootSessionID")?;
        let key = target
            .get("key")
            .and_then(Value::as_object)
            .ok_or_else(|| WireError::MalformedResponse("key".into()))?;
        let key_bridge = key
            .get("bridgeID")
            .and_then(Value::as_str)
            .ok_or_else(|| WireError::MalformedResponse("key.bridgeID".into()))?;
        Uuid::parse(key_bridge)
            .ok_or_else(|| WireError::MalformedResponse("key.bridgeID".into()))?;
        let kind = key
            .get("kind")
            .and_then(Value::as_str)
            .ok_or_else(|| WireError::MalformedResponse("key.kind".into()))?;
        if kind != "permission" && kind != "form" {
            return Err(WireError::MalformedResponse("key.kind".into()));
        }
        key.get("requestID")
            .and_then(Value::as_str)
            .ok_or_else(|| WireError::MalformedResponse("key.requestID".into()))?;
        parse_wrapped_string(key.get("sessionID"), "key.sessionID")?;
        let candidate = (since_number, since, admission_order);
        oldest = match oldest {
            None => Some(candidate),
            Some(current) => {
                if (since, admission_order) < (current.1, current.2) {
                    Some(candidate)
                } else {
                    Some(current)
                }
            }
        };
    }
    let Some((since, _, _)) = oldest else {
        return Ok(None);
    };
    Ok(Some(Attention {
        since,
        confirmed: complete && navigation_available,
    }))
}

fn parse_wrapped_string(value: Option<&Value>, field: &str) -> Result<String, WireError> {
    value
        .and_then(Value::as_object)
        .and_then(|object| object.get("rawValue"))
        .and_then(Value::as_str)
        .map(String::from)
        .ok_or_else(|| WireError::MalformedResponse(field.into()))
}

fn required_wrapped_uuid(value: Option<&Value>, field: &str) -> Result<WrappedUuid, WireError> {
    let text = parse_wrapped_string(value, field)?;
    Uuid::parse(&text)
        .map(WrappedUuid)
        .ok_or_else(|| WireError::MalformedResponse(field.into()))
}

fn required_string(object: &Map<String, Value>, key: &str) -> Result<String, WireError> {
    object
        .get(key)
        .and_then(Value::as_str)
        .map(String::from)
        .ok_or_else(|| WireError::MalformedResponse(key.into()))
}

fn required_i64(object: &Map<String, Value>, key: &str) -> Result<i64, WireError> {
    object
        .get(key)
        .and_then(Value::as_i64)
        .ok_or_else(|| WireError::MalformedResponse(key.into()))
}

fn required_number(object: &Map<String, Value>, key: &str) -> Result<Number, WireError> {
    object
        .get(key)
        .and_then(Value::as_number)
        .cloned()
        .ok_or_else(|| WireError::MalformedResponse(key.into()))
}
