import importlib.util
from pathlib import Path
import unittest
import os,shutil,subprocess,sys,tempfile,time,select

path = Path(__file__).parents[1] / "runtime-benchmark.py"
spec = importlib.util.spec_from_file_location("runtime_benchmark", path)
benchmark = importlib.util.module_from_spec(spec)
spec.loader.exec_module(benchmark)

class RuntimeBenchmarkTests(unittest.TestCase):
    def test_complete_matrix_and_matched_comparison_are_not_deduplicated_away(self):
        trials = benchmark.trials()
        self.assertEqual(len(trials), 180)
        baseline = [t for t in trials if t["cadence"] == 120]
        self.assertEqual(len(baseline), 60)
        for count in [1,8,32]:
            for grid in [(80,24),(160,50)]:
                for visible in [False,True]:
                    matches = [t for t in baseline if t["sessions"]==count and (t["columns"],t["rows"])==grid and t["visible"]==visible]
                    self.assertEqual(sorted(t["repeat"] for t in matches), list(range(5)))
        for rate in [120,60,30]:
            self.assertEqual(len([t for t in trials if t["cadence"]==rate and t["sessions"]==32 and t["columns"]==160 and t["visible"]]),5)
        self.assertTrue(all(t["warmup"]==30 and t["seconds"]==60 for t in trials))
        for cadence in [120,60,30]:
            self.assertEqual(len([t for t in trials if t["cadence"]==cadence]),60)
    def test_quantiles_use_observed_samples_and_never_invent_missing_data(self):
        self.assertEqual(benchmark.quantile(list(range(1,101)),.95),95)
        self.assertIsNone(benchmark.quantile([],.95))
    def test_candidate_cannot_qualify_from_feed_only_or_missing_measurements(self):
        self.assertFalse(benchmark.qualifies(100,70,10,10,attributed_visible=False))
        self.assertFalse(benchmark.qualifies(100,70,10,None,attributed_visible=True))
        self.assertFalse(benchmark.qualifies(100,90,10,10,attributed_visible=True))
        self.assertFalse(benchmark.qualifies(100,70,10,12,attributed_visible=True))
        self.assertFalse(benchmark.qualifies(100,70,10,10,attributed_visible=True))
        self.assertTrue(benchmark.qualifies(100,70,10,10,attributed_visible=True,switch_p95=100,foreground_p95=200))
    def test_results_with_wrong_grid_or_short_duration_are_rejected(self):
        condition={"columns":80,"rows":24,"sessions":8,"seconds":60}
        good={"columns":80,"rows":24,"sessions":8,"duration":60,"input_ms":[10],"history_rows":2000,"client_eof":False}
        benchmark.validate_result(condition,good)
        for key,value in [("columns",81),("duration",59),("history_rows",1999),("client_eof",True)]:
            with self.subTest(key=key),self.assertRaises(ValueError):
                benchmark.validate_result(condition,dict(good,**{key:value}))

    @unittest.skipUnless(sys.platform=="darwin", "macOS mapped-executable guard")
    def test_builder_refuses_its_running_fixture_without_replacing_or_stopping_it(self):
        with tempfile.TemporaryDirectory(prefix="mhp-live-") as temporary:
            binary = Path(temporary) / "owned fixture"
            source = Path(temporary) / "owned.c"
            source.write_text('#include <stdio.h>\n#include <unistd.h>\nint main(void) { puts("READY"); fflush(stdout); for (;;) pause(); }\n')
            # Build an owned executable instead of relocating an Apple system
            # binary, whose execution policy can differ on a Cloud worker.
            subprocess.run(["xcrun", "clang", str(source), "-o", str(binary)], check=True, capture_output=True, timeout=30)
            before = binary.read_bytes()
            child = subprocess.Popen([str(binary)], stdout=subprocess.PIPE)
            try:
                self.assertTrue(select.select([child.stdout], [], [], 10)[0], "Owned fixture never became ready")
                self.assertEqual(child.stdout.readline(), b"READY\n")
                self.assertIsNone(child.poll(), "Owned fixture exited before the mapped-executable check")
                with self.assertRaises(RuntimeError): benchmark.assert_not_running([binary])
                self.assertIsNone(child.poll()); self.assertEqual(binary.read_bytes(), before)
            finally:
                if child.poll() is None: child.terminate()
                child.wait(timeout=5)
                child.stdout.close()

    @unittest.skipUnless(os.name=="posix", "PTY workload")
    def test_echo_tag_is_child_confirmed_and_audits_stay_in_private_fixture_directories(self):
        import pty,json
        for permissions in (0o700,0o755):
            with self.subTest(permissions=permissions),tempfile.TemporaryDirectory(prefix="mhp-echo-") as directory:
                root=Path(directory);root.chmod(permissions)
                script=root/"workload.py";shutil.copyfile(path.parent/"runtime/workload.py",script)
                master,slave=pty.openpty()
                child=subprocess.Popen([sys.executable,"-B",str(script),"busy","80"],stdin=slave,stdout=slave,stderr=slave)
                os.close(slave)
                def read_until(marker):
                    data=b"";until=time.monotonic()+5
                    while marker not in data:
                        if time.monotonic()>until:raise AssertionError("owned marker deadline")
                        ready,_,_=select.select([master],[],[],.05)
                        if ready:data+=os.read(master,65536)
                        if len(data)>1048576:raise AssertionError("owned output bound")
                    return data
                try:
                    initial=read_until(b"MH_BUSY_");self.assertNotIn(b"E000099Z",initial)
                    os.write(master,b"99\n")
                    self.assertIn(b"E000099Z",read_until(b"E000099Z"))
                finally:
                    child.terminate();child.wait(timeout=5);os.close(master)
                audit=root/"child-busy.jsonl"
                if permissions==0o700:
                    self.assertTrue(audit.exists())
                    self.assertTrue(any(v.get("stage")=="applied" and v.get("value")==99 for v in map(json.loads,audit.read_text().splitlines())))
                    self.assertEqual(audit.stat().st_mode&0o777,0o600)
                else:self.assertFalse(audit.exists(),"Audit escaped the private fixture directory")
