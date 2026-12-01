use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::time::Instant;

use crate::ssh_wire::{self, MAX_BODY_BYTES};
use crate::stdio::{FrameReadError, FrameWriteError, read_frame, write_frame};

struct Pipe {
    read: OwnedFd,
    write: OwnedFd,
}

impl Pipe {
    fn new() -> Self {
        let mut fds = [0 as RawFd; 2];
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        Self {
            read: unsafe { OwnedFd::from_raw_fd(fds[0]) },
            write: unsafe { OwnedFd::from_raw_fd(fds[1]) },
        }
    }
}

fn read_fd(pipe: &Pipe) -> RawFd {
    use std::os::fd::AsRawFd;
    pipe.read.as_raw_fd()
}

fn write_fd(pipe: &Pipe) -> RawFd {
    use std::os::fd::AsRawFd;
    pipe.write.as_raw_fd()
}

fn write_bytes(fd: RawFd, bytes: &[u8]) {
    let written = unsafe { libc::write(fd, bytes.as_ptr().cast(), bytes.len()) };
    assert_eq!(written as usize, bytes.len());
}

fn close_write(pipe: Pipe) -> OwnedFd {
    let Pipe { read, write } = pipe;
    drop(write);
    read
}

#[test]
fn clean_eof_before_a_frame_is_silent() {
    let pipe = Pipe::new();
    let read = close_write(pipe);
    let result = read_frame(
        read.as_raw_fd(),
        std::time::Duration::from_millis(100),
        std::time::Duration::from_millis(100),
    );
    assert_eq!(result, Ok(None));
}

#[test]
fn truncated_and_oversized_headers_are_malformed() {
    for bytes in [vec![0u8, 16], vec![0, 16, 0, 1], vec![0, 0, 0, 0]] {
        let pipe = Pipe::new();
        write_bytes(write_fd(&pipe), &bytes);
        let read = close_write(pipe);
        let result = read_frame(
            read.as_raw_fd(),
            std::time::Duration::from_millis(100),
            std::time::Duration::from_millis(100),
        );
        assert_eq!(result, Err(FrameReadError::Malformed), "{bytes:?}");
    }
}

#[test]
fn partial_frame_has_a_hard_deadline() {
    let pipe = Pipe::new();
    write_bytes(write_fd(&pipe), &[0]);
    let start = Instant::now();
    let result = read_frame(
        read_fd(&pipe),
        std::time::Duration::from_millis(100),
        std::time::Duration::from_millis(50),
    );
    assert_eq!(result, Err(FrameReadError::Timeout));
    assert!(start.elapsed() < std::time::Duration::from_secs(2));
}

#[test]
fn slow_consumer_cannot_accumulate_responses() {
    let pipe = Pipe::new();
    let frame = vec![65u8; MAX_BODY_BYTES];
    let start = Instant::now();
    let result = write_frame(
        write_fd(&pipe),
        &frame,
        std::time::Duration::from_millis(50),
    );
    assert_eq!(result, Err(FrameWriteError::Timeout));
    assert!(start.elapsed() < std::time::Duration::from_secs(2));
}

#[test]
fn frames_round_trip_without_extra_output() {
    let pipe = Pipe::new();
    let body = ssh_wire::encode_frame(br#"{"version":1}"#);
    write_frame(
        write_fd(&pipe),
        &body,
        std::time::Duration::from_millis(100),
    )
    .unwrap();
    let read = close_write(pipe);
    let frame = read_frame(
        read.as_raw_fd(),
        std::time::Duration::from_millis(100),
        std::time::Duration::from_millis(100),
    )
    .unwrap()
    .unwrap();
    assert_eq!(frame, body);
    assert_eq!(
        read_frame(
            read.as_raw_fd(),
            std::time::Duration::from_millis(100),
            std::time::Duration::from_millis(100),
        ),
        Ok(None)
    );
}

#[test]
fn body_bounds_match_the_ssh_wire() {
    assert!(ssh_wire::body_length(&[0, 0, 0, 0]).is_err());
    assert!(ssh_wire::body_length(&[0, 16, 0, 1]).is_err());
    assert_eq!(ssh_wire::body_length(&[0, 16, 0, 0]).unwrap(), 1_048_576);
}
