use std::fs;
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::endpoint::HostServicePaths;
use crate::fdio;
use crate::host_wire;
use crate::uuid::Uuid;

/// Disposable private runtime directory; never the user's Host directories.
pub struct TestDir {
    path: PathBuf,
}

impl TestDir {
    pub fn new() -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let sequence = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::path::Path::new("/private/tmp").join(format!(
            "muxhaven-observe-test-{}-{sequence}",
            std::process::id()
        ));
        fs::create_dir(&path).expect("create disposable test directory");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700))
            .expect("private test directory");
        let path = fs::canonicalize(&path).expect("canonical test directory");
        Self { path }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn join(&self, name: &str) -> PathBuf {
        self.path.join(name)
    }

    pub fn create_dir(&self, name: &str) -> PathBuf {
        let path = self.path.join(name);
        fs::create_dir(&path).expect("create test subdirectory");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700))
            .expect("private test subdirectory");
        path
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

pub fn fixture_path(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../Tests/Fixtures/observe-wire")
        .join(name)
}

pub fn fixture(name: &str) -> Vec<u8> {
    fs::read(fixture_path(name)).unwrap_or_else(|error| panic!("{name}: {error}"))
}

pub fn fixture_value(name: &str) -> Value {
    serde_json::from_slice(&fixture(name)).unwrap_or_else(|error| panic!("{name}: {error}"))
}

pub fn fixture_body(name: &str) -> Value {
    fixture_value(name)
        .get("body")
        .cloned()
        .expect("fixture body")
}

pub fn uuid(suffix: &str) -> Uuid {
    Uuid::parse(&format!("00000000-0000-4000-8000-{suffix}")).expect("test UUID")
}

pub const FIXED_NOW: f64 = 800_000_000.0;
pub const FIXED_ISSUED_AT: f64 = 800_000_000.125;

pub fn fixed_now() -> f64 {
    FIXED_NOW
}

pub fn response_body(response: &crate::ssh_wire::Response) -> Value {
    response
        .to_value()
        .get("body")
        .cloned()
        .expect("response body")
}

pub fn failure_code(body: &Value) -> Option<&str> {
    body.get("failure")?.get("code")?.as_str()
}

pub fn failure_detail(body: &Value) -> Option<&str> {
    body.get("failure")?.get("detail")?.as_str()
}

pub fn session_body(id: Uuid) -> Value {
    serde_json::json!({
        "createdAt": 1,
        "harness": "shell",
        "id": {"rawValue": id.to_text()},
        "lastActivityAt": 2,
        "process": {"running": {}},
        "title": "Synthetic",
        "workingDirectory": "/synthetic"
    })
}

#[derive(Clone, Debug)]
pub struct SeenRequest {
    pub id: Uuid,
    pub generation: Option<Uuid>,
    pub issued_at: f64,
    pub operation: String,
    pub raw: Value,
}

#[derive(Clone, Debug)]
pub struct FakeReply {
    pub id: Option<Uuid>,
    pub generation: Uuid,
    pub body: Value,
    pub close_after: bool,
}

impl FakeReply {
    pub fn new(generation: Uuid, body: Value) -> Self {
        Self {
            id: None,
            generation,
            body,
            close_after: false,
        }
    }

    pub fn with_id(mut self, id: Uuid) -> Self {
        self.id = Some(id);
        self
    }

    pub fn close_after(mut self) -> Self {
        self.close_after = true;
        self
    }
}

pub type FakeHandler = Box<dyn FnMut(&SeenRequest, usize) -> Vec<FakeReply> + Send>;

pub struct FakeHost {
    pub directory: TestDir,
    pub paths: HostServicePaths,
    seen: Arc<Mutex<Vec<SeenRequest>>>,
    stop: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
}

impl FakeHost {
    pub fn start(handler: FakeHandler) -> Self {
        let directory = TestDir::new();
        let socket_path = directory.join("c");
        let listener = UnixListener::bind(&socket_path).expect("bind fake Host socket");
        fs::set_permissions(&socket_path, fs::Permissions::from_mode(0o600))
            .expect("fake Host socket mode");
        let paths = HostServicePaths::for_test(directory.path().to_path_buf());
        let seen = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let thread_seen = Arc::clone(&seen);
        let thread_stop = Arc::clone(&stop);
        let join = std::thread::spawn(move || {
            let mut handler = handler;
            loop {
                if thread_stop.load(Ordering::SeqCst) {
                    break;
                }
                let Ok((stream, _)) = listener.accept() else {
                    break;
                };
                set_no_sigpipe(stream.as_raw_fd());
                let mut sequence = 0usize;
                while let Ok(frame) = read_host_frame(&stream, Duration::from_secs(5)) {
                    let Ok(value) = serde_json::from_slice::<Value>(&frame) else {
                        break;
                    };
                    let Some(request) = parse_seen(&value) else {
                        break;
                    };
                    thread_seen.lock().unwrap().push(request.clone());
                    let mut close_connection = false;
                    for reply in handler(&request, sequence) {
                        let id = reply.id.unwrap_or(request.id);
                        let close_after = reply.close_after;
                        let envelope = serde_json::json!({
                            "id": id.to_text(),
                            "generation": reply.generation.to_text(),
                            "body": reply.body,
                        });
                        if write_host_frame(&stream, &envelope, Duration::from_secs(5)).is_err() {
                            break;
                        }
                        if close_after {
                            close_connection = true;
                            break;
                        }
                    }
                    if close_connection {
                        break;
                    }
                    sequence += 1;
                }
            }
        });
        Self {
            directory,
            paths,
            seen,
            stop,
            join: Some(join),
        }
    }

    pub fn seen(&self) -> Vec<SeenRequest> {
        self.seen.lock().unwrap().clone()
    }

    pub fn operations(&self) -> Vec<String> {
        self.seen()
            .into_iter()
            .map(|request| request.operation)
            .collect()
    }
}

impl Drop for FakeHost {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        // Unblock an accept that never saw a client; a serving thread ends when
        // the bridge closes its stream (tests drop the bridge first).
        let _ = UnixStream::connect(self.directory.join("c"));
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}

fn parse_seen(value: &Value) -> Option<SeenRequest> {
    let object = value.as_object()?;
    let id = Uuid::parse(object.get("id")?.as_str()?)?;
    let generation = match object.get("generation") {
        None | Some(Value::Null) => None,
        Some(value) => Uuid::parse(value.as_str()?),
    };
    let issued_at = object.get("issuedAt")?.as_f64()?;
    let operation = object.get("operation")?.as_object()?.keys().next()?.clone();
    Some(SeenRequest {
        id,
        generation,
        issued_at,
        operation,
        raw: value.clone(),
    })
}

fn read_host_frame(stream: &UnixStream, timeout: Duration) -> io::Result<Vec<u8>> {
    let deadline = Instant::now() + timeout;
    let header = fdio::read_exactly(stream.as_raw_fd(), 4, deadline, false)
        .map_err(|_| io::Error::from_raw_os_error(libc::EIO))?
        .ok_or_else(|| io::Error::from_raw_os_error(libc::EIO))?;
    let count =
        host_wire::body_length(&header).map_err(|_| io::Error::from_raw_os_error(libc::EIO))?;
    fdio::read_exactly(stream.as_raw_fd(), count, deadline, false)
        .map_err(|_| io::Error::from_raw_os_error(libc::EIO))?
        .ok_or_else(|| io::Error::from_raw_os_error(libc::EIO))
}

fn write_host_frame(stream: &UnixStream, value: &Value, timeout: Duration) -> io::Result<()> {
    let body = serde_json::to_vec(value).map_err(|_| io::Error::from_raw_os_error(libc::EIO))?;
    let mut frame = Vec::with_capacity(body.len() + 4);
    frame.extend_from_slice(&(body.len() as u32).to_be_bytes());
    frame.extend_from_slice(&body);
    fdio::send_all(stream.as_raw_fd(), &frame, Instant::now() + timeout)
        .map_err(|_| io::Error::from_raw_os_error(libc::EIO))
}

fn set_no_sigpipe(fd: std::os::fd::RawFd) {
    let yes: libc::c_int = 1;
    unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_NOSIGPIPE,
            (&yes as *const libc::c_int).cast(),
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
}
