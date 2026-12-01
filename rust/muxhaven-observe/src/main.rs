use std::os::fd::RawFd;

use libc::{SIG_IGN, SIGPIPE, STDERR_FILENO, STDIN_FILENO, STDOUT_FILENO};

use muxhaven_observe::stdio::{IDLE_LIMIT, TRANSFER_LIMIT, read_frame, write_frame};
use muxhaven_observe::{Body, Bridge, HostServicePaths, Request};

fn main() {
    // Matches the Swift helper: broken pipes are an error return, not a crash.
    unsafe {
        libc::signal(SIGPIPE, SIG_IGN);
    }
    if std::env::args_os().len() != 1 {
        fail();
        return;
    }
    let paths = match HostServicePaths::current_production() {
        Ok(paths) => paths,
        Err(_) => {
            fail();
            return;
        }
    };
    if serve(Bridge::new(paths), STDIN_FILENO, STDOUT_FILENO).is_err() {
        fail();
    }
}

fn serve(mut bridge: Bridge, input: RawFd, output: RawFd) -> Result<(), ()> {
    while let Some(frame) = read_frame(input, IDLE_LIMIT, TRANSFER_LIMIT).map_err(|_| ())? {
        let request = Request::decode_body(frame.get(4..).ok_or(())?).map_err(|_| ())?;
        let response = bridge.respond(&request);
        let frame = response.to_frame().map_err(|_| ())?;
        write_frame(output, &frame, TRANSFER_LIMIT).map_err(|_| ())?;
        if matches!(response.body, Body::Failure(_)) {
            break;
        }
    }
    bridge.close();
    Ok(())
}

fn fail() {
    // Never print remote payloads, decoder errors or terminal text.
    let _ = unsafe {
        libc::write(
            STDERR_FILENO,
            "muxhaven-observe: observation unavailable\n"
                .as_ptr()
                .cast(),
            "muxhaven-observe: observation unavailable\n".len(),
        )
    };
}

#[cfg(test)]
mod main_tests;
