"""Interactive user-run capture kit. Importing never launches or reads configuration."""
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shlex
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import uuid
from typing import Callable

from collector import valid_notify
from private_io import open_directory, open_private, read_regular, write_json
from session_poll import SessionPolls
from evidence_io import capture_approvals, capture_help, reap

KIT = Path(__file__).resolve().parent
CONFIGS = (".claude/settings.json", ".codex/config.toml")
# Unknown identifiers can themselves be secrets; a character filter is not enough.
REPORTABLE_NAMES = {
    CONFIGS[0]: frozenset((
        "hooks", "permissions", "env", "model", "language", "outputStyle", "statusLine",
        "enabledPlugins", "extraKnownMarketplaces", "sandbox", "includeCoAuthoredBy",
        "cleanupPeriodDays", "alwaysThinkingEnabled", "disableAllHooks", "respectGitignore",
        "skipDangerousModePermissionPrompt", "autoUpdatesChannel", "companyAnnouncements",
    )),
    CONFIGS[1]: frozenset((
        "notify", "model", "model_provider", "model_providers", "projects", "notice", "features",
        "profile", "profiles", "tools", "mcp_servers", "approval_policy", "sandbox_mode",
        "sandbox_workspace_write", "history", "tui", "analytics", "feedback", "web_search",
        "model_reasoning_effort", "model_reasoning_summary", "model_verbosity",
        "hide_agent_reasoning", "show_raw_agent_reasoning", "instructions", "developer_instructions",
        "service_tier", "check_for_update_on_startup", "cli_auth_credentials_store",
        "preferred_auth_method", "forced_login_method", "forced_chatgpt_workspace_id",
        "file_opener", "shell_environment_policy",
    )),
}
# Candidates, not claims that the installed harness supports or emits each event.
CLAUDE_EVENTS = (
    "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PermissionRequest",
    "PermissionDenied", "PostToolUse", "PostToolUseFailure", "Stop", "StopFailure",
    "Notification", "Elicitation", "ElicitationResult", "SubagentStart", "SubagentStop", "PreCompact",
)
CHECKLISTS = {
    "claude": ("For RC2, stop at EVERY login/upgrade/trust/global-config gate, including work/ trust; "
               "do not use the generic trust exception.",
               "Submit a trivial prompt. Use only throwaway files in the printed work/ directory.",
               "Request Write (Create file); leave approval pending, then manually allow once.",
               "Request a separate Write/Create-file approval; leave it pending, then deny.",
               "Request Edit on an existing throwaway file; pause pending, then allow once. "
               "Request another Edit; pause pending, then deny.",
               "For EACH other available file tool, repeat pending then allow once, and separately pending then deny. "
               "Report unavailable/auto-allowed/no-prompt steps as blocked; never substitute Bash or invent tool shapes.",
               "Never use always-allow, bypass permissions, change permission mode or write permission config to force prompts.",
               "Press Esc during a long answer.", "Use /clear or start a new session.",
               "Exit; wait for the final report. Return only the directory path and blocked steps, never raw contents."),
    "codex": ("Submit a trivial prompt.", "Request a throwaway command requiring approval; approve it.",
              "Request another approval; deny it.", "Press Esc during a turn.", "Exit."),
    "opencode": ("Submit a trivial prompt.", "Request a throwaway permission; approve it, then deny another.",
                 "Select an invalid model to cause an error.", "Press Esc during a turn.",
                 "Observe the initial TUI session; switch to another session TWICE (three observations).",
                 "Pause at least three seconds at each observation; note blocked steps without pasting raw data.",
                 "Exit."),
}


def create_capture(parent, forbidden, harness="capture"):
    parent = Path(parent)
    fd = open_directory(parent)
    try:
        if any(parent == Path(path).resolve() or parent.is_relative_to(Path(path).resolve()) for path in forbidden):
            raise ValueError("Capture must be outside the repository and probe area")
        if any((path / ".git").exists() for path in (parent, *parent.parents)):
            raise ValueError("Capture must be outside every Git working tree")
        name = "muxhaven-" + harness + "-" + uuid.uuid4().hex
        os.mkdir(name, mode=0o700, dir_fd=fd)
        root = parent / name
        child = open_directory(root)
        try:
            os.fchmod(child, 0o700)
        finally:
            os.close(child)
        return root
    finally:
        os.close(fd)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate JSON key")
        result[key] = value
    return result


def reject_constant(value):
    raise ValueError("Non-JSON constant")


def typed_value(value):
    # Include scalar types (notably TOML dates vs strings), and ignore object order.
    if isinstance(value, dict):
        return ["object", [[key, typed_value(value[key])] for key in sorted(value)]]
    if isinstance(value, list):
        return ["array", [typed_value(item) for item in value]]
    return [type(value).__name__, repr(value)]


def snapshot(home, *, structures=None):
    """Size/hash metadata; optional per-key fingerprints stay in caller memory only."""
    result = {}
    for relative in CONFIGS:
        try:
            data = read_regular(home / relative)
            result[relative] = {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
        except FileNotFoundError:
            result[relative] = None
            if structures is not None:
                structures[relative] = None
            continue
        except (OSError, ValueError):
            if structures is None:
                raise
            result[relative] = structures[relative] = "unreadable"
            continue
        if structures is not None:
            try:
                text = data.decode("utf-8")
                parsed = (json.loads(text, object_pairs_hook=unique_object, parse_constant=reject_constant)
                          if relative.endswith(".json") else tomllib.loads(text))
                if not isinstance(parsed, dict):
                    raise ValueError("Expected a top-level object")
                structures[relative] = {
                    key: hashlib.sha256(json.dumps(typed_value(value), ensure_ascii=True).encode()).hexdigest()
                    for key, value in parsed.items()
                }
            except (ValueError, RecursionError, OverflowError):
                # Never report parser exceptions: they can contain configuration values.
                structures[relative] = "unreadable"
    return result


def compare(before, after):
    return {path: ("missing" if before[path] is None and after[path] is None else
                   "unchanged" if before[path] == after[path] else "changed") for path in CONFIGS}


def changed_names(before, after):
    result = {}
    for relative in CONFIGS:
        old, new = before.get(relative, "unreadable"), after.get(relative, "unreadable")
        if old == "unreadable" or new == "unreadable":
            result[relative] = "unreadable"
            continue
        old, new = old or {}, new or {}
        groups = {"added": new.keys() - old.keys(), "removed": old.keys() - new.keys(),
                  "modified": {key for key in old.keys() & new.keys() if old[key] != new[key]}}
        result[relative] = {}
        for category, keys in groups.items():
            names = {key if key in REPORTABLE_NAMES[relative] else "<redacted>" for key in keys}
            # Bound even a future expansion of the explicit public-name allowlist.
            if len(names) > 64:
                names = set(sorted(names)[:63]) | {"<redacted>"}
            result[relative][category] = sorted(names)
    return result


def read_notify(home):
    # The S1 kit is independent of the not-yet-implemented S2 Swift parser.
    try:
        import tomllib
    except ImportError:
        raise ValueError("Codex capture requires Python 3.11+ (stdlib tomllib)") from None
    try:
        data = read_regular(home / ".codex/config.toml")
    except FileNotFoundError:
        return []
    return valid_notify(tomllib.loads(data.decode("utf-8")).get("notify", []))


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def prepare(harness, root, home, port=None, *, mode="normal"):
    if mode not in ("normal", "help", "approvals") or (mode == "approvals" and harness != "codex"):
        raise ValueError("Unsupported evidence mode")
    if harness not in CHECKLISTS:
        raise ValueError("Unknown harness")
    os.close(open_directory(root, private=True))
    for directory in (root / "raw", root / "work"):
        directory.mkdir(mode=0o700)
    if mode == "help":
        return [harness, "--help"]
    for name in ("collector.py", "private_io.py"):
        with open_private(root / name) as file:
            file.write((KIT / name).read_bytes())
    hook = [sys.executable, str(root / "collector.py"), "--event"]
    if harness == "claude":
        def hooks(events, marker=False):
            return {event: [{"hooks": [{"type": "command", "timeout": 3,
                    "command": shlex.join(hook + [("project-" if marker else "") + event])}]}]
                    for event in events}
        write_json(root / "launch-settings.json", {"hooks": hooks(CLAUDE_EVENTS)})
        (root / "work/.claude").mkdir(mode=0o700)
        write_json(root / "work/.claude/settings.json", {"hooks": hooks(("UserPromptSubmit", "Stop"), True)})
        return ["claude", "--settings", str(root / "launch-settings.json")]
    if harness == "codex":
        write_json(root / "notify-chain.json", read_notify(home))
        # Literal Unicode avoids JSON's surrogate-pair escapes, which TOML rejects.
        trust = "projects." + json.dumps(str(root / "work"), ensure_ascii=False) + '.trust_level="trusted"'
        notify = "notify=" + json.dumps(hook + ["CodexNotify", "--"], ensure_ascii=False)
        return ["codex", "-c", trust, "-c", notify] + (["-c", "tui.notifications=true"] if mode == "approvals" else [])
    if harness == "opencode":
        port = free_port() if port is None else port
        validate_port(port)
        write_json(root / "endpoint.json", {"hostname": "127.0.0.1", "port": port, "doc": "/doc",
                                           "port_selection": "ephemeral bind released before launch; race possible"})
        return ["opencode", "--port", str(port), "--hostname", "127.0.0.1"]
    raise ValueError("Unknown harness")


def validate_port(port):
    if type(port) is not int or not 1 <= port <= 65535:
        raise ValueError("Invalid loopback port")


def valid_stream_path(path):
    return (isinstance(path, str) and re.fullmatch(r"/[A-Za-z0-9_/-]+", path) is not None
            and "//" not in path)


def discover_streams(doc):
    if not isinstance(doc, dict) or not isinstance(doc.get("paths"), dict):
        raise ValueError("Expected an OpenAPI paths object in /doc")
    accepted, refused = [], []
    for path, item in doc["paths"].items():
        if not isinstance(item, dict) or not isinstance(item.get("get"), dict):
            continue
        responses = item["get"].get("responses", {})
        if not isinstance(responses, dict):
            continue
        sse = any(isinstance(response, dict) and isinstance(response.get("content"), dict)
                  and "text/event-stream" in response["content"] for response in responses.values())
        if sse:
            (accepted if valid_stream_path(path) else refused).append(path)
    return accepted, refused


def curl_command(port, path):
    validate_port(port)
    if not valid_stream_path(path):
        raise ValueError("Only literal loopback-relative SSE paths are allowed")
    # -q disables .curlrc, including user proxy, redirects and output directives.
    return ["curl", "-q", "-N", "--silent", "--show-error", "--fail", "--noproxy", "*",
            "--proto", "=http", "--max-redirs", "0", "--connect-timeout", "2", "--max-time", "900",
            "http://127.0.0.1:" + str(port) + path]


def fetch_doc(url, spawn: Callable = subprocess.Popen, limit=2 * 1024 * 1024):
    match = re.fullmatch(r"http://127\.0\.0\.1:([0-9]+)/doc", url)
    if match is None:
        raise ValueError("Only the selected loopback /doc is allowed")
    command = curl_command(int(match[1]), "/doc")
    command[command.index("--max-time") + 1] = "2"
    process = spawn(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL, close_fds=True)
    assert process.stdout is not None
    data = bytearray()
    try:
        # Unlike a socket read timeout, this also bounds a slowly trickling response.
        deadline = time.monotonic() + 2
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            while time.monotonic() < deadline:
                if not selector.select(timeout=0.05):
                    continue
                chunk = os.read(process.stdout.fileno(), min(65536, limit + 1 - len(data)))
                if not chunk:
                    if process.wait(timeout=1) != 0:
                        raise OSError("Loopback /doc not ready")
                    return bytes(data)
                data.extend(chunk)
                if len(data) > limit:
                    raise ValueError("/doc exceeds 2 MiB")
            raise OSError("Loopback /doc timed out")
    finally:
        try:
            reap(process)
        finally:
            process.stdout.close()


class Streams:
    """One bounded supervisor; only retained Popen objects are ever signalled."""
    def __init__(self, root, port, fetch=fetch_doc, spawn: Callable = subprocess.Popen, byte_limit=32 * 1024 * 1024,
                 readiness_seconds: float = 30, duration: float = 900):
        validate_port(port)
        self.root, self.port, self.fetch, self.spawn = root, port, fetch, spawn
        self.byte_limit, self.readiness_seconds, self.duration = byte_limit, readiness_seconds, duration
        self.stop = threading.Event()
        self.thread = None
        self.polls = None

    def start(self):
        self.thread = threading.Thread(target=self.collect, name="private-sse-capture")
        self.thread.start()

    def close(self):
        self.stop.set()
        if self.thread is not None:
            self.thread.join()

    def collect(self):
        report = {"paths": [], "refused_paths": [], "streams": [], "result": "stopped"}
        owned = []
        try:
            deadline = time.monotonic() + self.readiness_seconds
            doc = None
            while not self.stop.is_set() and time.monotonic() < deadline:
                try:
                    doc = self.fetch("http://127.0.0.1:" + str(self.port) + "/doc")
                    break
                except OSError:
                    self.stop.wait(min(0.1, max(0, deadline - time.monotonic())))
            if doc is None:
                report["result"] = "stopped" if self.stop.is_set() else "readiness timeout"
                return
            with open_private(self.root / "raw/doc.json") as file:
                file.write(doc)
            parsed = json.loads(doc)
            paths, refused = discover_streams(parsed)
            report.update(paths=paths, refused_paths=refused, result="collected" if paths else "no SSE paths")
            if len(paths) > 16:
                report["result"] = "stream limit exceeded (16); no collectors started"
                return
            with selectors.DefaultSelector() as selector:
                for index, path in enumerate(paths):
                    file = open_private(self.root / "raw" / ("stream-" + str(index) + ".sse"))
                    try:
                        process = self.spawn(curl_command(self.port, path), stdin=subprocess.DEVNULL,
                                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, close_fds=True)
                    except BaseException:
                        file.close()
                        raise
                    item = {"path": path, "file": "raw/stream-" + str(index) + ".sse", "bytes": 0,
                            "reason": "stopped"}
                    report["streams"].append(item)
                    owned.append((process, file, item))
                    assert process.stdout is not None
                    selector.register(process.stdout, selectors.EVENT_READ, (process, file, item))
                # Poll failures must not interrupt either normal SSE collector.
                self.polls = SessionPolls(self.root, self.port, parsed, spawn=self.spawn, duration=self.duration)
                try:
                    self.polls.start()
                except (OSError, RuntimeError):
                    report["polling"] = "poll worker start failed; streams continue"
                deadline = time.monotonic() + self.duration
                while (selector.get_map() or self.polls.active()) and not self.stop.is_set() and time.monotonic() < deadline:
                    for key, _ in selector.select(timeout=0.1):
                        process, file, item = key.data
                        data = os.read(key.fd, min(65536, self.byte_limit - item["bytes"]))
                        file.write(data)
                        item["bytes"] += len(data)
                        if not data or item["bytes"] >= self.byte_limit:
                            item["reason"] = "byte limit" if data else "EOF (not a success signal)"
                            selector.unregister(key.fileobj)
                if time.monotonic() >= deadline:
                    for _, _, item in owned:
                        if item["reason"] == "stopped":
                            item["reason"] = "time limit"
        except (OSError, ValueError, TypeError):
            report["result"] = "collection failed (document, command or filesystem rejected)"
        except subprocess.TimeoutExpired:
            report["result"] = "owned /doc collector cleanup failed; no PID persisted or retried"
        finally:
            if self.polls is not None:
                try:
                    self.polls.close()
                except (OSError, ValueError):
                    report["polling"] = "private poll report storage failed; missing evidence"
            for process, file, item in owned:
                try:
                    item["collector_exit"] = reap(process)
                except (OSError, subprocess.TimeoutExpired):
                    item["cleanup"] = "owned handle could not be reaped; no PID persisted or retried"
                finally:
                    process.stdout.close()
                    file.close()
            write_json(self.root / "streams.json", report, replace=True)


def run(harness, *, home=None, parent=None, runner=subprocess.run, output=None, environ=None,
        mode="normal", evidence_runner=None):
    output = sys.stdout if output is None else output
    environ = os.environ if environ is None else environ
    home = Path.home() if home is None else Path(home)
    parent = Path(tempfile.gettempdir()).resolve() if parent is None else Path(parent)
    root = create_capture(parent, [KIT.parents[1].parent], harness)
    print("PRIVATE raw capture: may contain prompts, code, credentials, paths and account/session identifiers.", file=output)
    print("Nothing is uploaded. Never commit raw files or paste their contents. Use throwaway data only.", file=output)
    print("Capture directory: " + str(root), file=output)
    print("Send only the directory path, NOT its contents. Review privately before any later sharing.", file=output)
    if mode == "help":
        print("Help evidence only: no prompt or session arguments; bounded private output, never printed.", file=output)
        print("No login/trust/upgrade/configuration response is allowed; blocked help is missing evidence.", file=output)
    elif harness == "claude":
        print("You may accept Claude Code's trust prompt ONLY for this capture's throwaway folder (work/).", file=output)
        print("Claude records trust in ~/.claude.json (its own state, rewritten each run), not settings.json.", file=output)
        print("If asked to log in, upgrade, trust another folder, or write global config: stop; do not accept.", file=output)
    else:
        print("If asked to log in, upgrade, trust a directory, or write global config: stop; do not accept.", file=output)
    checklist = (("Wait for --help to exit; return only the directory path and blocked steps.",)
                 if mode == "help" else CHECKLISTS[harness])
    if mode == "approvals":
        print("Approval evidence: notifications enabled for this launch only; PTY output/OSC 9 stay private.", file=output)
        print("Keep this terminal unfocused while approval is pending; approve once, never always/global changes.", file=output)
    for index, scenario in enumerate(checklist, 1):
        print(str(index) + ". " + scenario, file=output)
    if harness == "opencode" and mode == "normal":
        print("No documented TUI-selected-session GET: list/status capture is not selection authority.", file=output)
        print("Return only the capture directory path and blocked steps; raw/ responses stay private, never paste.",
              file=output)
    print("Capture is not proof of hook merging, status support or global immutability until reviewed.", file=output)
    output.flush()
    before, streams, result = None, None, 1
    before_keys, after_keys = {}, {}
    try:
        before = snapshot(home, structures=before_keys)
        write_json(root / "checksums-before.json", before)
        if any(value == "unreadable" for value in before_keys.values()):
            raise ValueError("Unreadable configuration before launch")
        if any(environ.get(name) for name in ("CODEX_HOME", "CLAUDE_CONFIG_DIR", "OPENCODE_CONFIG", "OPENCODE_CONFIG_DIR",
                                               "OPENCODE_CONFIG_CONTENT")):
            raise ValueError("Custom configuration locations are unsupported; refusing launch")
        argv = prepare(harness, root, home, mode=mode)
        write_json(root / "launch.json", {"argv": argv, "cwd": str(root / "work"), "checklist": checklist, "mode": mode})
        if harness == "opencode" and mode == "normal":
            streams = Streams(root, int(argv[2]))
            streams.start()
        if mode == "normal":
            result = runner(argv, cwd=str(root / "work"), check=False).returncode
        else:
            collect = evidence_runner or (capture_help if mode == "help" else capture_approvals)
            result = collect(argv, root=root, env=dict(environ))
    except KeyboardInterrupt:
        print("Interrupted; cleaning up owned collectors and comparing configurations.", file=output)
        result = 130
    except (OSError, ValueError):
        print("Launch refused/failed: dependency, configuration or filesystem check failed; no automatic retry.", file=output)
    finally:
        if streams is not None:
            try:
                streams.close()
            except (OSError, subprocess.TimeoutExpired):
                print("Collector cleanup failed; no PID-based cleanup attempted.", file=output)
                result = 1
        after = snapshot(home, structures=after_keys)
        status = compare(before, after) if before is not None else dict.fromkeys(CONFIGS, "unreadable before launch")
        changes = changed_names(before_keys, after_keys)
        for relative in CONFIGS:
            if before_keys.get(relative, "unreadable") == "unreadable":
                status[relative] = "unreadable before launch"
            if after_keys[relative] == "unreadable":
                status[relative] = "unreadable after launch"
                if before_keys.get(relative, "unreadable") == "unreadable":
                    status[relative] = "unreadable before and after launch"
            print(relative + ": " + status[relative], file=output)
            if changes[relative] == "unreadable":
                print("  names: unreadable", file=output)
            else:
                for category, names in changes[relative].items():
                    print("  " + category + ": " + (", ".join(names) if names else "(none)"), file=output)
        write_json(root / "checksums.json", {"before": before, "after": after, "status": status, "changes": changes})
        print("Capture directory: " + str(root) + "\nSend only the directory path, NOT its contents.", file=output)
        output.flush()
    return result


def main(harness, *, mode="normal"):
    if len(sys.argv) != 1 or sys.version_info < (3, 11):
        print("Run without arguments using Python 3.11+. See the English README.", file=sys.stderr)
        return 2
    def interrupted(signum, frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupted)
    try:
        return run(harness, mode=mode)
    except (OSError, ValueError):
        print("Cannot safely create/write private capture; no automatic retry. See README.", file=sys.stderr)
        return 1
