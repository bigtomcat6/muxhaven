"""Bounded private user-operated help and PTY evidence, with owned-handle cleanup."""
import base64
import errno
import fcntl
import json
import os
import pty
import select
import selectors
import subprocess
import termios
import time
import tty
from typing import Callable

from private_io import open_private, write_json


def reap(process):
    if process.poll() is None:
        process.terminate()
    try:
        return process.wait(timeout=1)
    except subprocess.TimeoutExpired:
        process.kill()
        return process.wait(timeout=1)


def finish(process, report):
    if process is None:
        return
    try:
        if report["reason"] == "EOF":
            try:
                report["exit"] = process.wait(timeout=1)
                return
            except subprocess.TimeoutExpired:
                report["reason"] = "exit timeout"
        report["exit"] = reap(process)
    except (OSError, subprocess.TimeoutExpired):
        report["cleanup_failed"] = True


def capture_help(argv, *, root, env, spawn: Callable = subprocess.Popen, byte_limit=256 * 1024, duration: float = 5):
    report = {"reason": "launch failed", "bytes": 0, "exit": None, "cleanup_failed": False}
    process = None
    try:
        with open_private(root / "raw/help.bin") as file:
            process = spawn(argv, cwd=str(root / "work"), env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, close_fds=True)
            assert process.stdout is not None
            deadline = time.monotonic() + duration
            report["reason"] = "time limit"
            with selectors.DefaultSelector() as selector:
                selector.register(process.stdout, selectors.EVENT_READ)
                while time.monotonic() < deadline:
                    if not selector.select(timeout=0.05):
                        continue
                    data = os.read(process.stdout.fileno(), min(65536, byte_limit - report["bytes"]))
                    if not data:
                        report["reason"] = "EOF"
                        break
                    file.write(data)
                    report["bytes"] += len(data)
                    if report["bytes"] >= byte_limit:
                        report["reason"] = "byte limit"
                        break
    except KeyboardInterrupt:
        report["reason"] = "interrupted"
    except (OSError, ValueError):
        report["reason"] = "capture failed"
    finally:
        finish(process, report)
        if process is not None and process.stdout is not None:
            process.stdout.close()
        write_json(root / "help.json", report)
    return 0 if report["reason"] == "EOF" and report["exit"] == 0 and not report["cleanup_failed"] else 1


class OSC9:
    """Retain complete ESC ] 9 ; sequences only; never interpret their text as status."""
    def __init__(self, file, sequence_limit=65536, file_limit=1024 * 1024):
        self.file, self.sequence_limit, self.file_limit = file, sequence_limit, file_limit
        self.pending = bytearray()
        self.inside = self.escape = self.dropping = False
        self.count = self.oversized = self.bytes = 0
        self.limited = False

    def feed(self, data):
        for byte in data:
            if not self.inside:
                if self.escape and byte == 93:
                    self.inside = True
                    self.pending = bytearray(b"\x1b]")
                    self.escape = False
                else:
                    self.escape = byte == 27
                continue
            ended = byte == 7 or (self.escape and byte == 92)
            if not self.dropping:
                self.pending.append(byte)
                if len(self.pending) > self.sequence_limit:
                    self.pending.clear()
                    self.dropping = True
                    self.oversized += 1
            self.escape = byte == 27
            if ended:
                if not self.dropping and self.pending.startswith(b"\x1b]9;") and not self.limited:
                    frame = (json.dumps({"time": time.time(), "sequence_base64":
                              base64.b64encode(self.pending).decode("ascii")}) + "\n").encode()
                    if self.bytes + len(frame) > self.file_limit:
                        self.limited = True
                    else:
                        self.file.write(frame)
                        self.bytes += len(frame)
                        self.count += 1
                self.pending.clear()
                self.inside = self.escape = self.dropping = False


def controlling_tty():
    # This mode is single-threaded; setsid is performed by Popen before this hook.
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def capture_approvals(argv, *, root, env, spawn: Callable = subprocess.Popen, input_fd=0, output_fd=1,
                      byte_limit=32 * 1024 * 1024, duration: float = 900):
    report = {"reason": "launch failed", "bytes": 0, "exit": None, "cleanup_failed": False}
    process = None
    master = slave = None
    attributes = None
    flags = {}
    osc = None
    try:
        if not os.isatty(input_fd):
            raise ValueError("Interactive terminal required")
        with open_private(root / "raw/pty.bin") as raw, open_private(root / "raw/osc9.jsonl") as events:
            osc = OSC9(events)
            master, slave = pty.openpty()
            size = fcntl.ioctl(input_fd, termios.TIOCGWINSZ, b"\0" * 8)
            fcntl.ioctl(slave, termios.TIOCSWINSZ, size)
            attributes = termios.tcgetattr(input_fd)
            # stdin/stdout may share one open-file description; snapshot both first.
            flags = {fd: fcntl.fcntl(fd, fcntl.F_GETFL) for fd in (input_fd, output_fd)}
            for fd in flags:
                os.set_blocking(fd, False)
            os.set_blocking(master, False)
            tty.setraw(input_fd)
            process = spawn(argv, cwd=str(root / "work"), env=env, stdin=slave, stdout=slave,
                            stderr=slave, close_fds=True, start_new_session=True,
                            preexec_fn=controlling_tty)
            os.close(slave)
            slave = None
            deadline = time.monotonic() + duration
            incoming, display = bytearray(), bytearray()
            eof = False
            report["reason"] = "time limit"
            while time.monotonic() < deadline:
                if eof and not display:
                    report["reason"] = "EOF"
                    break
                reads = ([] if eof or len(display) >= 65536 else [master])
                if not eof and len(incoming) < 65536:
                    reads.append(input_fd)
                writes = ([master] if incoming and not eof else []) + ([output_fd] if display else [])
                readable, writable, _ = select.select(reads, writes, [], 0.05)
                if master in readable:
                    try:
                        data = os.read(master, min(65536 - len(display), byte_limit - report["bytes"]))
                    except OSError as error:
                        if error.errno != errno.EIO:
                            raise
                        data = b""
                    if not data:
                        eof = True
                    else:
                        raw.write(data)
                        osc.feed(data)
                        report["bytes"] += len(data)
                        display.extend(data)
                        if report["bytes"] >= byte_limit:
                            report["reason"] = "byte limit"
                            break
                if input_fd in readable and not eof:
                    data = os.read(input_fd, 65536 - len(incoming))
                    if not data:
                        report["reason"] = "input disconnected"
                        break
                    incoming.extend(data)
                for fd, buffer in ((master, incoming), (output_fd, display)):
                    if fd in writable:
                        try:
                            count = os.write(fd, buffer)
                            del buffer[:count]
                        except BlockingIOError:
                            pass
    except KeyboardInterrupt:
        report["reason"] = "interrupted"
    except (OSError, ValueError, termios.error):
        report["reason"] = "capture failed"
    finally:
        finish(process, report)
        for fd in (slave, master):
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    report["cleanup_failed"] = True
        try:
            if attributes is not None:
                termios.tcsetattr(input_fd, termios.TCSANOW, attributes)
        except (OSError, termios.error):
            report["cleanup_failed"] = True
        for fd, value in flags.items():
            try:
                fcntl.fcntl(fd, fcntl.F_SETFL, value)
            except OSError:
                report["cleanup_failed"] = True
        if osc is not None:
            report.update(osc9_count=osc.count, osc9_oversized=osc.oversized,
                          osc9_limited=osc.limited, osc9_incomplete=osc.inside)
        write_json(root / "pty.json", report)
    return 0 if report["reason"] == "EOF" and report["exit"] == 0 and not report["cleanup_failed"] else 1
