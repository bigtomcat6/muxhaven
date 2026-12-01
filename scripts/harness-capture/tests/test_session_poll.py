"""Synthetic OpenAPI and owned pipe callbacks only; no curl or harness execution."""
import base64
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import capture


def operation(schema=None, **extra):
    return {"get": {"responses": {"200": {"content": {"application/json": {
        "schema": schema or {"type": "object"}}}}}, **extra}}


class Clock:
    def __init__(self):
        self.now = 0

    def __call__(self):
        return self.now

    def wait(self, seconds):
        self.now += seconds


class PipeProcess:
    def __init__(self, data=b'{}\n200', exit_code=0, stuck=False):
        read, write = os.pipe()
        os.write(write, data)
        os.close(write)
        self.stdout = os.fdopen(read, "rb", buffering=0)
        self.exit_code, self.stuck = exit_code, stuck
        self.terminated = self.killed = False
        self.reaped = False

    def poll(self):
        return None

    def terminate(self):
        self.terminated = True

    def kill(self):
        self.killed = True

    def wait(self, timeout=None):
        if self.stuck:
            raise subprocess.TimeoutExpired("synthetic", 1)
        self.reaped = True
        return self.exit_code


class SessionPollTests(unittest.TestCase):
    def kit(self):
        import session_poll
        return session_poll

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.parent = Path(self.temp.name).resolve()
        self.home = self.parent / "fake HOME"
        self.home.mkdir()
        self.root = capture.create_capture(self.parent, [])
        capture.prepare("opencode", self.root, self.home, port=12345)

    def records(self, path="raw/session-poll-0.jsonl"):
        return [json.loads(line) for line in (self.root / path).read_bytes().splitlines()]

    def test_discovery_never_invents_current_or_interpolates_ids(self):
        kit = self.kit()
        doc = {"paths": {p: operation() for p in (
            "/session", "/session/status", "/experimental/session", "/api/session",
            "/api/session/active", "/session/{sessionID}", "/api/session/{sessionID}",
            "/tui/control/next", "/session/current", "/project/current",
            "//remote/session", "/session?x=1", "/../session")}}
        candidates = kit.discover_candidates(doc)
        self.assertEqual([c["path"] for c in candidates], [
            "/session", "/session/status", "/experimental/session", "/api/session",
            "/api/session/active", "/session/{sessionID}", "/api/session/{sessionID}"])
        self.assertEqual([c["eligible"] for c in candidates], [True] * 5 + [False] * 2)
        self.assertTrue(all(c["provenance"] == "captured /doc paths GET 200 application/json"
                            for c in candidates))
        self.assertTrue(all("parameter" in c["reason"] for c in candidates[-2:]))
        self.assertEqual(kit.discover_candidates({"paths": {"/session": {"post": {}}}}), [])

    def test_required_parameters_refs_and_non_json_fail_closed(self):
        kit = self.kit()
        for extra in ({"parameters": [{"in": "query", "required": True, "name": "directory"}]},
                      {"parameters": [{"$ref": "#/components/parameters/X"}]},
                      {"parameters": "malformed"}):
            with self.subTest(extra=extra):
                self.assertFalse(kit.discover_candidates({"paths": {"/session": operation(**extra)}})[0]["eligible"])
        doc: dict = {"paths": {"/session": operation()}}
        doc["paths"]["/session"]["parameters"] = [{"in": "header", "required": True}]
        self.assertFalse(kit.discover_candidates(doc)[0]["eligible"])
        doc = {"paths": {"/session": {"get": {"responses": {"200": {"$ref": "elsewhere"}}}}}}
        self.assertFalse(kit.discover_candidates(doc)[0]["eligible"])
        with self.assertRaises(ValueError):
            kit.discover_candidates({"paths": []})

    def test_once_per_second_private_records_and_count_limit(self):
        kit = self.kit()
        clock, calls, handles = Clock(), [], []
        def spawn(argv, **kwargs):
            calls.append((clock.now, argv, kwargs))
            handles.append(PipeProcess(b'{"synthetic":"private"}\n200'))
            return handles[-1]
        polls = kit.SessionPolls(self.root, 12345, {"paths": {"/session/status": operation()}},
                                spawn=spawn, clock=clock, wait=clock.wait,
                                timestamp=lambda: 123, count_limit=3)
        polls.collect_candidate(polls.candidates[0], 0)
        records = self.records()
        self.assertEqual([x[0] for x in calls], [0, 1, 2])
        self.assertEqual([r["status"] for r in records], [200] * 3)
        self.assertTrue(all(r["request_time"] == 123 and not r["truncated"] for r in records))
        self.assertEqual(base64.b64decode(records[0]["body_base64"]), b'{"synthetic":"private"}')
        self.assertTrue(all(p.reaped and p.stdout.closed for p in handles))
        self.assertEqual(stat.S_IMODE((self.root / "raw/session-poll-0.jsonl").stat().st_mode), 0o600)
        self.assertEqual(polls.candidates[0]["result"], "count limit")
        self.assertNotIn("private", json.dumps(polls.candidates))
        self.assertFalse(polls.unreaped)

    def test_poll_transport_rejects_undocumented_unsafe_dynamic_paths(self):
        kit = self.kit()
        for path in ("/tui/control/next", "/session/current", "/session/{sessionID}",
                     "/session?limit=1", "//evil/session", "/../session", "/session%2fstatus",
                     "http://evil/session", "/project/current"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                kit.poll_command(12345, path)
        for port in (0, True, 65536):
            with self.assertRaises(ValueError):
                kit.poll_command(port, "/session")
        command = kit.poll_command(12345, "/session")
        self.assertEqual(command[:2], ["curl", "-q"])
        self.assertNotIn("-L", command)
        self.assertNotIn("--fail", command)
        self.assertEqual(command[command.index("--noproxy") + 1], "*")
        self.assertEqual(command[command.index("--max-redirs") + 1], "0")
        self.assertEqual(command[command.index("--proto") + 1], "=http")
        self.assertLessEqual(float(command[command.index("--max-time") + 1]), 0.8)
        self.assertEqual(command[-1], "http://127.0.0.1:12345/session")

    def test_auth_errors_redirects_and_oversize_are_individual_evidence(self):
        kit = self.kit()
        for wire, code, status, error, truncated in (
            (b'no\n401', 0, 401, "auth unsupported", False),
            (b'no\n403', 0, 403, "auth unsupported", False),
            (b'moved\n302', 0, 302, "redirect refused", False),
            (b'bad\n500', 0, 500, "HTTP error", False),
            (b'\n000', 7, None, "request failed", False),
            (b'123456789\n200', 0, None, "response byte limit", True)):
            with self.subTest(status=status, error=error):
                process = PipeProcess(wire, code)
                result = kit.fetch_sample(12345, "/session", threading.Event(),
                                          spawn=lambda *a, **k: process, limit=8)
                self.assertEqual((result["status"], result["error"], result["truncated"]),
                                 (status, error, truncated))
                self.assertLessEqual(len(result["body"]), 8)
                self.assertTrue(process.stdout.closed)

    def test_total_deadline_no_catchup_and_file_bytes_are_bounded(self):
        kit = self.kit()
        clock, calls = Clock(), []
        def spawn(*a, **k):
            calls.append(clock.now)
            clock.now += 1.25
            return PipeProcess()
        polls = kit.SessionPolls(self.root, 12345, {"paths": {"/session": operation()}},
                                clock=clock, wait=clock.wait, spawn=spawn, duration=2.5)
        polls.collect_candidate(polls.candidates[0], 0)
        self.assertEqual(calls, [0, 2])
        self.assertEqual(polls.candidates[0]["result"], "time limit")
        other = capture.create_capture(self.parent, [])
        capture.prepare("opencode", other, self.home, port=12345)
        polls = kit.SessionPolls(other, 12345, {"paths": {"/session": operation()}},
                                clock=Clock(), spawn=lambda *a, **k: PipeProcess(), file_limit=32)
        polls.collect_candidate(polls.candidates[0], 0)
        self.assertLessEqual((other / "raw/session-poll-0.jsonl").stat().st_size, 32)
        self.assertEqual(polls.candidates[0]["result"], "file byte limit")

    def test_cancel_timeout_and_cleanup_failure_keep_owned_handle(self):
        kit = self.kit()
        stop = threading.Event()
        stop.set()
        calls = []
        result = kit.fetch_sample(12345, "/session", stop, spawn=lambda *a, **k: calls.append(a))
        self.assertEqual(result["error"], "stopped")
        self.assertEqual(calls, [])
        process = PipeProcess(stuck=True)
        unreaped = []
        result = kit.fetch_sample(12345, "/session", threading.Event(),
                                  spawn=lambda *a, **k: process, unreaped=unreaped)
        self.assertEqual(result["cleanup"], "owned handle not reaped")
        self.assertEqual(unreaped, [process])
        self.assertTrue(process.killed and process.stdout.closed)
        # A clock-driven deadline, without a slow server or wall-clock sleep.
        ticks = iter([0, 0, 1])
        process = PipeProcess()
        result = kit.fetch_sample(12345, "/session", threading.Event(),
                                  spawn=lambda *a, **k: process, clock=lambda: next(ticks))
        self.assertEqual(result["error"], "request deadline")
        self.assertTrue(process.terminated and process.stdout.closed)

    def test_complete_response_is_not_killed_before_successful_exit(self):
        kit = self.kit()
        class FinishingProcess(PipeProcess):
            def terminate(self):
                super().terminate()
                self.exit_code = -15
        process = FinishingProcess()
        result = kit.fetch_sample(12345, "/session", threading.Event(),
                                  spawn=lambda *a, **k: process)
        self.assertIsNone(result["error"])
        self.assertFalse(process.terminated)
        self.assertTrue(process.reaped and process.stdout.closed)

    def test_all_five_workers_are_independent_and_stop_joins_every_handle(self):
        kit = self.kit()
        paths = ("/session", "/session/status", "/experimental/session", "/api/session",
                 "/api/session/active", "/session/{sessionID}", "/tui/control/next")
        doc = {"paths": {p: operation() for p in paths}}
        handles, lock = [], threading.Lock()
        entered = threading.Barrier(6)
        def spawn(argv, **kwargs):
            with lock:
                process = PipeProcess()
                handles.append(process)
            entered.wait(timeout=2)
            return process
        polls = kit.SessionPolls(self.root, 12345, doc, spawn=spawn)
        polls.start()
        try:
            entered.wait(timeout=2)
        finally:
            polls.close()
        self.assertEqual(len(handles), 5)
        self.assertTrue(all(p.reaped and p.stdout.closed for p in handles))
        self.assertFalse(polls.active())
        report = json.loads((self.root / "session-polls.json").read_text())
        self.assertEqual(len(report["candidates"]), 6)
        self.assertFalse(report["candidates"][-1]["eligible"])
        self.assertEqual(report["limits"]["concurrent_requests"], 5)
        self.assertEqual(report["unreaped_owned_handles"], 0)
        self.assertTrue(all(stat.S_IMODE(p.stat().st_mode) == 0o600
                            for p in self.root.rglob("*") if p.is_file()))

    def test_hard_limits_cannot_be_raised_and_dynamic_only_never_spawns(self):
        kit = self.kit()
        calls = []
        polls = kit.SessionPolls(self.root, 12345, {"paths": {
            "/session/{sessionID}": operation()}}, spawn=lambda *a, **k: calls.append(a),
            duration=100000, count_limit=100000, file_limit=1000000000)
        polls.start()
        polls.close()
        self.assertEqual(calls, [])
        report = json.loads((self.root / "session-polls.json").read_bytes())
        self.assertEqual(report["limits"]["duration_seconds"], 900)
        self.assertEqual(report["limits"]["requests_per_candidate"], 900)
        self.assertEqual(report["limits"]["bytes_per_file"], 8388608)
        self.assertFalse(list((self.root / "raw").glob("session-poll-*.jsonl")))

    def test_framed_file_budget_stops_before_next_request(self):
        kit = self.kit()
        clock, calls = Clock(), []
        def spawn(*args, **kwargs):
            calls.append(args)
            return PipeProcess(b"x" * 6000 + b"\n200")
        polls = kit.SessionPolls(self.root, 12345, {"paths": {"/session": operation()}},
                                clock=clock, wait=clock.wait, spawn=spawn, file_limit=8000)
        polls.collect_candidate(polls.candidates[0], 0)
        self.assertEqual(len(calls), 1)
        self.assertEqual(polls.candidates[0]["result"], "file byte limit")
        self.assertLessEqual((self.root / "raw/session-poll-0.jsonl").stat().st_size, 8000)
        self.assertEqual(len(self.records()), 1)
        self.assertTrue(self.records()[0]["truncated"])

    def test_polling_without_sse_still_records_evidence(self):
        self.kit()
        doc = json.dumps({"paths": {"/session": operation()}}).encode()
        handles = []
        def spawn(*args, **kwargs):
            handles.append(PipeProcess())
            return handles[-1]
        streams = capture.Streams(self.root, 12345, fetch=lambda u: doc, spawn=spawn, duration=0.03)
        streams.collect()
        self.assertEqual(len(handles), 1)
        self.assertEqual(self.records()[0]["status"], 200)
        self.assertTrue(handles[0].reaped and handles[0].stdout.closed)
        self.assertEqual(json.loads((self.root / "streams.json").read_bytes())["result"], "no SSE paths")

    def test_printed_user_checklist_and_private_return_instruction(self):
        self.kit()
        output, calls = io.StringIO(), []
        class RecordingSupervisor:
            def __init__(self, *args):
                calls.append("constructed")
            def start(self):
                calls.append("start")
            def close(self):
                calls.append("close")
        with mock.patch.object(capture, "Streams", RecordingSupervisor), mock.patch.object(
                capture, "free_port", return_value=12345):
            result = capture.run("opencode", home=self.home, parent=self.parent, output=output, environ={},
                                 runner=lambda *a, **k: subprocess.CompletedProcess(a[0], 0))
        self.assertEqual(result, 0)
        self.assertEqual(calls, ["constructed", "start", "close"])
        text = output.getvalue()
        self.assertIn("TWICE (three observations)", text)
        self.assertIn("No documented TUI-selected-session GET", text)
        self.assertIn("raw/ responses stay private, never paste", text)
        self.assertIn("Send only the directory path, NOT its contents", text)

    def test_destination_no_follow_and_failure_text_is_not_persisted(self):
        kit = self.kit()
        target = self.parent / "untouched"
        target.write_bytes(b"safe")
        (self.root / "raw/session-poll-0.jsonl").symlink_to(target)
        calls = []
        polls = kit.SessionPolls(self.root, 12345, {"paths": {"/session": operation()}},
                                spawn=lambda *a, **k: calls.append(a))
        polls.collect_candidate(polls.candidates[0], 0)
        self.assertEqual(calls, [])
        self.assertEqual(target.read_bytes(), b"safe")
        self.assertEqual(polls.candidates[0]["result"], "storage or request failed")
        (self.root / "raw/session-poll-0.jsonl").unlink()
        def failed(*a, **k):
            raise OSError("synthetic secret /private/account/token")
        polls = kit.SessionPolls(self.root, 12345, {"paths": {"/session": operation()}},
                                spawn=failed, count_limit=1)
        polls.collect_candidate(polls.candidates[0], 0)
        self.assertNotIn("secret", (self.root / "raw/session-poll-0.jsonl").read_text())

    def test_both_normal_streams_continue_when_polls_fail(self):
        self.kit()
        sse = {"get": {"responses": {"200": {"content": {"text/event-stream": {}}}}}}
        doc = json.dumps({"paths": {"/event": sse, "/global/event": sse,
                                    "/session/status": operation()}}).encode()
        handles, calls = [], []
        def spawn(argv, **kwargs):
            calls.append(argv[-1])
            if argv[-1].endswith("/session/status"):
                raise OSError("synthetic private failure")
            handles.append(PipeProcess(b"data: synthetic\n\n"))
            return handles[-1]
        streams = capture.Streams(self.root, 12345, fetch=lambda u: doc, spawn=spawn,
                                  byte_limit=8, duration=0.03)
        streams.collect()
        report = json.loads((self.root / "streams.json").read_bytes())
        self.assertEqual([i["bytes"] for i in report["streams"]], [8, 8])
        self.assertEqual(len(calls), 3)
        self.assertTrue(all(p.stdout.closed and p.terminated for p in handles))
        polls = json.loads((self.root / "session-polls.json").read_bytes())
        self.assertFalse(polls["selected_session_authority"])
        self.assertEqual(self.records()[0]["error"], "request failed")
        self.assertFalse(list(self.root.rglob("*.pid")))


if __name__ == "__main__":
    unittest.main()
