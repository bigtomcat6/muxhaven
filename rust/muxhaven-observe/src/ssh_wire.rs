use std::fmt;

use serde::ser::{SerializeMap, SerializeStruct, Serializer};
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{Map, Number, Value};

use crate::display::{display_text, failure_detail};
use crate::uuid::{Uuid, WrappedUuid};

pub const VERSION: i64 = 1;
pub const MAX_BODY_BYTES: usize = 1_048_576;
pub const MAX_PREVIEW_LINES: i64 = 10;
pub const MAX_REQUEST_AGE_SECONDS: f64 = 120.0;
pub const MAX_FAILURE_DETAIL_LENGTH: usize = 200;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Operation {
    Hello,
    List,
    Preview { session: WrappedUuid, lines: i64 },
}

impl Operation {
    pub fn is_hello(&self) -> bool {
        matches!(self, Self::Hello)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Request {
    pub id: Uuid,
    pub generation: Option<Uuid>,
    pub issued_at: f64,
    pub operation: Operation,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum WireError {
    UnsupportedVersion(i64),
    UnsupportedOperation(String),
    MalformedRequest(String),
    MalformedResponse(String),
    MalformedFrame,
    MessageTooLarge(usize),
    InvalidPreviewLineCount(i64),
    RequestExpired,
    GenerationChanged,
}

impl fmt::Display for WireError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnsupportedVersion(version) => write!(formatter, "unsupported version {version}"),
            Self::UnsupportedOperation(operation) => {
                write!(formatter, "unsupported operation {operation}")
            }
            Self::MalformedRequest(reason) => write!(formatter, "malformed request: {reason}"),
            Self::MalformedResponse(reason) => write!(formatter, "malformed response: {reason}"),
            Self::MalformedFrame => formatter.write_str("malformed frame"),
            Self::MessageTooLarge(count) => write!(formatter, "message too large: {count}"),
            Self::InvalidPreviewLineCount(count) => {
                write!(formatter, "invalid preview line count {count}")
            }
            Self::RequestExpired => formatter.write_str("request expired"),
            Self::GenerationChanged => formatter.write_str("generation changed"),
        }
    }
}

impl std::error::Error for WireError {}

impl Request {
    pub fn decode_body(body: &[u8]) -> Result<Self, WireError> {
        let value: Value = serde_json::from_slice(body)
            .map_err(|error| WireError::MalformedRequest(error.to_string()))?;
        Self::from_value(&value)
    }

    fn from_value(value: &Value) -> Result<Self, WireError> {
        let object = value
            .as_object()
            .ok_or_else(|| WireError::MalformedRequest("root".into()))?;
        let version = object
            .get("version")
            .and_then(Value::as_i64)
            .ok_or_else(|| WireError::MalformedRequest("version".into()))?;
        if version != VERSION {
            return Err(WireError::UnsupportedVersion(version));
        }
        let id = parse_uuid(object.get("id"), "id")?;
        let generation = match object.get("generation") {
            None | Some(Value::Null) => None,
            Some(value) => Some(parse_uuid_value(value, "generation")?),
        };
        let issued_at = object
            .get("issuedAt")
            .and_then(Value::as_f64)
            .ok_or_else(|| WireError::MalformedRequest("issuedAt".into()))?;
        let operation = parse_operation(
            object
                .get("operation")
                .ok_or_else(|| WireError::MalformedRequest("operation".into()))?,
        )?;
        Ok(Self {
            id,
            generation,
            issued_at,
            operation,
        })
    }

    /// Structural checks shared with the Swift helper. Decode-time checks
    /// (unknown operation, version, preview range) are intentionally absent:
    /// those reject the frame before a reply is built.
    pub fn validate(&self, now: f64) -> Result<(), ValidationError> {
        if (now - self.issued_at).abs() > MAX_REQUEST_AGE_SECONDS {
            return Err(ValidationError::RequestExpired);
        }
        if self.operation.is_hello() {
            if self.generation.is_some() {
                return Err(ValidationError::MalformedRequest);
            }
        } else if self.generation.is_none() {
            return Err(ValidationError::MalformedRequest);
        }
        if let Operation::Preview { lines, .. } = self.operation
            && !(1..=MAX_PREVIEW_LINES).contains(&lines)
        {
            return Err(ValidationError::InvalidPreviewLineCount);
        }
        Ok(())
    }

    pub fn validate_against(&self, generation: Uuid, now: f64) -> Result<(), ValidationError> {
        self.validate(now)?;
        if !self.operation.is_hello() && self.generation != Some(generation) {
            return Err(ValidationError::GenerationChanged);
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ValidationError {
    RequestExpired,
    MalformedRequest,
    InvalidPreviewLineCount,
    GenerationChanged,
}

fn parse_uuid(value: Option<&Value>, field: &str) -> Result<Uuid, WireError> {
    value
        .ok_or_else(|| WireError::MalformedRequest(field.into()))
        .and_then(|value| parse_uuid_value(value, field))
}

fn parse_uuid_value(value: &Value, field: &str) -> Result<Uuid, WireError> {
    let text = value
        .as_str()
        .ok_or_else(|| WireError::MalformedRequest(field.into()))?;
    Uuid::parse(text).ok_or_else(|| WireError::MalformedRequest(field.into()))
}

fn parse_operation(value: &Value) -> Result<Operation, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedRequest("operation".into()))?;
    if object.len() != 1 {
        return Err(WireError::MalformedRequest("operation".into()));
    }
    let (name, payload) = object.iter().next().expect("one operation key");
    match name.as_str() {
        "hello" => Ok(Operation::Hello),
        "list" => Ok(Operation::List),
        "preview" => {
            let payload = payload
                .as_object()
                .ok_or_else(|| WireError::MalformedRequest("preview".into()))?;
            let session = parse_wrapped_uuid(
                payload
                    .get("session")
                    .ok_or_else(|| WireError::MalformedRequest("session".into()))?,
                "session",
            )?;
            let lines = payload
                .get("lines")
                .and_then(Value::as_i64)
                .ok_or_else(|| WireError::MalformedRequest("lines".into()))?;
            if !(1..=MAX_PREVIEW_LINES).contains(&lines) {
                return Err(WireError::InvalidPreviewLineCount(lines));
            }
            Ok(Operation::Preview { session, lines })
        }
        other => Err(WireError::UnsupportedOperation(display_text(other, 64))),
    }
}

fn parse_wrapped_uuid(value: &Value, field: &str) -> Result<WrappedUuid, WireError> {
    let object = value
        .as_object()
        .ok_or_else(|| WireError::MalformedRequest(field.into()))?;
    let raw = object
        .get("rawValue")
        .and_then(Value::as_str)
        .ok_or_else(|| WireError::MalformedRequest(field.into()))?;
    Uuid::parse(raw)
        .map(WrappedUuid)
        .ok_or_else(|| WireError::MalformedRequest(field.into()))
}

impl Serialize for Operation {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(1))?;
        match self {
            Self::Hello => map.serialize_entry("hello", &Map::<String, Value>::new())?,
            Self::List => map.serialize_entry("list", &Map::<String, Value>::new())?,
            Self::Preview { session, lines } => {
                let mut payload = Map::new();
                payload.insert(
                    "session".into(),
                    serde_json::to_value(session).map_err(serde::ser::Error::custom)?,
                );
                payload.insert("lines".into(), Value::from(*lines));
                map.serialize_entry("preview", &payload)?;
            }
        }
        map.end()
    }
}

impl Serialize for Request {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut state = serializer.serialize_struct("Request", 5)?;
        state.serialize_field("version", &VERSION)?;
        state.serialize_field("id", &self.id)?;
        if let Some(generation) = &self.generation {
            state.serialize_field("generation", generation)?;
        }
        state.serialize_field(
            "issuedAt",
            &Number::from_f64(self.issued_at)
                .ok_or_else(|| serde::ser::Error::custom("non-finite issuedAt"))?,
        )?;
        state.serialize_field("operation", &self.operation)?;
        state.end()
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Hello {
    pub protocol_version: i64,
    pub host_wire_version: i64,
    #[serde(rename = "hostID")]
    pub host_id: Uuid,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_build: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_revision: Option<i64>,
    pub preview_line_limit: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum HarnessKind {
    #[serde(rename = "shell")]
    Shell,
    #[serde(rename = "opencode")]
    OpenCode,
    #[serde(rename = "claudeCode")]
    ClaudeCode,
    #[serde(rename = "codexCLI")]
    CodexCli,
}

impl HarnessKind {
    pub fn parse(value: &str) -> Option<Self> {
        Some(match value {
            "shell" => Self::Shell,
            "opencode" => Self::OpenCode,
            "claudeCode" => Self::ClaudeCode,
            "codexCLI" => Self::CodexCli,
            _ => return None,
        })
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Shell => "shell",
            Self::OpenCode => "opencode",
            Self::ClaudeCode => "claudeCode",
            Self::CodexCli => "codexCLI",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Attention {
    pub since: Number,
    pub confirmed: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Session {
    pub id: WrappedUuid,
    pub title: String,
    pub working_directory: String,
    pub harness: HarnessKind,
    pub process: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub activity: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attention: Option<Attention>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub custom_name: Option<String>,
    pub pinned: bool,
    pub uses_open_code_background: bool,
    pub created_at: Number,
    pub last_activity_at: Number,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Preview {
    pub lines: Vec<String>,
}

impl Preview {
    pub fn new_validating(lines: Vec<String>) -> Result<Self, WireError> {
        if lines.len() > MAX_PREVIEW_LINES as usize {
            return Err(WireError::InvalidPreviewLineCount(lines.len() as i64));
        }
        Ok(Self::new(lines))
    }

    pub fn new(lines: Vec<String>) -> Self {
        let kept: Vec<String> = lines
            .into_iter()
            .rev()
            .take(MAX_PREVIEW_LINES as usize)
            .rev()
            .map(|line| display_text(&line, 1_024))
            .collect();
        Self { lines: kept }
    }
}

impl Serialize for Preview {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut state = serializer.serialize_struct("Preview", 1)?;
        state.serialize_field("lines", &self.lines)?;
        state.end()
    }
}

impl<'de> Deserialize<'de> for Preview {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Envelope {
            lines: Vec<String>,
        }
        let envelope = Envelope::deserialize(deserializer)?;
        Self::new_validating(envelope.lines)
            .map_err(|_| serde::de::Error::custom("invalid preview line count"))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum FailureCode {
    #[serde(rename = "unsupportedVersion")]
    UnsupportedVersion,
    #[serde(rename = "unsupportedOperation")]
    UnsupportedOperation,
    #[serde(rename = "malformedRequest")]
    MalformedRequest,
    #[serde(rename = "requestExpired")]
    RequestExpired,
    #[serde(rename = "generationChanged")]
    GenerationChanged,
    #[serde(rename = "unknownSession")]
    UnknownSession,
    #[serde(rename = "hostUnavailable")]
    HostUnavailable,
    #[serde(rename = "hostRejected")]
    HostRejected,
    #[serde(rename = "previewUnavailable")]
    PreviewUnavailable,
    #[serde(rename = "protocolViolation")]
    ProtocolViolation,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Failure {
    pub code: FailureCode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

impl Failure {
    pub fn new(code: FailureCode, detail: Option<&str>) -> Self {
        Self {
            code,
            detail: detail.and_then(failure_detail),
        }
    }
}

impl<'de> Deserialize<'de> for Failure {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Envelope {
            code: String,
            detail: Option<String>,
        }
        let envelope = Envelope::deserialize(deserializer)?;
        let code = serde_json::from_value::<FailureCode>(Value::String(envelope.code.clone()))
            .map_err(|_| {
                serde::de::Error::custom(format!(
                    "unsupported failure code {}",
                    display_text(&envelope.code, 64)
                ))
            })?;
        Ok(Self::new(code, envelope.detail.as_deref()))
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Body {
    Hello(Hello),
    Sessions(Vec<Session>),
    Preview(Preview),
    Failure(Failure),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Response {
    pub id: Uuid,
    pub generation: Option<Uuid>,
    pub body: Body,
}

impl Response {
    pub fn decode(body: &[u8]) -> Result<Self, WireError> {
        let value: Value = serde_json::from_slice(body)
            .map_err(|error| WireError::MalformedResponse(error.to_string()))?;
        let object = value
            .as_object()
            .ok_or_else(|| WireError::MalformedResponse("root".into()))?;
        let version = object
            .get("version")
            .and_then(Value::as_i64)
            .ok_or_else(|| WireError::MalformedResponse("version".into()))?;
        if version != VERSION {
            return Err(WireError::UnsupportedVersion(version));
        }
        let id = parse_response_uuid(object.get("id"), "id")?;
        let generation = match object.get("generation") {
            None | Some(Value::Null) => None,
            Some(value) => Some(parse_response_uuid(Some(value), "generation")?),
        };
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
            "hello" => Body::Hello(
                serde_json::from_value(payload.clone())
                    .map_err(|error| WireError::MalformedResponse(error.to_string()))?,
            ),
            "sessions" => Body::Sessions(
                serde_json::from_value(payload.clone())
                    .map_err(|error| WireError::MalformedResponse(error.to_string()))?,
            ),
            "preview" => Body::Preview(
                serde_json::from_value(payload.clone())
                    .map_err(|error| WireError::MalformedResponse(error.to_string()))?,
            ),
            "failure" => Body::Failure(
                serde_json::from_value(payload.clone())
                    .map_err(|error| WireError::MalformedResponse(error.to_string()))?,
            ),
            _ => {
                return Err(WireError::UnsupportedOperation(format!(
                    "response.{}",
                    display_text(name, 64)
                )));
            }
        };
        Ok(Self {
            id,
            generation,
            body,
        })
    }

    pub fn to_value(&self) -> Value {
        let body = match &self.body {
            Body::Hello(hello) => json_object("hello", hello),
            Body::Sessions(sessions) => json_object("sessions", sessions),
            Body::Preview(preview) => json_object("preview", preview),
            Body::Failure(failure) => json_object("failure", failure),
        };
        let mut root = Map::new();
        root.insert("version".into(), Value::from(VERSION));
        root.insert("id".into(), serde_json::to_value(self.id).expect("uuid"));
        if let Some(generation) = self.generation {
            root.insert(
                "generation".into(),
                serde_json::to_value(generation).expect("uuid"),
            );
        }
        root.insert("body".into(), body);
        Value::Object(root)
    }

    /// Canonical sorted-key JSON plus the four-byte big-endian body length.
    pub fn to_frame(&self) -> Result<Vec<u8>, WireError> {
        let value = self.to_value();
        let body = serde_json::to_vec(&value)
            .map_err(|error| WireError::MalformedResponse(error.to_string()))?;
        if body.is_empty() {
            return Err(WireError::MalformedFrame);
        }
        if body.len() > MAX_BODY_BYTES {
            return Err(WireError::MessageTooLarge(body.len()));
        }
        Ok(encode_frame(&body))
    }
}

fn parse_response_uuid(value: Option<&Value>, field: &str) -> Result<Uuid, WireError> {
    value
        .ok_or_else(|| WireError::MalformedResponse(field.into()))
        .and_then(|value| {
            let text = value
                .as_str()
                .ok_or_else(|| WireError::MalformedResponse(field.into()))?;
            Uuid::parse(text).ok_or_else(|| WireError::MalformedResponse(field.into()))
        })
}

fn json_object<T: Serialize>(name: &str, value: &T) -> Value {
    let mut map = Map::new();
    map.insert(
        name.into(),
        serde_json::to_value(value).expect("validatable value"),
    );
    Value::Object(map)
}

pub fn encode_frame(body: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(body.len() + 4);
    frame.extend_from_slice(&(body.len() as u32).to_be_bytes());
    frame.extend_from_slice(body);
    frame
}

pub fn body_length(header: &[u8]) -> Result<usize, WireError> {
    if header.len() != 4 {
        return Err(WireError::MalformedFrame);
    }
    let length = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
    if length == 0 {
        return Err(WireError::MalformedFrame);
    }
    if length > MAX_BODY_BYTES {
        return Err(WireError::MessageTooLarge(length));
    }
    Ok(length)
}
