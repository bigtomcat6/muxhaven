import importlib.util
import json
import subprocess
import select
import sys
import tempfile
import unittest
import io
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch


def load_benchmark():
    source = Path(__file__).resolve().parents[1] / "runtime-benchmark.py"
    spec = importlib.util.spec_from_file_location("runtime_failure", source)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class RuntimeFailureTests(unittest.TestCase):
    def test_setup_and_cleanup_io_failures_do_not_orphan_the_owned_host(self):
        # Breaks if launch precedes cleanup ownership, or cleanup I/O masks/replaces it.
        for fault in ("metadata", "event", "stop", "receipt", "gui-join", "cleanup-log"):
            with self.subTest(fault=fault), tempfile.TemporaryDirectory(prefix="mhp-failure-") as directory:
                module = load_benchmark()
                work = Path(directory)
                (work / "build-manifest.json").write_text("{}")
                children = []
                original_popen = subprocess.Popen
                original_mkdtemp = tempfile.mkdtemp
                original_touch = Path.touch
                original_write = Path.write_text
                original_open = Path.open

                class UnjoinedGUI:
                    def poll(self):
                        return None

                    def wait(self, timeout):
                        raise subprocess.TimeoutExpired("owned GUI", timeout)

                def launch(*args, **kwargs):
                    if fault == "gui-join" and children:
                        return UnjoinedGUI()
                    if fault == "gui-join":
                        (Path(args[0][1])/"measure-ready.json").write_text("{}")
                    child = original_popen([sys.executable, "-B", "-c",
                        "import signal,sys,time; signal.signal(signal.SIGTERM, lambda *_: sys.exit(0)); print('ready',flush=True); time.sleep(30)"], stdout=subprocess.PIPE)
                    children.append(child)
                    if not select.select([child.stdout], [], [], 5)[0]:
                        raise AssertionError("Controlled child did not become ready")
                    self.assertEqual(child.stdout.readline(), b"ready\n")
                    child.stdout.close()
                    return child

                def run(command, **kwargs):
                    if command[-1] == "cleanup":
                        for child in children:
                            if child.poll() is None:
                                child.terminate()
                    elif command[-1] != "seed" and command[0] != "/usr/bin/git":
                        raise AssertionError("Unexpected external operation")
                    return subprocess.CompletedProcess(command, 0)

                def wait_file(*args, **kwargs):
                    if fault == "gui-join":
                        return {}
                    raise RuntimeError("readiness failure")

                def power():
                    if fault == "metadata":
                        raise RuntimeError("metadata failure")
                    return "AC"

                def event(*args):
                    if fault == "event":
                        raise RuntimeError("event failure")

                def open_file(path, *args, **kwargs):
                    if fault == "cleanup-log" and path.name == "cleanup.log":
                        raise OSError("cleanup log failure")
                    return original_open(path, *args, **kwargs)

                def touch(path, *args, **kwargs):
                    if fault == "stop" and path.name == "stop":
                        raise OSError("stop write failure")
                    return original_touch(path, *args, **kwargs)

                def write(path, *args, **kwargs):
                    if fault == "receipt" and path.parent.name == "results":
                        raise OSError("receipt write failure")
                    return original_write(path, *args, **kwargs)

                error = None
                diagnostics = io.StringIO()
                try:
                    with redirect_stderr(diagnostics), patch.object(module, "WORK", work), \
                         patch.object(module.tempfile, "mkdtemp", side_effect=lambda **kw: original_mkdtemp(prefix="owned-", dir=work)), \
                         patch.object(module.subprocess, "Popen", side_effect=launch), \
                         patch.object(module.subprocess, "run", side_effect=run), \
                         patch.object(module, "power_source", side_effect=power), \
                         patch.object(module, "event", side_effect=event), \
                         patch.object(module, "wait_file", side_effect=wait_file), \
                         patch.object(module, "host_sample", side_effect=RuntimeError("measurement failure")), \
                         patch.object(Path, "touch", touch), patch.object(Path, "write_text", write), patch.object(Path, "open", open_file):
                        try:
                            module.run_trial(dict(cadence=120, sessions=1, columns=80, rows=24, visible=True, repeat=0, warmup=30, seconds=60), "trial-00")
                        except Exception as caught:
                            error = caught
                    self.assertTrue(all(child.poll() is not None for child in children), "Owned Host escaped cleanup")
                    self.assertIsInstance(error, RuntimeError, "Cleanup I/O replaced the acquisition failure")
                    expected = fault + " failure" if fault in ("metadata", "event") else "readiness failure"
                    if fault == "gui-join":
                        expected = "measurement failure"
                    self.assertIn(expected, str(error))
                    if children and fault != "receipt":
                        receipt = json.loads((work / "results/trial-00.json").read_text())
                        self.assertFalse(receipt["success"])
                        self.assertEqual(receipt["cleanup_joined"], fault != "gui-join")
                        if fault == "stop":
                            self.assertIn("stop write failure", receipt["cleanup_error"])
                    if fault == "receipt":
                        # Python 3.11+ attaches notes; Cloud's system Python 3.9
                        # uses the production stderr fallback for the same error.
                        detail = "\n".join(getattr(error, "__notes__", [])) + diagnostics.getvalue()
                        self.assertIn("receipt write failure", detail)
                finally:
                    for child in children:
                        if child.poll() is None:
                            child.terminate()
                        child.wait(timeout=5)
