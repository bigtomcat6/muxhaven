use std::fs;
use std::io::Write;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt, symlink};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use crate::endpoint::{
    EndpointError, HostConnection, HostServicePaths, IngressDirectory, LockState, directory_name,
    lock_state,
};
use crate::test_support::TestDir;
use crate::uuid::Uuid;

struct Roots {
    _directory: TestDir,
    cache: PathBuf,
    temporary: PathBuf,
}

impl Roots {
    fn new() -> Self {
        let directory = TestDir::new();
        let cache = directory.create_dir("cache");
        let temporary = directory.create_dir("tmp");
        Self {
            _directory: directory,
            cache,
            temporary,
        }
    }

    fn namespace(&self, namespace: &str) -> Result<HostServicePaths, EndpointError> {
        HostServicePaths::current(namespace, &self.temporary, &self.cache)
    }
}

fn set_mode(path: &Path, mode: u32) {
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).expect("mode");
}

fn hold_lock(path: &Path) -> fs::File {
    let mut file = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(path)
        .expect("lock file");
    file.write_all(b"").expect("lock write");
    assert_eq!(
        unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
        0,
        "test lock"
    );
    file
}

#[test]
fn production_hash_matches_the_swift_directory_name() {
    assert_eq!(
        directory_name("org.muxhaven.local.app"),
        "mh-22109048fc9610df"
    );
}

#[test]
fn missing_endpoints_prepare_only_private_durable_directories() {
    let roots = Roots::new();
    let name = directory_name("org.muxhaven.local.app");
    let paths = roots.namespace("org.muxhaven.local.app").unwrap();
    let expected = fs::canonicalize(roots.cache.join("mh"))
        .unwrap()
        .join(&name);
    assert_eq!(paths.directory, expected);
    let mode = fs::metadata(&paths.directory).unwrap().permissions().mode() & 0o7777;
    assert_eq!(mode, 0o700);
    assert!(!paths.socket.exists());
    assert!(!paths.directory.join("l").exists());
    assert!(!roots.temporary.join(&name).exists());
}

#[test]
fn existing_idle_durable_endpoint_is_used_without_preparing_temporary() {
    let roots = Roots::new();
    let name = directory_name("org.muxhaven.local.app");
    let durable = roots.cache.join("mh").join(&name);
    fs::create_dir_all(&durable).unwrap();
    set_mode(&durable, 0o700);
    let paths = roots.namespace("org.muxhaven.local.app").unwrap();
    assert_eq!(paths.directory, fs::canonicalize(&durable).unwrap());
    assert!(!roots.temporary.join(&name).exists());
}

#[test]
fn held_legacy_lock_wins_over_an_idle_durable_endpoint() {
    let roots = Roots::new();
    let name = directory_name("org.muxhaven.local.app");
    let durable = roots.cache.join("mh").join(&name);
    fs::create_dir_all(&durable).unwrap();
    set_mode(&durable, 0o700);
    let legacy = roots.temporary.join(&name);
    fs::create_dir(&legacy).unwrap();
    set_mode(&legacy, 0o700);
    let lock = hold_lock(&legacy.join("l"));
    let paths = roots.namespace("org.muxhaven.local.app").unwrap();
    assert_eq!(paths.directory, fs::canonicalize(&legacy).unwrap());
    drop(lock);
}

#[test]
fn idle_legacy_endpoint_does_not_override_the_durable_path() {
    let roots = Roots::new();
    let name = directory_name("org.muxhaven.local.app");
    let legacy = roots.temporary.join(&name);
    fs::create_dir(&legacy).unwrap();
    set_mode(&legacy, 0o700);
    let paths = roots.namespace("org.muxhaven.local.app").unwrap();
    let expected = roots.cache.join("mh").join(&name);
    assert_eq!(paths.directory, expected);
    assert!(!paths.directory.exists());
}

#[test]
fn held_durable_lock_wins_over_a_held_legacy_lock() {
    let roots = Roots::new();
    let name = directory_name("org.muxhaven.local.app");
    let durable = roots.cache.join("mh").join(&name);
    fs::create_dir_all(&durable).unwrap();
    set_mode(&durable, 0o700);
    let legacy = roots.temporary.join(&name);
    fs::create_dir(&legacy).unwrap();
    set_mode(&legacy, 0o700);
    let durable_lock = hold_lock(&durable.join("l"));
    let legacy_lock = hold_lock(&legacy.join("l"));
    let paths = roots.namespace("org.muxhaven.local.app").unwrap();
    assert_eq!(paths.directory, fs::canonicalize(&durable).unwrap());
    drop(durable_lock);
    drop(legacy_lock);
}

#[test]
fn an_unsafe_lock_is_never_treated_as_idle() {
    let roots = Roots::new();
    let name = directory_name("org.muxhaven.local.app");
    let durable = roots.cache.join("mh").join(&name);
    fs::create_dir_all(&durable).unwrap();
    set_mode(&durable, 0o700);
    let lock = durable.join("l");
    fs::write(&lock, b"").unwrap();
    set_mode(&lock, 0o644);
    assert_eq!(
        lock_state(&HostServicePaths::try_for_test(durable).unwrap()),
        LockState::Unknown
    );
    assert!(matches!(
        roots.namespace("org.muxhaven.local.app"),
        Err(EndpointError::UnsafeDirectory)
    ));
}

#[test]
fn lock_state_distinguishes_idle_and_held() {
    let root = TestDir::new();
    let paths = HostServicePaths::for_test(root.path().to_path_buf());
    assert_eq!(lock_state(&paths), LockState::Idle);
    let lock = hold_lock(&root.join("l"));
    assert_eq!(lock_state(&paths), LockState::Held);
    drop(lock);
    assert_eq!(lock_state(&paths), LockState::Idle);
    set_mode(&root.join("l"), 0o644);
    assert_eq!(lock_state(&paths), LockState::Unknown);
}

#[test]
fn ingress_directory_rejects_wrong_modes_symlinks_and_writable_ancestors() {
    let root = TestDir::new();

    let wrong_mode = root.create_dir("wrong-mode");
    set_mode(&wrong_mode, 0o755);
    assert!(matches!(
        IngressDirectory::open(&wrong_mode, false),
        Err(EndpointError::UnsafeDirectory)
    ));

    let target = root.create_dir("target");
    let link = root.join("link");
    symlink(&target, &link).unwrap();
    assert!(matches!(
        IngressDirectory::open(&link, false),
        Err(EndpointError::UnsafeDirectory)
    ));

    let writable = root.create_dir("writable");
    set_mode(&writable, 0o777);
    let child = writable.join("child");
    fs::create_dir(&child).unwrap();
    set_mode(&child, 0o700);
    assert!(matches!(
        IngressDirectory::open(&child, false),
        Err(EndpointError::UnsafeDirectory)
    ));
}

#[test]
fn socket_admission_requires_a_private_same_user_socket() {
    let root = TestDir::new();
    let paths = HostServicePaths::for_test(root.path().to_path_buf());

    assert!(matches!(
        HostConnection::connect(&paths, Instant::now() + Duration::from_secs(1)),
        Err(crate::fdio::IoError::Failed)
    ));

    let listener = UnixListener::bind(root.join("c")).unwrap();
    set_mode(&root.join("c"), 0o644);
    assert!(matches!(
        HostConnection::connect(&paths, Instant::now() + Duration::from_secs(1)),
        Err(crate::fdio::IoError::Failed)
    ));
    drop(listener);
    fs::remove_file(root.join("c")).unwrap();

    let listener = UnixListener::bind(root.join("c")).unwrap();
    set_mode(&root.join("c"), 0o600);
    let connection = HostConnection::connect(&paths, Instant::now() + Duration::from_secs(1))
        .expect("private socket connection");
    drop(connection);
    drop(listener);
}

#[test]
fn socket_path_length_is_checked_before_creation() {
    let long = PathBuf::from("/tmp").join("a".repeat(120));
    assert!(matches!(
        HostServicePaths::try_for_test(long),
        Err(EndpointError::SocketPathTooLong)
    ));
}

#[test]
fn invalid_namespace_is_rejected() {
    let roots = Roots::new();
    assert!(roots.namespace("").is_err());
    assert!(roots.namespace("has space").is_err());
    assert!(roots.namespace(&"a".repeat(151)).is_err());
}

#[test]
fn test_uuids_are_canonical_lowercase() {
    let value = Uuid::parse("ABCDEF01-2345-4678-9ABC-DEF012345678").unwrap();
    assert_eq!(value.to_text(), "abcdef01-2345-4678-9abc-def012345678");
}

#[test]
fn both_candidate_paths_are_length_checked_before_lock_selection() {
    let namespace = "org.muxhaven.local.app";
    let name = directory_name(namespace);

    // Held durable endpoint would win, but the legacy candidate is over capacity.
    let root = TestDir::new();
    let cache = root.create_dir("cache");
    let durable = cache.join("mh").join(&name);
    fs::create_dir_all(&durable).unwrap();
    set_mode(&durable, 0o700);
    let durable_lock = hold_lock(&durable.join("l"));
    let long_legacy_root = root.join(&"l".repeat(80));
    fs::create_dir(&long_legacy_root).unwrap();
    set_mode(&long_legacy_root, 0o700);
    let long_legacy = long_legacy_root.join(&name);
    fs::create_dir(&long_legacy).unwrap();
    set_mode(&long_legacy, 0o700);
    assert!(matches!(
        HostServicePaths::current(namespace, &long_legacy_root, &cache),
        Err(EndpointError::SocketPathTooLong)
    ));
    drop(durable_lock);

    // A held legacy endpoint would win, but the durable candidate is over capacity.
    let root = TestDir::new();
    let long_cache = root.join(&"c".repeat(80));
    fs::create_dir(&long_cache).unwrap();
    set_mode(&long_cache, 0o700);
    let long_durable = long_cache.join("mh").join(&name);
    fs::create_dir_all(&long_durable).unwrap();
    set_mode(&long_durable, 0o700);
    let temporary = root.create_dir("tmp");
    let legacy = temporary.join(&name);
    fs::create_dir(&legacy).unwrap();
    set_mode(&legacy, 0o700);
    let legacy_lock = hold_lock(&legacy.join("l"));
    assert!(matches!(
        HostServicePaths::current(namespace, &temporary, &long_cache),
        Err(EndpointError::SocketPathTooLong)
    ));
    drop(legacy_lock);
}
