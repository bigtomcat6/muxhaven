"""Private, user-run read-only evidence polling; never infers TUI selection."""
import base64
import json
import math
import os
import selectors
import subprocess
import threading
import time
from typing import Callable

from private_io import open_private, write_json

# Explicitly reviewed GETs from the captured OpenAPI structure, not path heuristics.
# No current-session GET was documented. Active/list/status do not mean selected.
CANDIDATES = (
    "/session", "/session/status", "/experimental/session", "/api/session",
    "/api/session/active", "/session/{sessionID}", "/api/session/{sessionID}",
)
LITERAL_CANDIDATES = frozenset(CANDIDATES[:5])
PROVENANCE = "captured /doc paths GET 200 application/json"


def discover_candidates(doc):
    if not isinstance(doc, dict) or not isinstance(doc.get("paths"), dict):
        raise ValueError("Expected OpenAPI paths")
    candidates = []
    for path in CANDIDATES:
        item = doc["paths"].get(path)
        get = item.get("get") if isinstance(item, dict) else None
        if not isinstance(get, dict):
            continue
        reason = "eligible"
        responses = get.get("responses", {})
        response = responses.get("200", {}) if isinstance(responses, dict) else {}
        content = response.get("content", {}) if isinstance(response, dict) else {}
        if not isinstance(content, dict) or not isinstance(content.get("application/json"), dict):
            reason = "no inline 200 application/json response"
        for source in (item, get):
            parameters = source.get("parameters", [])
            if (not isinstance(parameters, list) or any(
                    not isinstance(p, dict) or "$ref" in p or p.get("required", False)
                    for p in parameters)):
                reason = "required or unresolved parameters; no values guessed"
        if path not in LITERAL_CANDIDATES:
            reason = "dynamic path parameter refused; no IDs guessed"
        candidates.append({"path": path, "provenance": PROVENANCE, "eligible": reason == "eligible",
                           "reason": reason})
    return candidates


def poll_command(port, path, timeout=0.8):
    if type(port) is not int or not 1 <= port <= 65535 or path not in LITERAL_CANDIDATES:
        raise ValueError("Only reviewed literal loopback session GETs are allowed")
    # No --fail: preserve HTTP error status/body as private evidence, not success.
    return ["curl", "-q", "--silent", "--show-error", "--noproxy", "*", "--proto", "=http",
            "--max-redirs", "0", "--connect-timeout", str(min(timeout, 0.8)),
            "--max-time", str(min(timeout, 0.8)), "--request", "GET",
            "--write-out", "\n%{http_code}", "http://127.0.0.1:" + str(port) + path]


def fetch_sample(port, path, stop, *, spawn: Callable = subprocess.Popen, clock=time.monotonic,
                 limit=256 * 1024, timeout=0.8, unreaped=None):
    command = poll_command(port, path, timeout)
    limit = min(limit, 256 * 1024)
    result = {"status": None, "error": None, "truncated": False, "auth_unsupported": False,
              "cleanup": None, "body": b""}
    if stop.is_set():
        result["error"] = "stopped"
        return result
    deadline = clock() + min(timeout, 0.8)
    process, data = None, bytearray()
    complete = False
    try:
        process = spawn(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL, close_fds=True)
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            while not stop.is_set() and clock() < deadline:
                if not selector.select(timeout=0.02):
                    continue
                chunk = os.read(process.stdout.fileno(), min(65536, limit + 5 - len(data)))
                if not chunk:
                    complete = True
                    break
                data.extend(chunk)
                if len(data) > limit + 4:
                    result.update(error="response byte limit", truncated=True)
                    break
        if complete:
            body, separator, status = bytes(data).rpartition(b"\n")
            if separator and len(status) == 3 and status.isdigit() and 100 <= int(status) <= 599:
                result["status"] = int(status)
                data = bytearray(body)
                if result["status"] in (401, 403):
                    result.update(error="auth unsupported", auth_unsupported=True)
                elif 300 <= result["status"] < 400:
                    result["error"] = "redirect refused"
                elif result["status"] != 200:
                    result["error"] = "HTTP error"
            else:
                result["error"] = "request failed"
                data = bytearray(body if separator else data)
        elif result["error"] is None:
            result.update(error="stopped" if stop.is_set() else "request deadline", truncated=True)
    except (OSError, ValueError):
        # Exception strings, stderr and headers can contain secrets; never save them.
        result["error"] = "request failed"
    finally:
        if process is not None:
            try:
                try:
                    # stdout EOF can precede process exit; don't kill a valid response.
                    if not complete and process.poll() is None:
                        process.terminate()
                    exit_code = process.wait(timeout=0.2)
                except subprocess.TimeoutExpired:
                    process.terminate()
                    try:
                        exit_code = process.wait(timeout=0.2)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        exit_code = process.wait(timeout=0.2)
                if exit_code != 0 and result["error"] is None:
                    result["error"] = "request failed"
            except (OSError, subprocess.TimeoutExpired):
                result["cleanup"] = "owned handle not reaped"
                if unreaped is not None:
                    unreaped.append(process)
            finally:
                if process.stdout is not None:
                    process.stdout.close()
    if len(data) > limit:
        result.update(error="response byte limit", truncated=True)
    result["body"] = bytes(data[:limit])
    return result


class SessionPolls:
    """At most five independent workers/requests; bounded handles, files and lifetime."""
    def __init__(self, root, port, doc, *, spawn: Callable = subprocess.Popen, clock=time.monotonic,
                 timestamp=time.time, wait=None, duration: float = 900, count_limit=900,
                 file_limit=8 * 1024 * 1024):
        poll_command(port, "/session")
        self.root, self.port, self.spawn = root, port, spawn
        self.clock, self.timestamp = clock, timestamp
        self.duration = min(duration, 900)
        self.count_limit, self.file_limit = min(count_limit, 900), min(file_limit, 8 * 1024 * 1024)
        if self.duration <= 0 or self.count_limit <= 0 or self.file_limit <= 0:
            raise ValueError("Positive capture bounds required")
        self.stop = threading.Event()
        self.wait = self.stop.wait if wait is None else wait
        self.candidates = discover_candidates(doc)
        self.threads, self.unreaped = [], []
        self.deadline = None

    def start(self):
        self.deadline = self.clock() + self.duration
        for index, candidate in enumerate(self.candidates):
            if candidate["eligible"]:
                thread = threading.Thread(target=self.collect_candidate, args=(candidate, index),
                                          name="private-session-poll-" + str(index))
                # Retain before start, so a partial start cannot lose earlier workers.
                self.threads.append(thread)
                thread.start()

    def active(self):
        return any(thread.is_alive() for thread in self.threads)

    def close(self):
        self.stop.set()
        for thread in self.threads:
            if thread.ident is not None:
                thread.join()
        write_json(self.root / "session-polls.json", {
            "selected_session_authority": False,
            "limitation": "No documented TUI-selected-session GET; lists/status are not selection",
            "candidates": self.candidates, "unreaped_owned_handles": len(self.unreaped),
            "limits": {"concurrent_requests": 5, "interval_seconds": 1, "request_seconds": 0.8,
                       "response_bytes": 256 * 1024, "duration_seconds": self.duration,
                       "requests_per_candidate": self.count_limit, "bytes_per_file": self.file_limit},
        }, replace=True)

    def collect_candidate(self, candidate, index):
        if not candidate["eligible"]:
            return
        start = self.clock()
        deadline = start + self.duration if self.deadline is None else self.deadline
        due = start
        candidate.update(file="raw/session-poll-" + str(index) + ".jsonl", requests=0, bytes=0,
                         result="stopped")
        try:
            with open_private(self.root / candidate["file"]) as file:
                while not self.stop.is_set() and self.clock() < deadline:
                    if candidate["requests"] >= self.count_limit:
                        candidate["result"] = "count limit"
                        break
                    remaining = self.file_limit - candidate["bytes"]
                    if remaining < 2048:
                        candidate["result"] = "file byte limit"
                        break
                    now = self.clock()
                    if now < due:
                        self.wait(min(due - now, max(0, deadline - now)))
                        continue
                    request_time = self.timestamp()
                    sample = fetch_sample(self.port, candidate["path"], self.stop, spawn=self.spawn,
                                          clock=self.clock, limit=min(256 * 1024, (remaining - 2048) * 3 // 4),
                                          timeout=min(0.8, deadline - now), unreaped=self.unreaped)
                    body = sample.pop("body")
                    record = {"path": candidate["path"], "provenance": candidate["provenance"],
                              "request_time": request_time, **sample,
                              "body_base64": base64.b64encode(body).decode("ascii")}
                    frame = (json.dumps(record, ensure_ascii=True) + "\n").encode()
                    if len(frame) > remaining:
                        candidate["result"] = "file byte limit"
                        break
                    file.write(frame)
                    candidate["bytes"] += len(frame)
                    candidate["requests"] += 1
                    if sample["cleanup"]:
                        candidate["result"] = "cleanup failed; owned handle retained; candidate stopped"
                        break
                    # Skip missed ticks rather than issuing a burst after a delay.
                    due = start + max(math.floor(self.clock() - start) + 1,
                                      math.floor(due - start) + 1)
                else:
                    candidate["result"] = "stopped" if self.stop.is_set() else "time limit"
        except (OSError, ValueError, TypeError):
            candidate["result"] = "storage or request failed"
