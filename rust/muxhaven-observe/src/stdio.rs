use std::os::fd::RawFd;
use std::time::{Duration, Instant};

use crate::fdio::{self, IoError};
use crate::ssh_wire::{self, MAX_BODY_BYTES};

/// Idle connections wait longer for the first byte; a partly delivered frame
/// must finish within the shorter transfer budget.
pub const IDLE_LIMIT: Duration = Duration::from_secs(120);
pub const TRANSFER_LIMIT: Duration = Duration::from_secs(8);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameReadError {
    Timeout,
    Malformed,
    Io,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameWriteError {
    Timeout,
    Io,
}

pub fn read_frame(
    input: RawFd,
    idle_limit: Duration,
    transfer_limit: Duration,
) -> Result<Option<Vec<u8>>, FrameReadError> {
    let first = match fdio::read_exactly(input, 1, Instant::now() + idle_limit, true) {
        Ok(Some(first)) => first,
        Ok(None) => return Ok(None),
        Err(IoError::Timeout) => return Err(FrameReadError::Timeout),
        Err(IoError::Failed) => return Err(FrameReadError::Io),
    };
    let deadline = Instant::now() + transfer_limit;
    let rest = fdio::read_exactly(input, 3, deadline, false)
        .map_err(|error| match error {
            IoError::Timeout => FrameReadError::Timeout,
            IoError::Failed => FrameReadError::Malformed,
        })?
        .ok_or(FrameReadError::Malformed)?;
    let mut header = first;
    header.extend_from_slice(&rest);
    let count = ssh_wire::body_length(&header).map_err(|_| FrameReadError::Malformed)?;
    let body = fdio::read_exactly(input, count, deadline, false)
        .map_err(|error| match error {
            IoError::Timeout => FrameReadError::Timeout,
            IoError::Failed => FrameReadError::Malformed,
        })?
        .ok_or(FrameReadError::Malformed)?;
    header.extend_from_slice(&body);
    Ok(Some(header))
}

pub fn write_frame(output: RawFd, frame: &[u8], timeout: Duration) -> Result<(), FrameWriteError> {
    // Bound a reader that stops draining; the descriptor stays nonblocking.
    let flags = unsafe { libc::fcntl(output, libc::F_GETFL) };
    if flags < 0 || unsafe { libc::fcntl(output, libc::F_SETFL, flags | libc::O_NONBLOCK) } != 0 {
        return Err(FrameWriteError::Io);
    }
    fdio::write_all(output, frame, Instant::now() + timeout).map_err(|error| match error {
        IoError::Timeout => FrameWriteError::Timeout,
        IoError::Failed => FrameWriteError::Io,
    })
}

pub fn max_body() -> usize {
    MAX_BODY_BYTES
}
