import copy
import contextlib
import hashlib
import io
import json
import tempfile
from unittest.mock import patch
import importlib.util
import unittest
from pathlib import Path


def load_summary():
    path = Path(__file__).resolve().parents[1] / "summarize-runtime.py"
    spec = importlib.util.spec_from_file_location("runtime_summary", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def record(condition, index=0):
    condition = dict(condition, namespace="private-fixture")
    rate = condition["cadence"]
    start = 1000 + index * 100
    app = dict(pid=10, uptime=start, cpu_seconds=2, footprint=10485760,
               counts=dict(inputSent=0, presentationApplied=10), columns=condition["columns"], rows=condition["rows"],
               library=dict(counts=dict(branchRead=0)), modelVisible=condition["visible"],
               windowVisible=condition["visible"], occluded=not condition["visible"],
               lowPower=False, thermal=0, screen=dict(width=1512, height=982, scale=2),
               displayRefreshHz=120, font="fixture-font", fontSize=11,
               metalRenderer=False, renderLoop=False, reduceMotion=False)
    end = copy.deepcopy(app)
    end.update(uptime=start+60, cpu_seconds=2+{120:24,60:18,30:12}[rate],
               duration=60, columns=condition["columns"], rows=condition["rows"],
               sessions=condition["sessions"], history_rows=2000, client_eof=False,
               input_ms=[{120:10,60:11,30:20}[rate]]*120,
               switch_ms=[100]*10 if condition["visible"] and condition["sessions"]>1 else [],
               resources=[])
    end["counts"]["inputSent"] = 120
    end["counts"]["presentationApplied"] = 1010
    end["library"]["counts"]["branchRead"] = 30 if condition["visible"] else 0
    host_start = dict(pid=20, uptime=start-.002, cpu_seconds=1, footprint=10485760,
                      counts=dict(encode=0, fullResync=0), lowPower=False, thermal=0)
    host_end = copy.deepcopy(host_start)
    host_end.update(uptime=start+60.002, cpu_seconds=1+{120:12,60:9,30:6}[rate])
    host_end["counts"] = dict(encode=rate*60, fullResync=2)
    return dict(condition=condition, label="trial-%02d"%index,
                build_manifest_sha256="a"*64, success=True, cleanup_joined=True,
                app_start=app, app_end=end, host_samples=[host_start,host_end],
                host_pid=20, process_counts=[condition["sessions"]+2],
                power_before="AC", power_after="AC", load_before=[2,2,2], load_after=[2,2,2],
                root="/private/tmp/private-fixture", started_utc="2026-10-29T15:00:00Z")


class RuntimeSummaryTests(unittest.TestCase):
    def setUp(self):
        self.module = load_summary()

    def test_collector_metadata_exports_and_preserves_initial_snapshot_on_resume(self):
        # Breaks when collection omits export provenance or resumption replaces it.
        benchmark = self.module.benchmark
        with tempfile.TemporaryDirectory(prefix="mhp-metadata-") as directory:
            work = Path(directory)
            payload = b"synthetic executable fixture"
            digest = hashlib.sha256(payload).hexdigest()
            manifest = dict(commit="synthetic-source", source_hashes={}, driver_sources={},
                            variants={str(rate): dict(executable_sha256=digest) for rate in (120,60,30)},
                            app_executable_sha256=digest, swiftterm="synthetic-pin",
                            app_unchanged_bodies=[], instrumentation=[])
            manifest_bytes = json.dumps(manifest).encode()
            manifest_sha = hashlib.sha256(manifest_bytes).hexdigest()
            (work/"build-manifest.json").write_bytes(manifest_bytes)
            for relative in ["build/Owned App.app/Contents/MacOS/benchmark-app"] + ["build/%d/Owned Host.app/Contents/MacOS/benchmark-host"%rate for rate in (120,60,30)]:
                binary = work/relative
                binary.parent.mkdir(parents=True, exist_ok=True)
                binary.write_bytes(payload)
            results = work/"results"
            results.mkdir()

            def acquire(condition, label):
                value = record(condition, int(label.split("-")[-1]) if label.startswith("trial-") else 0)
                value.update(label=label, build_manifest_sha256=manifest_sha)
                if label == "foreground":
                    value["foreground"] = dict(backgroundSeconds=300, return_to_new_echo_ms=[90,100,110])
                (results/(label+".json")).write_text(json.dumps(value))

            with patch.object(benchmark, "WORK", work), patch.object(benchmark, "run_trial", side_effect=acquire), \
                 patch.object(benchmark, "power_source", side_effect=["AC", "battery"]), contextlib.redirect_stdout(io.StringIO()):
                benchmark.run_all()
                self.assertTrue((work/"machine-initial.json").exists(), "Fresh collection omitted export metadata")
                initial = (work/"machine-initial.json").read_bytes()
                with patch("sys.argv", ["summary", "--runtime", str(work), "--output", str(work/"export")]):
                    self.module.main()
                exported = json.loads((work/"export/matrix.json").read_text())
                self.assertEqual(exported["trial_count"], 180)
                self.assertEqual(exported["machine"]["power_source"], "AC")
                benchmark.run_all()
                self.assertEqual((work/"machine-initial.json").read_bytes(), initial)
                self.assertEqual(json.loads((work/"machine.json").read_text())["power_source"], "battery")

    def test_requires_the_entire_matrix_and_all_five_distinct_repeats(self):
        records = [record(c,i) for i,c in enumerate(self.module.benchmark.trials())]
        with self.assertRaises(ValueError):
            self.module.aggregate(records[:-1], None, "a"*64)
        records[-1] = copy.deepcopy(records[-2])
        with self.assertRaises(ValueError):
            self.module.aggregate(records, None, "a"*64)

    def test_rejects_unjoined_or_mismatched_builds_without_silent_exclusion(self):
        c = self.module.benchmark.trials()[0]
        r = record(c)
        r["cleanup_joined"] = False
        with self.assertRaises(ValueError):
            self.module.summarize_trial(r,"a"*64)
        r = record(c)
        with self.assertRaises(ValueError):
            self.module.summarize_trial(r,"b"*64)

    def test_keeps_proxy_numeric_gates_separate_from_visible_acceptance(self):
        records = [record(c,i) for i,c in enumerate(self.module.benchmark.trials())]
        foreground = record(dict(cadence=120,sessions=32,columns=160,rows=50,
                                 visible=True,repeat=0,warmup=30,seconds=60,foregroundReturns=3))
        foreground["label"] = "foreground"
        foreground["foreground"] = dict(backgroundSeconds=300, return_to_new_echo_ms=[90,100,110])
        result = self.module.aggregate(records,foreground,"a"*64)
        self.assertEqual(result["trial_count"],180)
        self.assertEqual(len(result["cells"]),36)
        self.assertTrue(all(c["repeat_count"]==5 for c in result["cells"]))
        self.assertTrue(all(not c["selection_gate_pass"] for c in result["comparisons"]))
        self.assertTrue(any(c["cpu_gate_pass"] and c["input_proxy_gate_pass"]
                            for c in result["comparisons"] if c["cadence"]==60))
        self.assertTrue(all(not c["input_proxy_gate_pass"]
                            for c in result["comparisons"] if c["cadence"]==30))
        self.assertEqual(result["decision"],"retain120")
        self.assertNotIn("private-fixture",str(result))
        self.assertEqual(result["foreground"]["echo_proxy_ms"],[90,100,110])

    def test_aborted_input_window_remains_a_candidate_failure_after_replacement(self):
        records = [record(c,i) for i,c in enumerate(self.module.benchmark.trials())]
        failed = copy.deepcopy(next(r for r in records if r["condition"]["cadence"]==30))
        failed.update(success=False,error='deadline("E000074Z")')
        del failed["app_end"]
        result = self.module.aggregate(records,None,"a"*64,failed_records=[failed])
        self.assertEqual(result["failed_attempt_count"],1)
        self.assertEqual(sum(c["failed_attempt_count"] for c in result["cells"]),1)
        self.assertTrue(all(not c["candidate_reliability_gate_pass"]
                            for c in result["comparisons"] if c["cadence"]==30))

    def test_foreground_requires_the_matched_120_32pty_visible_configuration(self):
        records = [record(c,i) for i,c in enumerate(self.module.benchmark.trials())]
        foreground = record(dict(cadence=60,sessions=32,columns=160,rows=50,
                                 visible=True,repeat=0,warmup=30,seconds=60,foregroundReturns=3))
        foreground["label"] = "foreground"
        foreground["foreground"] = dict(backgroundSeconds=300,return_to_new_echo_ms=[90,100,110])
        with self.assertRaises(ValueError):
            self.module.aggregate(records,foreground,"a"*64)

    def test_rejects_wrong_measured_start_grid_even_if_reattachment_grid_is_correct(self):
        r = record(self.module.benchmark.trials()[0])
        r["app_start"]["columns"] = 80
        r["app_start"]["rows"] = 24
        with self.assertRaises(ValueError):
            self.module.summarize_trial(r,"a"*64)

    def test_cpu_uses_actual_monotonic_durations_and_p95_is_nearest_rank(self):
        r = record(self.module.benchmark.trials()[0])
        r["app_end"]["input_ms"] = list(range(1,121))
        summary = self.module.summarize_trial(r,"a"*64)
        self.assertAlmostEqual(summary["app_cpu_percent"],40)
        self.assertAlmostEqual(summary["host_cpu_percent"],1200/60.004)
        self.assertEqual(summary["input_proxy_p50_ms"],60)
        self.assertEqual(summary["input_proxy_p95_ms"],114)
        self.assertAlmostEqual(summary["sum_sampled_peak_footprint_mib"],20)


if __name__ == "__main__":
    unittest.main()
