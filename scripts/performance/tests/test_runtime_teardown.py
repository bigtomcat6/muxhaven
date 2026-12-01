import importlib.util,subprocess,tempfile,time,unittest
from pathlib import Path
path=Path(__file__).parents[1]/"runtime-benchmark.py"
spec=importlib.util.spec_from_file_location("runtime_teardown",path)
module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)

class RuntimeTeardownTests(unittest.TestCase):
    def test_completed_owned_gui_can_use_the_existing_rpc_cleanup_envelope(self):
        with tempfile.TemporaryDirectory(prefix="mhp-quit-") as directory:
            root=Path(directory);source=root/"wait.c";binary=root/"wait"
            source.write_text("#include <unistd.h>\nint main(void){sleep(16);return 0;}\n")
            subprocess.run(["/usr/bin/xcrun","clang",str(source),"-o",str(binary)],check=True,capture_output=True)
            owned=root/"owned.app"
            child=subprocess.Popen(["/usr/bin/open","-n",str(owned)],executable=str(binary))
            started=time.monotonic()
            try:
                self.assertEqual(module.wait_for_gui_exit(child),0)
                self.assertGreaterEqual(time.monotonic()-started,16)
            finally:
                if child.poll() is None:child.terminate()
                child.wait(timeout=5)
    def test_other_process_deadlines_remain_unchanged(self):
        child=subprocess.Popen(["/bin/sleep","16"])
        try:
            with self.assertRaises(subprocess.TimeoutExpired):child.wait(timeout=.05)
            self.assertIsNone(child.poll())
        finally:child.terminate();child.wait(timeout=5)
