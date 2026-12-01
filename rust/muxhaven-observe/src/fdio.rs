use std::io;
use std::os::fd::RawFd;
use std::time::Instant;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IoError {
    Timeout,
    Failed,
}

pub fn wait(fd: RawFd, events: libc::c_short, deadline: Instant) -> Result<(), IoError> {
    loop {
        let now = Instant::now();
        if now >= deadline {
            return Err(IoError::Timeout);
        }
        let remaining = deadline.saturating_duration_since(now);
        let millis = (remaining.as_secs_f64() * 1_000.0 + 1.0).min(i32::MAX as f64) as i32;
        let mut descriptor = libc::pollfd {
            fd,
            events,
            revents: 0,
        };
        let result = unsafe { libc::poll(&mut descriptor, 1, millis.max(1)) };
        if result < 0 {
            if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(IoError::Failed);
        }
        if result == 0 {
            continue;
        }
        if descriptor.revents & (events | libc::POLLHUP) != 0 {
            return Ok(());
        }
        return Err(IoError::Failed);
    }
}

/// Reads exactly `count` bytes. `Ok(None)` is only a clean EOF before the first
/// byte and only when `allow_eof` is set; any partial read is a failure.
pub fn read_exactly(
    fd: RawFd,
    count: usize,
    deadline: Instant,
    allow_eof: bool,
) -> Result<Option<Vec<u8>>, IoError> {
    let mut result = Vec::with_capacity(count.min(65_536));
    let mut buffer = [0u8; 65_536];
    while result.len() < count {
        wait(fd, libc::POLLIN, deadline)?;
        let wanted = buffer.len().min(count - result.len());
        let received = unsafe { libc::read(fd, buffer.as_mut_ptr().cast(), wanted) };
        if received < 0 {
            if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(IoError::Failed);
        }
        if received == 0 {
            if result.is_empty() && allow_eof {
                return Ok(None);
            }
            return Err(IoError::Failed);
        }
        result.extend_from_slice(&buffer[..received as usize]);
    }
    Ok(Some(result))
}

pub fn write_all(fd: RawFd, bytes: &[u8], deadline: Instant) -> Result<(), IoError> {
    let mut offset = 0;
    while offset < bytes.len() {
        wait(fd, libc::POLLOUT, deadline)?;
        let sent = unsafe {
            libc::write(
                fd,
                bytes[offset..].as_ptr().cast(),
                (bytes.len() - offset).min(65_536),
            )
        };
        if sent < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted
                || error.kind() == io::ErrorKind::WouldBlock
            {
                continue;
            }
            return Err(IoError::Failed);
        }
        if sent == 0 {
            return Err(IoError::Failed);
        }
        offset += sent as usize;
    }
    Ok(())
}

/// Socket send wrapper so `SO_NOSIGPIPE` applies instead of process SIGPIPE.
pub fn send_all(fd: RawFd, bytes: &[u8], deadline: Instant) -> Result<(), IoError> {
    let mut offset = 0;
    while offset < bytes.len() {
        wait(fd, libc::POLLOUT, deadline)?;
        let sent = unsafe {
            libc::send(
                fd,
                bytes[offset..].as_ptr().cast(),
                (bytes.len() - offset).min(65_536),
                0,
            )
        };
        if sent < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted
                || error.kind() == io::ErrorKind::WouldBlock
            {
                continue;
            }
            return Err(IoError::Failed);
        }
        if sent == 0 {
            return Err(IoError::Failed);
        }
        offset += sent as usize;
    }
    Ok(())
}
