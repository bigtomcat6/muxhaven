use std::collections::HashSet;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::endpoint::{HostConnection, HostServicePaths};
use crate::fdio::IoError;
use crate::host_wire::{
    self, Body as HostBody, Operation as HostOperation, Request as HostRequest,
};
use crate::ssh_wire::{
    Attention, Body, Failure, FailureCode, HarnessKind, Hello, MAX_PREVIEW_LINES, Operation,
    Preview, Request, Response, Session,
};
use crate::uuid::Uuid;

pub const REQUEST_DEADLINE: Duration = Duration::from_secs(8);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum BridgeError {
    UnsupportedHostWireVersion,
    IncompatibleHost,
    HostUnavailable,
    NotConnected,
    RequestTimedOut,
    GenerationChanged,
    UnknownSession,
    HostRejected,
    ProtocolViolation,
    MalformedRequest,
    RequestExpired,
}

impl BridgeError {
    fn failure(self) -> Failure {
        match self {
            Self::UnsupportedHostWireVersion => Failure::new(
                FailureCode::UnsupportedVersion,
                Some("The Host wire version is not supported"),
            ),
            Self::IncompatibleHost => Failure::new(
                FailureCode::ProtocolViolation,
                Some("The Host hello was not compatible"),
            ),
            Self::HostUnavailable | Self::NotConnected => {
                Failure::new(FailureCode::HostUnavailable, None)
            }
            Self::RequestTimedOut => Failure::new(
                FailureCode::HostUnavailable,
                Some("The read-only Host request timed out"),
            ),
            Self::GenerationChanged => Failure::new(FailureCode::GenerationChanged, None),
            Self::UnknownSession => Failure::new(FailureCode::UnknownSession, None),
            Self::HostRejected => Failure::new(FailureCode::HostRejected, None),
            Self::ProtocolViolation => Failure::new(FailureCode::ProtocolViolation, None),
            Self::MalformedRequest => Failure::new(FailureCode::MalformedRequest, None),
            Self::RequestExpired => Failure::new(FailureCode::RequestExpired, None),
        }
    }
}

/// One-connection adapter between the SSH frame loop and the read-only Host
/// operations. Sequential by construction: one request is in flight at a time.
pub struct Bridge {
    paths: HostServicePaths,
    deadline: Duration,
    now: fn() -> f64,
    connection: Option<HostConnection>,
    hello: Option<Hello>,
    generation: Option<Uuid>,
    seen_sessions: HashSet<Uuid>,
    closed: bool,
}

impl Bridge {
    pub fn new(paths: HostServicePaths) -> Self {
        Self::with_deadline_and_clock(paths, REQUEST_DEADLINE, reference_seconds_now)
    }

    fn with_deadline_and_clock(
        paths: HostServicePaths,
        deadline: Duration,
        now: fn() -> f64,
    ) -> Self {
        Self {
            paths,
            deadline,
            now,
            connection: None,
            hello: None,
            generation: None,
            seen_sessions: HashSet::new(),
            closed: false,
        }
    }

    #[cfg(test)]
    pub(crate) fn for_test(paths: HostServicePaths, deadline: Duration, now: fn() -> f64) -> Self {
        Self::with_deadline_and_clock(paths, deadline, now)
    }

    pub fn respond(&mut self, request: &Request) -> Response {
        let body = match self.respond_inner(request) {
            Ok(body) => body,
            Err(error) => Body::Failure(error.failure()),
        };
        Response {
            id: request.id,
            generation: self.generation,
            body,
        }
    }

    pub fn close(&mut self) {
        self.closed = true;
        self.connection = None;
        self.hello = None;
        self.generation = None;
        self.seen_sessions.clear();
    }

    fn respond_inner(&mut self, request: &Request) -> Result<Body, BridgeError> {
        request
            .validate((self.now)())
            .map_err(|error| match error {
                crate::ssh_wire::ValidationError::RequestExpired => BridgeError::RequestExpired,
                _ => BridgeError::MalformedRequest,
            })?;
        if !request.operation.is_hello() {
            let generation = self.generation.ok_or(BridgeError::NotConnected)?;
            if request.generation != Some(generation) {
                return Err(BridgeError::GenerationChanged);
            }
        }
        match &request.operation {
            Operation::Hello => self.handshake().map(Body::Hello),
            Operation::List => self.list().map(Body::Sessions),
            Operation::Preview { session, lines } => {
                self.preview(session.0, *lines).map(Body::Preview)
            }
        }
    }

    fn handshake(&mut self) -> Result<Hello, BridgeError> {
        if self.closed {
            return Err(BridgeError::NotConnected);
        }
        if let (Some(hello), Some(_)) = (&self.hello, self.generation) {
            let healthy = self
                .connection
                .as_ref()
                .is_some_and(HostConnection::is_healthy);
            if healthy {
                return Ok(hello.clone());
            }
            self.connection = None;
            return Err(BridgeError::HostUnavailable);
        }
        let id = Uuid::random().map_err(|_| BridgeError::HostUnavailable)?;
        self.ensure_connection()?;
        let request = HostRequest::build(id, None, (self.now)(), HostOperation::Hello);
        let response = self.exchange(&request)?;
        match response.body {
            HostBody::Hello(hello) => {
                if hello.version != crate::ssh_wire::VERSION {
                    self.drop_connection();
                    return Err(BridgeError::UnsupportedHostWireVersion);
                }
                if response.generation != hello.generation {
                    self.drop_connection();
                    return Err(BridgeError::GenerationChanged);
                }
                let summary = Hello {
                    protocol_version: crate::ssh_wire::VERSION,
                    host_wire_version: hello.version,
                    host_id: hello.host_id,
                    host_version: hello
                        .build_identity
                        .as_ref()
                        .map(|identity| identity.version.clone()),
                    host_build: hello
                        .build_identity
                        .as_ref()
                        .map(|identity| identity.build.clone()),
                    status_revision: hello
                        .build_identity
                        .as_ref()
                        .map(|identity| identity.status_revision),
                    preview_line_limit: MAX_PREVIEW_LINES,
                };
                self.hello = Some(summary.clone());
                self.generation = Some(hello.generation);
                Ok(summary)
            }
            HostBody::Failure => {
                self.drop_connection();
                Err(BridgeError::HostRejected)
            }
            _ => {
                self.drop_connection();
                Err(BridgeError::IncompatibleHost)
            }
        }
    }

    fn list(&mut self) -> Result<Vec<Session>, BridgeError> {
        let generation = self.connected_generation()?;
        let id = Uuid::random().map_err(|_| BridgeError::HostUnavailable)?;
        let request = HostRequest::build(id, Some(generation), (self.now)(), HostOperation::List);
        let response = self.exchange(&request)?;
        if response.generation != generation {
            return Err(BridgeError::GenerationChanged);
        }
        match response.body {
            HostBody::Failure => Err(BridgeError::HostRejected),
            HostBody::Sessions { sessions } => {
                let projected: Vec<Session> = sessions
                    .iter()
                    .map(project_session)
                    .collect::<Result<Vec<_>, _>>()?;
                self.seen_sessions = projected.iter().map(|session| session.id.0).collect();
                Ok(projected)
            }
            HostBody::Other | HostBody::Hello(_) | HostBody::Preview(_) => {
                Err(BridgeError::ProtocolViolation)
            }
        }
    }

    fn preview(&mut self, session: Uuid, lines: i64) -> Result<Preview, BridgeError> {
        if !(1..=MAX_PREVIEW_LINES).contains(&lines) {
            return Err(BridgeError::ProtocolViolation);
        }
        if !self.seen_sessions.contains(&session) {
            return Err(BridgeError::UnknownSession);
        }
        let generation = self.connected_generation()?;
        let id = Uuid::random().map_err(|_| BridgeError::HostUnavailable)?;
        let request = HostRequest::build(
            id,
            Some(generation),
            (self.now)(),
            HostOperation::Preview {
                session: crate::uuid::WrappedUuid(session),
                lines,
            },
        );
        let response = self.exchange(&request)?;
        if response.generation != generation {
            return Err(BridgeError::GenerationChanged);
        }
        match response.body {
            HostBody::Failure => Err(BridgeError::HostRejected),
            HostBody::Preview(text) => {
                if text.len() > lines as usize {
                    return Err(BridgeError::ProtocolViolation);
                }
                Preview::new_validating(text).map_err(|_| BridgeError::ProtocolViolation)
            }
            HostBody::Other | HostBody::Hello(_) | HostBody::Sessions { .. } => {
                Err(BridgeError::ProtocolViolation)
            }
        }
    }

    fn connected_generation(&mut self) -> Result<Uuid, BridgeError> {
        if self.closed {
            return Err(BridgeError::NotConnected);
        }
        let generation = self.generation.ok_or(BridgeError::HostUnavailable)?;
        let healthy = self
            .connection
            .as_ref()
            .is_some_and(HostConnection::is_healthy);
        if !healthy {
            self.connection = None;
            return Err(BridgeError::HostUnavailable);
        }
        Ok(generation)
    }

    fn ensure_connection(&mut self) -> Result<(), BridgeError> {
        if self.closed {
            return Err(BridgeError::NotConnected);
        }
        if self.connection.is_some() {
            return Ok(());
        }
        let connection = HostConnection::connect(&self.paths, Instant::now() + self.deadline)
            .map_err(|_| BridgeError::HostUnavailable)?;
        self.connection = Some(connection);
        Ok(())
    }

    fn exchange(&mut self, request: &HostRequest) -> Result<host_wire::Response, BridgeError> {
        let frame = request.encode().map_err(|_| BridgeError::HostUnavailable)?;
        let deadline = Instant::now() + self.deadline;
        let result = match self.connection.as_ref() {
            Some(connection) => exchange_on(connection, &frame, request.id, deadline),
            None => Err(BridgeError::HostUnavailable),
        };
        if result.is_err() {
            self.connection = None;
        }
        result
    }

    fn drop_connection(&mut self) {
        self.connection = None;
    }
}

fn exchange_on(
    connection: &HostConnection,
    frame: &[u8],
    request_id: Uuid,
    deadline: Instant,
) -> Result<host_wire::Response, BridgeError> {
    connection.send(frame, deadline).map_err(map_io)?;
    loop {
        let raw = connection.read_frame(deadline).map_err(map_io)?;
        let response =
            host_wire::decode_response(&raw).map_err(|_| BridgeError::HostUnavailable)?;
        if Instant::now() >= deadline {
            return Err(BridgeError::RequestTimedOut);
        }
        if response.id == request_id {
            return Ok(response);
        }
        // HostRPCChannel discards replies for other ids and keeps waiting.
    }
}

fn map_io(error: IoError) -> BridgeError {
    match error {
        IoError::Timeout => BridgeError::RequestTimedOut,
        IoError::Failed => BridgeError::HostUnavailable,
    }
}

fn project_session(session: &host_wire::HostSession) -> Result<Session, BridgeError> {
    let uses_open_code_background = match session.recovery_harness {
        Some(harness) => harness == HarnessKind::OpenCode,
        None => match &session.activity {
            Some(activity) => {
                activity.harness == HarnessKind::OpenCode
                    && (!activity.ended || !session.process.is_live())
            }
            None => session.harness == HarnessKind::OpenCode,
        },
    };
    let activity = session
        .activity
        .as_ref()
        .map(|activity| serde_json::to_value(activity).map_err(|_| BridgeError::ProtocolViolation))
        .transpose()?;
    Ok(Session {
        id: session.id,
        title: session.title.clone(),
        working_directory: session.working_directory.clone(),
        harness: session.harness,
        process: session.process.to_value(),
        activity,
        attention: session.attention.as_ref().map(|attention| Attention {
            since: attention.since.clone(),
            confirmed: attention.confirmed,
        }),
        custom_name: session.metadata_custom_name.clone(),
        pinned: session.metadata_pinned,
        uses_open_code_background,
        created_at: session.created_at.clone(),
        last_activity_at: session.last_activity_at.clone(),
    })
}

fn reference_seconds_now() -> f64 {
    let elapsed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    elapsed.as_secs_f64() - 978_307_200.0
}
