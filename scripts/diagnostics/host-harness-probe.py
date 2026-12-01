#!/usr/bin/env python3
"""Diagnose an already running Host; never print terminal output or credentials.

Creates temporary sessions, then ends/forgets only sessions in its private
temporary working directory. The real probe starts OpenCode without a prompt;
--controlled-only restricts execution to private fake harnesses. The helper
does not edit shell dotfiles or MuxHaven preferences, or stop the Host/existing
sessions. Real tools can update their usual state during normal startup.
Real created=true proves discovery and PTY allocation, not tool execution;
controlled harness_executed=true records actual fake executable invocation.
temporary_sessions_cleaned covers Host sessions only; detached CLI daemons
may persist. It does not certify cleanup of every tool process.
"""
import argparse
import ctypes
import json
import os
from pathlib import Path
import pwd
import shlex
import shutil
import socket
import stat
import struct
import subprocess
import tempfile
import threading
import time
import uuid


class Client:
    def __init__(self):
        value = 14695981039346656037
        for byte in b"org.muxhaven.local.app":
            value = ((value ^ byte) * 1099511628211) & ((1 << 64) - 1)
        bases = [Path(tempfile.gettempdir())]
        result = subprocess.run(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"],
                                capture_output=True, text=True, check=True)
        bases.append(Path(result.stdout.strip()))
        candidates = {str(base.resolve() / ("mh-%x" % value) / "c") for base in bases}
        paths = []
        for candidate in candidates:
            path = Path(candidate)
            try:
                folder, entry = path.parent.lstat(), path.lstat()
            except FileNotFoundError:
                continue
            if (stat.S_ISDIR(folder.st_mode) and folder.st_uid == os.getuid()
                    and stat.S_IMODE(folder.st_mode) == 0o700
                    and stat.S_ISSOCK(entry.st_mode) and entry.st_uid == os.getuid()
                    and stat.S_IMODE(entry.st_mode) == 0o600):
                paths.append(candidate)
        if len(paths) != 1:
            raise RuntimeError("Expected exactly one running personal Host socket")
        self.connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.connection.settimeout(35)
        self.connection.connect(paths[0])
        library = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        uid, gid = ctypes.c_uint(), ctypes.c_uint()
        if (library.getpeereid(self.connection.fileno(), ctypes.byref(uid), ctypes.byref(gid))
                or uid.value != os.getuid()):
            raise RuntimeError("Host peer identity mismatch")
        self.generation = None
        hello = self.request("hello", {"_0": 1})
        identity = hello["hello"]["_0"]
        if identity["version"] != 1:
            raise RuntimeError("Unsupported Host protocol")
        self.generation = identity["generation"]
        self.hello = identity

    def read(self, count):
        chunks = bytearray()
        while len(chunks) < count:
            chunk = self.connection.recv(count - len(chunks))
            if not chunk:
                raise RuntimeError("Host connection closed")
            chunks.extend(chunk)
        return bytes(chunks)

    def request(self, operation, arguments=None):
        request_id = str(uuid.uuid4()).upper()
        request = {"id": request_id, "issuedAt": time.time() - 978307200,
                   "operation": {operation: arguments or {}}}
        if self.generation:
            request["generation"] = self.generation
        payload = json.dumps(request).encode()
        self.connection.sendall(struct.pack("!I", len(payload)) + payload)
        count, = struct.unpack("!I", self.read(4))
        if not 0 < count <= 67108864:
            raise RuntimeError("Invalid Host frame size")
        response = json.loads(self.read(count))
        if response["id"].lower() != request_id.lower():
            raise RuntimeError("Unexpected Host response identity")
        if self.generation and response["generation"] != self.generation:
            raise RuntimeError("Host generation changed")
        return response["body"]

    def sessions(self):
        return self.request("list")["sessions"]["_0"]


def cleanup(directory, settle=0.2):
    # A create operation can outlive its failed/closed client connection.
    # Never reuse that stream or mistake one empty early snapshot for cleanup.
    deadline = time.monotonic() + max(25, settle + 5)
    quiet_after = time.monotonic() + settle
    while time.monotonic() < deadline:
        connection = Client()
        try:
            rows = [row for row in connection.sessions()
                    if row.get("workingDirectory") == str(directory)]
            if not rows and time.monotonic() >= quiet_after:
                return
            for row in rows:
                identifier = row["id"]
                if any(key in row["process"] for key in ("starting", "running", "terminating")):
                    body = connection.request("terminateForQuit", {"_0": [identifier]})
                    if "failure" in body:
                        raise RuntimeError("Temporary probe session did not stop gracefully")
                body = connection.request("forget", {"_0": identifier})
                if "failure" in body:
                    raise RuntimeError("Temporary probe session could not be forgotten")
        finally:
            connection.connection.close()
        time.sleep(0.1)
    raise RuntimeError("Could not confirm cleanup of temporary probe sessions")


def probe(client, root, kind, environment):
    shell = pwd.getpwuid(os.getuid()).pw_shell
    spec = {"executable": shell, "arguments": [], "environment": environment,
            "workingDirectory": str(root), "argv0": "-" + Path(shell).name,
            "title": "MuxHaven isolated harness probe", "harness": "shell",
            "columns": 80, "rows": 24, "startup": {"harness": kind}}
    start = time.monotonic()
    client.create_pending = True
    response = client.request("create", {"_0": spec})
    client.create_pending = False
    elapsed = round(time.monotonic() - start, 3)
    if "failure" in response:
        # Error variants carry no transcripts or environment values. Limit text
        # defensively; do not print the session/catalogue response on success.
        failure = json.dumps(response["failure"], ensure_ascii=True)[:400]
        return {"harness": kind, "elapsed_seconds": elapsed, "created": False,
                "failure": failure}
    if "session" not in response:
        raise RuntimeError("Unexpected create response")
    return {"harness": kind, "elapsed_seconds": elapsed, "created": True}


def trace_profiles(root):
    """Source normal zsh files at top level; log only stage/time/PID markers."""
    directory = root / "trace-profiles"
    directory.mkdir(mode=0o700)
    log = root / "startup-stages"
    home = pwd.getpwuid(os.getuid()).pw_dir
    emit = ("builtin zmodload zsh/datetime\n"
            + "builtin print -r -- \"${EPOCHREALTIME}|${MUXHAVEN_TERMINAL_ID:+terminal}"
            + "${MUXHAVEN_TERMINAL_ID:-lookup}|%s|$$\" >> " + shlex.quote(str(log)) + "\n")
    for name in (".zshenv", ".zprofile", ".zshrc", ".zlogin", ".zlogout"):
        restore = ('if [[ "${MUXHAVEN_PROBE_ZDOTDIR_SET:-0}" == 1 ]]; then\n'
                   'export ZDOTDIR="$MUXHAVEN_PROBE_USER_ZDOTDIR"\nelse\nunset ZDOTDIR\nfi\n')
        initial = ("typeset -g MUXHAVEN_PROBE_USER_ZDOTDIR=" + shlex.quote(home) + "\n"
                   "typeset -g MUXHAVEN_PROBE_ZDOTDIR_SET=0\n") if name == ".zshenv" else ""
        source = ('if [[ -f "${MUXHAVEN_PROBE_USER_ZDOTDIR}/' + name + '" ]]; then\n'
                  'builtin source "${MUXHAVEN_PROBE_USER_ZDOTDIR}/' + name + '"\nfi\n')
        remember = ('if (( ${+ZDOTDIR} )); then\n'
                    'typeset -g MUXHAVEN_PROBE_USER_ZDOTDIR="$ZDOTDIR"\n'
                    'typeset -g MUXHAVEN_PROBE_ZDOTDIR_SET=1\nelse\n'
                    'typeset -g MUXHAVEN_PROBE_USER_ZDOTDIR="$HOME"\n'
                    'typeset -g MUXHAVEN_PROBE_ZDOTDIR_SET=0\nfi\n')
        reset = ("export ZDOTDIR=" + shlex.quote(str(directory)) + "\n") if name != ".zlogout" else ""
        text = initial + restore + (emit % (name + ":enter")) + source
        text += (emit % (name + ":leave")) + remember + reset
        (directory / name).write_text(text)
    return directory, log


def sample_lookup(log, stop, samples):
    start = time.monotonic()
    previous = None
    while not stop.wait(0.2):
        if not log.exists():
            continue
        lines = log.read_text().splitlines()
        fields = next((line.split("|") for line in lines if "|lookup|" in line), None)
        if fields is None or len(fields) != 4 or not fields[3].isdigit():
            continue
        # Read-only metadata for the shell whose PID the private trace recorded.
        result = subprocess.run(["/bin/ps", "-p", fields[3], "-o", "stat="],
                                text=True, capture_output=True, timeout=2)
        state = result.stdout.strip() if result.returncode == 0 else "not-present"
        if state != previous:
            samples.append({"elapsed_seconds": round(time.monotonic() - start, 3), "state": state})
            previous = state


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--controlled-only", action="store_true")
    parser.add_argument("--all-real", action="store_true",
                        help="also start Claude Code and Codex without prompts")
    parser.add_argument("--trace-real", action="store_true",
                        help="trace normal zsh profile stage timings without their contents")
    options = parser.parse_args()
    os.umask(0o077)
    client = Client()
    report = {"protocol": 1, "real": [], "controlled": [],
              "real_execution_verified": False,
              "host_discovery_revision": client.hello.get("discoveryRevision"),
              "host_generation": client.generation}
    root = Path(tempfile.mkdtemp(prefix="muxhaven-probe-")).resolve()
    client.create_pending = False
    try:
        if options.trace_real:
            if Path(pwd.getpwuid(os.getuid()).pw_shell).name != "zsh":
                raise RuntimeError("Profile stage tracing requires the account zsh")
            directory, log = trace_profiles(root)
            stop = threading.Event()
            report["lookup_process_states"] = []
            sampler = threading.Thread(target=sample_lookup,
                args=(log, stop, report["lookup_process_states"]), daemon=True)
            sampler.start()
            try:
                report["trace_result"] = probe(client, root, "opencode", {
                    "ZDOTDIR": str(directory), "MUXHAVEN_PROBE_ID": str(uuid.uuid4())})
            finally:
                stop.set()
                sampler.join(timeout=3)
            report["startup_stages"] = []
            if log.exists():
                for line in log.read_text().splitlines():
                    fields = line.split("|")
                    if len(fields) == 4 and fields[2] in {
                            name + suffix for name in (".zshenv", ".zprofile", ".zshrc", ".zlogin", ".zlogout")
                            for suffix in (":enter", ":leave")}:
                        report["startup_stages"].append({"time": float(fields[0]),
                            "role": "lookup" if fields[1] == "lookup" else "terminal",
                            "stage": fields[2], "pid": int(fields[3])})
            cleanup(root)
            return
        if not options.controlled_only:
            kinds = ["opencode", "claudeCode", "codexCLI"] if options.all_real else ["opencode"]
            for kind in kinds:
                report["real"].append(probe(client, root, kind,
                    {"MUXHAVEN_PROBE_ID": str(uuid.uuid4())}))
                cleanup(root)
        home = root / "fixture"
        bin_path = home / "bin"
        bin_path.mkdir(parents=True, mode=0o700)
        quoted = shlex.quote(str(home))
        (home / ".zshenv").write_text("")
        (home / ".zprofile").write_text("export PATH=/usr/bin:/bin\n")
        (home / ".zshrc").write_text(
            "export PATH=" + shlex.quote(str(bin_path)) + ":/usr/bin:/bin\n"
            + 'if [[ -n "${MUXHAVEN_TERMINAL_ID-}" ]]; then\n'
            + "printf entered > " + quoted + "/pty-entered\nelse\n"
            + "printf entered > " + quoted + "/lookup-entered\nfi\n")
        (home / ".zlogin").write_text("")
        (home / ".zlogout").write_text("")
        for name in ("opencode", "claude", "codex"):
            executable = bin_path / name
            executable.write_text("#!/bin/sh\nprintf started > " + quoted + "/" + name
                                  + ".started\nexec /bin/sleep 5\n")
            executable.chmod(0o700)
        for kind, command in (("opencode", "opencode"), ("claudeCode", "claude"), ("codexCLI", "codex")):
            entered, pty_entered = home / "lookup-entered", home / "pty-entered"
            started = home / (command + ".started")
            entered.unlink(missing_ok=True)
            pty_entered.unlink(missing_ok=True)
            outcome = probe(client, root, kind, {
                "HOME": str(home), "ZDOTDIR": str(home), "PATH": "/usr/bin:/bin",
                "MUXHAVEN_PROBE_ID": str(uuid.uuid4())})
            deadline = time.monotonic() + 3
            while outcome["created"] and not started.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            outcome.update(lookup_shell_initialized=entered.exists(),
                           terminal_shell_initialized=pty_entered.exists(),
                           harness_executed=started.exists())
            report["controlled"].append(outcome)
            cleanup(root)
    except BaseException as error:
        report["diagnostic_error"] = type(error).__name__ + ": " + str(error)[:200]
    finally:
        client.connection.close()
        try:
            cleanup(root, settle=17 if client.create_pending else 0.2)
            shutil.rmtree(root)
            report["temporary_sessions_cleaned"] = True
        except BaseException as error:
            report["temporary_sessions_cleaned"] = False
            report["preserved_directory"] = str(root)
            report["cleanup_error"] = type(error).__name__ + ": " + str(error)[:200]
        print(json.dumps(report, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
