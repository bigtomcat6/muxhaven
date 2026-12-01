use std::ffi::{CStr, CString};
use std::fs;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};
use std::time::Instant;

use crate::fdio::{self, IoError};
use crate::host_wire;

pub const PRODUCTION_NAMESPACE: &str = "org.muxhaven.local.app";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EndpointError {
    UnsafeDirectory,
    SocketPathTooLong,
    UnsupportedPlatform,
    Io,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LockState {
    Idle,
    Held,
    Unknown,
}

/// `HostServicePaths` scoped to one already-validated private runtime directory.
#[derive(Clone, Debug)]
pub struct HostServicePaths {
    pub directory: PathBuf,
    pub socket: PathBuf,
}

impl HostServicePaths {
    fn from_directory(directory: PathBuf) -> Result<Self, EndpointError> {
        let socket = directory.join("c");
        validate_socket_path(&socket)?;
        Ok(Self { directory, socket })
    }

    /// The running production singleton, matching `HostServicePaths.current`.
    pub fn current_production() -> Result<Self, EndpointError> {
        let cache_root = confstr_root(libc::_CS_DARWIN_USER_CACHE_DIR)?;
        let temporary_base = confstr_root(libc::_CS_DARWIN_USER_TEMP_DIR)?;
        Self::current(PRODUCTION_NAMESPACE, &temporary_base, &cache_root)
    }

    pub(crate) fn current(
        namespace: &str,
        temporary_base: &Path,
        cache_root: &Path,
    ) -> Result<Self, EndpointError> {
        validate_namespace(namespace)?;
        let canonical_cache =
            fs::canonicalize(cache_root).map_err(|_| EndpointError::UnsafeDirectory)?;
        let primary_base = canonical_cache.join("mh");
        let name = directory_name(namespace);
        let durable = existing_directory(&primary_base.join(&name))?;
        let temporary = existing_directory(&temporary_base.join(&name))?;
        if durable.is_some() || temporary.is_some() {
            let primary_directory = durable.clone().unwrap_or_else(|| primary_base.join(&name));
            let primary = Self::from_directory(primary_directory)?;
            let companion = match temporary {
                Some(directory) => Some(Self::from_directory(directory)?),
                None => None,
            };
            if let Some(companion) = companion {
                match lock_state(&primary) {
                    LockState::Held => return Ok(primary),
                    LockState::Unknown => return Err(EndpointError::UnsafeDirectory),
                    LockState::Idle => match lock_state(&companion) {
                        LockState::Held => return Ok(companion),
                        LockState::Unknown => return Err(EndpointError::UnsafeDirectory),
                        LockState::Idle => return Ok(primary),
                    },
                }
            }
            return match lock_state(&primary) {
                LockState::Held | LockState::Idle => Ok(primary),
                LockState::Unknown => Err(EndpointError::UnsafeDirectory),
            };
        }
        // Neither endpoint exists: prepare only the private durable directories.
        let base = prepare_directory(&primary_base)?;
        let requested = base.join(&name);
        validate_socket_path(&requested.join("c"))?;
        let directory = prepare_directory(&requested)?;
        Self::from_directory(directory)
    }

    #[cfg(test)]
    pub(crate) fn for_test(directory: PathBuf) -> Self {
        Self::try_for_test(directory).expect("test directory")
    }

    #[cfg(test)]
    pub(crate) fn try_for_test(directory: PathBuf) -> Result<Self, EndpointError> {
        Self::from_directory(directory)
    }
}

fn confstr_root(name: libc::c_int) -> Result<PathBuf, EndpointError> {
    let mut buffer = [0 as libc::c_char; 4_096];
    let size = unsafe { libc::confstr(name, buffer.as_mut_ptr(), buffer.len()) };
    if size <= 1 || size > buffer.len() {
        return Err(EndpointError::UnsupportedPlatform);
    }
    let path = unsafe { CStr::from_ptr(buffer.as_ptr()) }
        .to_str()
        .map_err(|_| EndpointError::UnsafeDirectory)?;
    if !path.starts_with('/') || path.as_bytes().contains(&0) {
        return Err(EndpointError::UnsafeDirectory);
    }
    Ok(PathBuf::from(path))
}

fn validate_namespace(namespace: &str) -> Result<(), EndpointError> {
    if namespace.is_empty() || namespace.len() > 150 {
        return Err(EndpointError::UnsafeDirectory);
    }
    if !namespace
        .bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
    {
        return Err(EndpointError::UnsafeDirectory);
    }
    Ok(())
}

pub(crate) fn directory_name(namespace: &str) -> String {
    let mut hash: u64 = 14_695_981_039_346_656_037;
    for byte in namespace.bytes() {
        hash = (hash ^ u64::from(byte)).wrapping_mul(1_099_511_628_211);
    }
    format!("mh-{hash:x}")
}

fn validate_socket_path(url: &Path) -> Result<(), EndpointError> {
    let bytes = url.as_os_str().as_bytes();
    if bytes.len() + 1 > 104 {
        return Err(EndpointError::SocketPathTooLong);
    }
    Ok(())
}

fn existing_directory(url: &Path) -> Result<Option<PathBuf>, EndpointError> {
    let info = match lstat(url) {
        Ok(info) => info,
        Err(error) if error.raw_os_error() == Some(libc::ENOENT) => return Ok(None),
        Err(_) => return Err(EndpointError::UnsafeDirectory),
    };
    if info.st_mode & libc::S_IFMT != libc::S_IFDIR {
        return Err(EndpointError::UnsafeDirectory);
    }
    let directory = IngressDirectory::open(url, false)?;
    Ok(Some(directory.url.clone()))
}

fn prepare_directory(url: &Path) -> Result<PathBuf, EndpointError> {
    Ok(IngressDirectory::open(url, true)?.url.clone())
}

/// One validated private runtime directory. Mirrors `IngressDirectory`:
/// canonical no-follow descriptor traversal, owners, modes and final identity.
pub struct IngressDirectory {
    fd: OwnedFd,
    pub url: PathBuf,
}

impl IngressDirectory {
    pub fn open(requested: &Path, create: bool) -> Result<Self, EndpointError> {
        let bytes = requested.as_os_str().as_bytes();
        if !requested.is_absolute() || bytes.contains(&0) || requested == Path::new("/") {
            return Err(EndpointError::UnsafeDirectory);
        }
        let file_name = requested
            .file_name()
            .ok_or(EndpointError::UnsafeDirectory)?
            .to_os_string();
        if file_name.is_empty() || file_name == "." || file_name == ".." {
            return Err(EndpointError::UnsafeDirectory);
        }
        let parent = requested.parent().ok_or(EndpointError::UnsafeDirectory)?;

        // Resolve only the two root-owned system aliases; every other parent
        // symlink is refused before canonicalization.
        let mut prefix = PathBuf::from("/");
        for component in parent.components() {
            let Component::Normal(part) = component else {
                continue;
            };
            prefix.push(part);
            let info = lstat(&prefix).map_err(|_| EndpointError::UnsafeDirectory)?;
            if info.st_mode & libc::S_IFMT == libc::S_IFLNK
                && (info.st_uid != 0
                    || (prefix != Path::new("/var") && prefix != Path::new("/tmp")))
            {
                return Err(EndpointError::UnsafeDirectory);
            }
        }

        let canonical_parent =
            fs::canonicalize(parent).map_err(|_| EndpointError::UnsafeDirectory)?;
        let mut current = open_root()?;
        for component in canonical_parent.components() {
            let Component::Normal(part) = component else {
                continue;
            };
            let part = CString::new(part.as_bytes()).map_err(|_| EndpointError::UnsafeDirectory)?;
            let next = unsafe {
                libc::openat(
                    current.as_raw_fd(),
                    part.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if next < 0 {
                return Err(EndpointError::UnsafeDirectory);
            }
            let next = unsafe { OwnedFd::from_raw_fd(next) };
            let info = fstat(next.as_raw_fd()).map_err(|_| EndpointError::UnsafeDirectory)?;
            let sticky_root = info.st_uid == 0 && info.st_mode & libc::S_ISVTX != 0;
            if !(info.st_uid == 0 || info.st_uid == unsafe { libc::geteuid() })
                || (info.st_mode & 0o022 != 0 && !sticky_root)
            {
                return Err(EndpointError::UnsafeDirectory);
            }
            current = next;
        }

        let name =
            CString::new(file_name.as_bytes()).map_err(|_| EndpointError::UnsafeDirectory)?;
        if create {
            let result = unsafe { libc::mkdirat(current.as_raw_fd(), name.as_ptr(), 0o700) };
            if result != 0 && io::Error::last_os_error().raw_os_error() != Some(libc::EEXIST) {
                return Err(EndpointError::UnsafeDirectory);
            }
        }
        let before = fstatat(current.as_raw_fd(), &name, libc::AT_SYMLINK_NOFOLLOW)
            .map_err(|_| EndpointError::UnsafeDirectory)?;
        if before.st_mode & libc::S_IFMT != libc::S_IFDIR
            || before.st_uid != unsafe { libc::geteuid() }
            || before.st_mode & 0o7777 != 0o700
        {
            return Err(EndpointError::UnsafeDirectory);
        }
        let opened = unsafe {
            libc::openat(
                current.as_raw_fd(),
                name.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            )
        };
        if opened < 0 {
            return Err(EndpointError::UnsafeDirectory);
        }
        let opened = unsafe { OwnedFd::from_raw_fd(opened) };
        let after = fstat(opened.as_raw_fd()).map_err(|_| EndpointError::UnsafeDirectory)?;
        if after.st_dev != before.st_dev
            || after.st_ino != before.st_ino
            || after.st_uid != unsafe { libc::geteuid() }
            || after.st_mode & 0o7777 != 0o700
        {
            return Err(EndpointError::UnsafeDirectory);
        }
        Ok(Self {
            fd: opened,
            url: canonical_parent.join(&file_name),
        })
    }
}

fn open_root() -> Result<OwnedFd, EndpointError> {
    let fd = unsafe {
        libc::open(
            c"/".as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(EndpointError::UnsafeDirectory);
    }
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn lstat(path: &Path) -> io::Result<libc::stat> {
    let path = CString::new(path.as_os_str().as_bytes())
        .map_err(|_| io::Error::from_raw_os_error(libc::EINVAL))?;
    let mut info = unsafe { std::mem::zeroed::<libc::stat>() };
    let result = unsafe { libc::lstat(path.as_ptr(), &mut info) };
    if result < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(info)
}

fn fstat(fd: RawFd) -> io::Result<libc::stat> {
    let mut info = unsafe { std::mem::zeroed::<libc::stat>() };
    let result = unsafe { libc::fstat(fd, &mut info) };
    if result < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(info)
}

fn fstatat(fd: RawFd, name: &CStr, flags: libc::c_int) -> io::Result<libc::stat> {
    let mut info = unsafe { std::mem::zeroed::<libc::stat>() };
    let result = unsafe { libc::fstatat(fd, name.as_ptr(), &mut info, flags) };
    if result < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(info)
}

/// Non-creating observation; never repairs or removes an existing lock entry.
pub fn lock_state(paths: &HostServicePaths) -> LockState {
    if !paths.directory.exists() {
        return LockState::Idle;
    }
    let directory = match IngressDirectory::open(&paths.directory, false) {
        Ok(directory) => directory,
        Err(_) => return LockState::Unknown,
    };
    let name = c"l";
    let descriptor = unsafe {
        libc::openat(
            directory.fd.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDWR | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if descriptor < 0 {
        return if io::Error::last_os_error().raw_os_error() == Some(libc::ENOENT) {
            LockState::Idle
        } else {
            LockState::Unknown
        };
    }
    let descriptor = unsafe { OwnedFd::from_raw_fd(descriptor) };
    let info = match fstat(descriptor.as_raw_fd()) {
        Ok(info) => info,
        Err(_) => return LockState::Unknown,
    };
    if info.st_mode & libc::S_IFMT != libc::S_IFREG
        || info.st_uid != unsafe { libc::geteuid() }
        || info.st_mode & 0o7777 != 0o600
    {
        return LockState::Unknown;
    }
    if unsafe { libc::flock(descriptor.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
        return LockState::Idle;
    }
    match io::Error::last_os_error().raw_os_error() {
        Some(code) if code == libc::EWOULDBLOCK || code == libc::EAGAIN => LockState::Held,
        _ => LockState::Unknown,
    }
}

/// One connected Host socket; owns its descriptor and never outlives the bridge.
pub struct HostConnection {
    fd: OwnedFd,
}

impl HostConnection {
    pub fn connect(paths: &HostServicePaths, deadline: Instant) -> Result<Self, IoError> {
        let directory =
            IngressDirectory::open(&paths.directory, false).map_err(|_| IoError::Failed)?;
        let name = c"c";
        let info = fstatat(directory.fd.as_raw_fd(), name, libc::AT_SYMLINK_NOFOLLOW)
            .map_err(|_| IoError::Failed)?;
        if info.st_mode & libc::S_IFMT != libc::S_IFSOCK
            || info.st_uid != unsafe { libc::geteuid() }
            || info.st_mode & 0o777 != 0o600
        {
            return Err(IoError::Failed);
        }

        let descriptor = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0) };
        if descriptor < 0 {
            return Err(IoError::Failed);
        }
        let descriptor = unsafe { OwnedFd::from_raw_fd(descriptor) };
        unsafe {
            libc::fcntl(descriptor.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC);
        }
        let yes: libc::c_int = 1;
        unsafe {
            libc::setsockopt(
                descriptor.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_NOSIGPIPE,
                (&yes as *const libc::c_int).cast(),
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            );
        }
        let timeout = libc::timeval {
            tv_sec: 5,
            tv_usec: 0,
        };
        unsafe {
            libc::setsockopt(
                descriptor.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_SNDTIMEO,
                (&timeout as *const libc::timeval).cast(),
                std::mem::size_of::<libc::timeval>() as libc::socklen_t,
            );
        }

        let address = socket_address(&paths.socket)?;
        connect_socket(descriptor.as_raw_fd(), &address, deadline)?;

        let mut uid: libc::uid_t = 0;
        let mut gid: libc::gid_t = 0;
        let peer_ok = unsafe { libc::getpeereid(descriptor.as_raw_fd(), &mut uid, &mut gid) };
        if peer_ok != 0 || uid != unsafe { libc::geteuid() } {
            return Err(IoError::Failed);
        }
        Ok(Self { fd: descriptor })
    }

    pub fn send(&self, frame: &[u8], deadline: Instant) -> Result<(), IoError> {
        fdio::send_all(self.fd.as_raw_fd(), frame, deadline)
    }

    pub fn read_frame(&self, deadline: Instant) -> Result<Vec<u8>, IoError> {
        let header =
            fdio::read_exactly(self.fd.as_raw_fd(), 4, deadline, false)?.ok_or(IoError::Failed)?;
        let count = host_wire::response_body_length(&header).map_err(|_| IoError::Failed)?;
        let body = fdio::read_exactly(self.fd.as_raw_fd(), count, deadline, false)?
            .ok_or(IoError::Failed)?;
        Ok(body)
    }

    /// Detects an already-closed peer before returning a cached hello.
    pub fn is_healthy(&self) -> bool {
        let mut descriptor = libc::pollfd {
            fd: self.fd.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        let result = unsafe { libc::poll(&mut descriptor, 1, 0) };
        if result < 0 {
            return io::Error::last_os_error().kind() == io::ErrorKind::Interrupted;
        }
        if descriptor.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
            return false;
        }
        if descriptor.revents & libc::POLLIN != 0 {
            let mut byte = 0u8;
            loop {
                let peeked = unsafe {
                    libc::recv(
                        self.fd.as_raw_fd(),
                        (&mut byte as *mut u8).cast(),
                        1,
                        libc::MSG_PEEK | libc::MSG_DONTWAIT,
                    )
                };
                if peeked > 0 {
                    return true;
                }
                if peeked == 0 {
                    return false;
                }
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return error.kind() == io::ErrorKind::WouldBlock;
            }
        }
        true
    }
}

fn connect_socket(
    descriptor: RawFd,
    address: &libc::sockaddr_un,
    deadline: Instant,
) -> Result<(), IoError> {
    let flags = unsafe { libc::fcntl(descriptor, libc::F_GETFL) };
    if flags < 0 {
        return Err(IoError::Failed);
    }
    if unsafe { libc::fcntl(descriptor, libc::F_SETFL, flags | libc::O_NONBLOCK) } != 0 {
        return Err(IoError::Failed);
    }
    let result = unsafe {
        libc::connect(
            descriptor,
            (address as *const libc::sockaddr_un).cast(),
            std::mem::size_of::<libc::sockaddr_un>() as libc::socklen_t,
        )
    };
    if result != 0 {
        let error = io::Error::last_os_error();
        let pending = matches!(
            error.raw_os_error(),
            Some(libc::EINPROGRESS) | Some(libc::EAGAIN)
        );
        if !pending {
            return Err(IoError::Failed);
        }
        fdio::wait(descriptor, libc::POLLOUT, deadline)?;
        let mut socket_error: libc::c_int = 0;
        let mut length = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
        let result = unsafe {
            libc::getsockopt(
                descriptor,
                libc::SOL_SOCKET,
                libc::SO_ERROR,
                (&mut socket_error as *mut libc::c_int).cast(),
                &mut length,
            )
        };
        if result != 0 || socket_error != 0 {
            return Err(IoError::Failed);
        }
    }
    if unsafe { libc::fcntl(descriptor, libc::F_SETFL, flags) } != 0 {
        return Err(IoError::Failed);
    }
    Ok(())
}

fn socket_address(path: &Path) -> Result<libc::sockaddr_un, IoError> {
    validate_socket_path(path).map_err(|_| IoError::Failed)?;
    let mut address = unsafe { std::mem::zeroed::<libc::sockaddr_un>() };
    address.sun_family = libc::AF_UNIX as libc::sa_family_t;
    address.sun_len = std::mem::size_of::<libc::sockaddr_un>() as u8;
    let bytes = path.as_os_str().as_bytes();
    for (index, byte) in bytes.iter().copied().enumerate() {
        address.sun_path[index] = byte as libc::c_char;
    }
    Ok(address)
}
