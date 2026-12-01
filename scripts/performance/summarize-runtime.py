#!/usr/bin/env python3
"""Validate and export the complete owned native matrix without private paths."""
import argparse
import csv
import hashlib
import importlib.util
import json
import math
import statistics
from collections import defaultdict
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "runtime_benchmark", Path(__file__).with_name("runtime-benchmark.py"))
benchmark = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(benchmark)
CONDITION_KEYS = ("cadence", "sessions", "columns", "rows", "visible", "repeat", "warmup", "seconds")


def clean_condition(record):
    return {key: record["condition"][key] for key in CONDITION_KEYS}


def cell_key(condition):
    return tuple(condition[key] for key in ("sessions", "columns", "rows", "visible", "cadence"))


def bounds(values):
    return {"median": statistics.median(values), "min": min(values), "max": max(values)}


def count_delta(first, last, name):
    value = last.get("counts", {}).get(name, 0) - first.get("counts", {}).get(name, 0)
    if value < 0:
        raise ValueError("Counter moved backwards: " + name)
    return value


def measurement_metrics(record):
    """Arithmetic only; callers must explicitly qualify or label an excluded window."""
    start, end = record["app_start"], record["app_end"]
    host_start, host_end = record["host_samples"][0], record["host_samples"][-1]
    app_seconds, host_seconds = end["uptime"]-start["uptime"], host_end["uptime"]-host_start["uptime"]
    if min(app_seconds, host_seconds) <= 0:
        raise ValueError("Non-positive CPU window")
    app_cpu = 100*(end["cpu_seconds"]-start["cpu_seconds"])/app_seconds
    host_cpu = 100*(host_end["cpu_seconds"]-host_start["cpu_seconds"])/host_seconds
    if any(not math.isfinite(v) or v < 0 for v in (app_cpu, host_cpu)):
        raise ValueError("Invalid cumulative CPU measurement")
    app_samples = [start, end] + end["resources"]
    host_samples = record["host_samples"]
    inputs, switches = end["input_ms"], end["switch_ms"]
    for value in inputs + switches:
        if not math.isfinite(value) or value < 0:
            raise ValueError("Invalid latency observation")
    app_peak = max(s["footprint"] for s in app_samples)
    host_peak = max(s["footprint"] for s in host_samples)
    if min(app_peak, host_peak) <= 0:
        raise ValueError("Missing physical footprint")
    result = dict(
        label=record["label"], condition=clean_condition(record),
        app_cpu_percent=app_cpu, host_cpu_percent=host_cpu, combined_cpu_percent=app_cpu+host_cpu,
        app_window_seconds=app_seconds, host_window_seconds=host_seconds,
        host_lead_at_start_ms=1000*(start["uptime"]-host_start["uptime"]),
        host_lag_at_end_ms=1000*(host_end["uptime"]-end["uptime"]),
        sum_sampled_peak_footprint_mib=(app_peak+host_peak)/1048576,
        app_sampled_peak_footprint_mib=app_peak/1048576,
        host_sampled_peak_footprint_mib=host_peak/1048576,
        input_proxy_p50_ms=benchmark.quantile(inputs, .5),
        input_proxy_p95_ms=benchmark.quantile(inputs, .95),
        busy_to_idle_proxy_p95_ms=benchmark.quantile(switches, .95),
        input_echo_samples_ms=inputs, busy_to_idle_samples_ms=switches,
        encode_count=count_delta(host_start, host_end, "encode"),
        resync_count=count_delta(host_start, host_end, "fullResync"),
        presentation_count=count_delta(start, end, "presentationApplied"),
        branch_read_count=count_delta(start["library"], end["library"], "branchRead"),
        process_count_min=min(record["process_counts"]), process_count_max=max(record["process_counts"]),
        history_rows=end["history_rows"],
        power_before=record["power_before"], power_after=record["power_after"],
        load1_before=record["load_before"][0], load1_after=record["load_after"][0],
        thermal_max=max(s["thermal"] for s in app_samples+host_samples),
        low_power_observed=any(s["lowPower"] for s in app_samples+host_samples),
        occluded_samples=sum(bool(s["occluded"]) for s in app_samples),
        app_resource_sample_count=len(app_samples),
        display={key: start[key] for key in ("screen", "displayRefreshHz", "font", "fontSize", "metalRenderer", "renderLoop", "reduceMotion")},
        started_utc=record["started_utc"], raw_sha256=record.get("_raw_sha256"))
    return result


def summarize_trial(record, manifest_sha):
    if not record.get("success") or not record.get("cleanup_joined"):
        raise ValueError("Acquisition or cleanup failed: " + record["label"])
    if record.get("build_manifest_sha256") != manifest_sha:
        raise ValueError("Different frozen build: " + record["label"])
    condition = record["condition"]
    benchmark.validate_result(condition, record["app_end"])
    start, end = record["app_start"], record["app_end"]
    if any(start[key] != condition[key] for key in ("columns", "rows")):
        raise ValueError("Measured start grid differs from the configured grid")
    if start["pid"] != end["pid"] or any(s["pid"] != start["pid"] for s in end["resources"]):
        raise ValueError("App identity changed")
    if any(s["pid"] != record["host_pid"] for s in record["host_samples"]):
        raise ValueError("Host identity changed")
    for sample in [start, end] + end["resources"]:
        if sample["modelVisible"] != condition["visible"] or sample["windowVisible"] != condition["visible"]:
            raise ValueError("Measured window visibility changed")
    if count_delta(start, end, "inputSent") != len(end["input_ms"]):
        raise ValueError("Accepted input count differs from scheduled echo count")
    result = measurement_metrics(record)
    if result["encode_count"] <= 0:
        raise ValueError("Missing Host encoding")
    return result


def aggregate(records, foreground, manifest_sha, *, failed_records=()):
    expected = {"trial-%02d" % i: c for i, c in enumerate(benchmark.trials())}
    actual = {r["label"]: r for r in records}
    if len(records) != 180 or len(actual) != 180 or set(actual) != set(expected):
        raise ValueError("Expected all 180 distinct matrix slots")
    for label, condition in expected.items():
        if clean_condition(actual[label]) != condition:
            raise ValueError("Mismatched configured slot: " + label)
    trials = [summarize_trial(actual[label], manifest_sha) for label in expected]
    failures, failed_rates, failed_cells = [], set(), defaultdict(int)
    for r in failed_records:
        if r.get("success") or r.get("build_manifest_sha256") != manifest_sha:
            raise ValueError("Invalid failed-attempt provenance")
        if r["label"] not in expected or clean_condition(r) != expected[r["label"]]:
            raise ValueError("Failed attempt has a different configured slot")
        failed_rates.add(r["condition"]["cadence"])
        failed_cells[cell_key(r["condition"])] += 1
        failures.append(dict(label=r["label"], condition=clean_condition(r),
                             reason="aborted input-echo acquisition; original cause unproven",
                             cleanup_joined=r["cleanup_joined"], raw_sha256=r.get("_raw_sha256")))
    groups = defaultdict(list)
    for trial in trials:
        groups[cell_key(trial["condition"])].append(trial)
    cells = []
    for key, values in sorted(groups.items()):
        if len(values) != 5 or {t["condition"]["repeat"] for t in values} != set(range(5)):
            raise ValueError("Expected five distinct repetitions per cell")
        inputs = [v for t in values for v in t["input_echo_samples_ms"]]
        switches = [v for t in values for v in t["busy_to_idle_samples_ms"]]
        cell = {k: v for k, v in zip(("sessions", "columns", "rows", "visible", "cadence"), key)}
        cell.update(repeat_count=5, labels=[t["label"] for t in values],
                    combined_cpu_percent=bounds([t["combined_cpu_percent"] for t in values]),
                    app_cpu_percent=bounds([t["app_cpu_percent"] for t in values]),
                    host_cpu_percent=bounds([t["host_cpu_percent"] for t in values]),
                    input_proxy_p50_ms=benchmark.quantile(inputs,.5),
                    input_proxy_p95_ms=benchmark.quantile(inputs,.95),
                    trial_input_proxy_p95_ms=bounds([t["input_proxy_p95_ms"] for t in values]),
                    busy_to_idle_proxy_p95_ms=benchmark.quantile(switches,.95),
                    input_sample_count=len(inputs), switch_sample_count=len(switches),
                    footprint_mib=bounds([t["sum_sampled_peak_footprint_mib"] for t in values]),
                    encode_count=bounds([t["encode_count"] for t in values]),
                    resync_count=bounds([t["resync_count"] for t in values]),
                    branch_read_count=bounds([t["branch_read_count"] for t in values]),
                    process_count_min=min(t["process_count_min"] for t in values),
                    process_count_max=max(t["process_count_max"] for t in values),
                    history_rows_min=min(t["history_rows"] for t in values),
                    failed_attempt_count=failed_cells[key])
        cells.append(cell)
    indexed = {cell_key(c): c for c in cells}
    comparisons = []
    for base in cells:
        if base["cadence"] != 120:
            continue
        for cadence in (60,30):
            candidate = indexed[cell_key(dict(base,cadence=cadence))]
            cpu_base, cpu = base["combined_cpu_percent"]["median"], candidate["combined_cpu_percent"]["median"]
            input_base, input_p95 = base["input_proxy_p95_ms"], candidate["input_proxy_p95_ms"]
            switch = candidate["busy_to_idle_proxy_p95_ms"]
            comparisons.append(dict(
                sessions=base["sessions"],columns=base["columns"],rows=base["rows"],visible=base["visible"],cadence=cadence,
                combined_cpu_saving_percent=100*(1-cpu/cpu_base),
                input_proxy_regression_percent=100*(input_p95/input_base-1),
                cpu_gate_pass=cpu<=cpu_base*.85,
                input_proxy_gate_pass=input_p95<=min(50,input_base*1.1),
                busy_to_idle_proxy_gate_pass=None if switch is None else switch<=150,
                candidate_reliability_gate_pass=cadence not in failed_rates and 120 not in failed_rates,
                candidate_foreground_proxy_gate_pass=None,
                attributed_visible=False,selection_gate_pass=False))
    fg = None
    if foreground is not None:
        expected_foreground=dict(cadence=120,sessions=32,columns=160,rows=50,visible=True,repeat=0,warmup=30,seconds=60)
        if foreground["label"] != "foreground" or clean_condition(foreground) != expected_foreground or foreground["condition"].get("foregroundReturns") != 3:
            raise ValueError("Foreground configuration differs from the matched baseline")
        summary = summarize_trial(foreground,manifest_sha)
        observed = foreground["foreground"]
        echoes = observed["return_to_new_echo_ms"]
        if observed["backgroundSeconds"] != 300 or len(echoes) != 3 or any(not math.isfinite(v) or v<0 for v in echoes):
            raise ValueError("Expected three returns after 300 seconds background each")
        fg = dict(background_seconds=300,echo_proxy_ms=echoes,
                  echo_proxy_p50_ms=benchmark.quantile(echoes,.5),echo_proxy_p95_ms=benchmark.quantile(echoes,.95),
                  sample_count=3,cadence=120,measurement=summary,visible_frame_attribution=False)
    displays = {json.dumps(t["display"],sort_keys=True) for t in trials}
    return dict(schema_version=1,trial_count=180,cell_count=len(cells),
                matrix_measurement_seconds=sum(r["condition"]["seconds"] for r in records),
                failed_attempt_count=len(failures),failed_attempts=failures,
                trials=trials,cells=cells,comparisons=comparisons,foreground=fg,
                frozen_manifest_sha256=manifest_sha,display_conditions=[json.loads(v) for v in sorted(displays)],
                environment=dict(power_sources=sorted({t[k] for t in trials for k in ("power_before","power_after")}),
                                 low_power_observed=any(t["low_power_observed"] for t in trials),
                                 thermal_max=max(t["thermal_max"] for t in trials),
                                 load1_range=[min(t[k] for t in trials for k in ("load1_before","load1_after")),max(t[k] for t in trials for k in ("load1_before","load1_after"))]),
                visible_frame_attribution=False,decision="retain120",
                decision_basis="Matched CPU and echo proxies are measured; coherent visible input/switch/foreground and lower-cadence foreground gates remain open. Failed input attempts remain candidate failures.")


def markdown_matrix(result):
    lines = ["# Owned native responsiveness matrix", "",
             "Five completed windows per cell; CPU is percent of one logical core. Input and switch timings are emulator/feed proxies, not displayed-frame latency.", "",
             "CPU and footprint show median [min, max]; input p50/p95 pool all observations in the cell. Switch is busy-to-idle only, and is N/A for hidden or single-session cases.", "",
             "| PTYs | Grid | Window | Cadence | GUI+Host CPU % | Echo p50 / p95 ms | Switch p95 ms | Sampled footprint MiB | Encode / resync ranges | HEAD reads | Processes |",
             "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
    for c in result["cells"]:
        cpu, mem, enc, res, branch = (c[k] for k in ("combined_cpu_percent", "footprint_mib", "encode_count", "resync_count", "branch_read_count"))
        switch = "N/A" if c["busy_to_idle_proxy_p95_ms"] is None else "%.1f" % c["busy_to_idle_proxy_p95_ms"]
        lines.append("| %d | %dx%d | %s | %d | %.1f [%.1f, %.1f] | %.1f / %.1f | %s | %.1f [%.1f, %.1f] | %d–%d / %d–%d | %d–%d | %d–%d |" % (
            c["sessions"],c["columns"],c["rows"],"visible" if c["visible"] else "hidden",c["cadence"],
            cpu["median"],cpu["min"],cpu["max"],c["input_proxy_p50_ms"],c["input_proxy_p95_ms"],switch,
            mem["median"],mem["min"],mem["max"],enc["min"],enc["max"],res["min"],res["max"],
            branch["min"],branch["max"],c["process_count_min"],c["process_count_max"]))
    lines += ["", "Aborted input attempts: %d. Post-measurement exclusions: %d. Both remain in matrix.json; neither is silently counted as a passing attempt." % (result["failed_attempt_count"],len(result.get("post_measurement_exclusions",[]))), ""]
    return "\n".join(lines)


def write_plots(result, output):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    scenes = sorted({(c["sessions"],c["columns"],c["rows"],c["visible"]) for c in result["cells"]})
    rates = (120,60,30)
    indexed = {cell_key(c): c for c in result["cells"]}
    cpu = [[indexed[scene+(rate,)]["combined_cpu_percent"]["median"] for rate in rates] for scene in scenes]
    echo = [[indexed[scene+(rate,)]["input_proxy_p95_ms"] for rate in rates] for scene in scenes]
    labels = ["%d PTY · %dx%d · %s" % (n,c,r,"visible" if v else "hidden") for n,c,r,v in scenes]
    fig, axes = plt.subplots(1,2,figsize=(12,8),layout="constrained")
    for axis, values, title, palette in zip(axes,(cpu,echo),("Median App + Host CPU (%)","Pooled p95 input-to-emulator echo (ms)"),("YlGnBu","YlOrRd")):
        view = axis.imshow(values,aspect="auto",cmap=palette,vmin=0)
        axis.set_xticks(range(3),[str(rate)+" Hz" for rate in rates])
        axis.set_yticks(range(len(scenes)),labels)
        axis.set_title(title,fontsize=12)
        for row in range(len(scenes)):
            for col in range(3):
                value=values[row][col]
                axis.text(col,row,"%.1f"%value,ha="center",va="center",fontsize=10,
                          color="white" if view.norm(value)>.62 else "black")
        fig.colorbar(view,ax=axis,shrink=.75)
    fig.suptitle("Owned native fixture · 5 completed windows per condition · feed proxies",fontsize=14)
    fig.supxlabel("180 completed windows; %d aborted input attempt(s) retained separately. Visible-frame and physical-input gates remain open." % result["failed_attempt_count"],fontsize=9)
    fig.savefig(output/"matrix.png",dpi=180)
    fig.savefig(output/"matrix.svg")
    plt.close(fig)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime",type=Path,default=benchmark.WORK)
    parser.add_argument("--output",type=Path,required=True)
    parser.add_argument("--plots",action="store_true")
    args=parser.parse_args()
    manifest_bytes=(args.runtime/"build-manifest.json").read_bytes()
    manifest=json.loads(manifest_bytes)
    manifest_sha=hashlib.sha256(manifest_bytes).hexdigest()
    def load(path):
        data=path.read_bytes()
        record=json.loads(data)
        record["_raw_sha256"]=hashlib.sha256(data).hexdigest()
        return record
    records=[load(p) for p in (args.runtime/"results").glob("trial-*.json")]
    failed=[load(p) for p in (args.runtime/"results/failed").glob("trial-*.json")]
    foreground=load(args.runtime/"results/foreground.json")
    result=aggregate(records,foreground,manifest_sha,failed_records=failed)
    excluded=[]
    for path in (args.runtime/"results/excluded").glob("trial-*.json"):
        if path.name!="trial-24-teardown15.json":
            raise ValueError("Unclassified post-measurement exclusion: "+path.name)
        record=load(path)
        if record.get("success") or not record.get("cleanup_joined") or record.get("build_manifest_sha256")!=manifest_sha:
            raise ValueError("Invalid post-measurement exclusion provenance")
        benchmark.validate_result(record["condition"],record["app_end"])
        excluded.append(dict(primary_statistics=False,
                             reason="Completed measurement followed by original 15-second owned-GUI join timeout; delay cause unproven",
                             raw_sha256=record["_raw_sha256"],measurement=measurement_metrics(record)))
    result["post_measurement_exclusions"]=excluded
    result["matrix_attempt_count"]=len(records)+len(failed)+len(excluded)
    result["source_provenance"]=dict(
        benchmark_commit=manifest["commit"],swiftterm=manifest["swiftterm"],
        production_source_set_sha256=hashlib.sha256(json.dumps(manifest["source_hashes"],sort_keys=True).encode()).hexdigest(),
        gui_executable_sha256=manifest["app_executable_sha256"],
        host_executable_sha256={rate:v["executable_sha256"] for rate,v in manifest["variants"].items()},
        byte_identical_gui_body_count=len(manifest["app_unchanged_bodies"]),
        instrumentation=manifest["instrumentation"])
    machine=json.loads((args.runtime/"machine-initial.json").read_text())
    result["machine"]={k:machine[k] for k in ("os_version","architecture","memory_bytes","workload_python","power_source")}
    args.output.mkdir(parents=True,exist_ok=True)
    (args.output/"matrix.json").write_text(json.dumps(result,indent=2)+"\n")
    (args.output/"matrix.md").write_text(markdown_matrix(result))
    fields=("sessions","columns","rows","visible","cadence","repeat_count","cpu_median_percent","cpu_min_percent","cpu_max_percent","input_proxy_p50_ms","input_proxy_p95_ms","busy_to_idle_proxy_p95_ms","footprint_median_mib","footprint_max_mib","encode_min","encode_max","resync_min","resync_max","head_reads_min","head_reads_max","process_count_min","process_count_max","history_rows_min","failed_attempt_count")
    with (args.output/"matrix.csv").open("w",newline="") as stream:
        writer=csv.DictWriter(stream,fieldnames=fields);writer.writeheader()
        for cell in result["cells"]:
            row={k:cell[k] for k in fields if k in cell}
            row.update(cpu_median_percent=cell["combined_cpu_percent"]["median"],cpu_min_percent=cell["combined_cpu_percent"]["min"],cpu_max_percent=cell["combined_cpu_percent"]["max"],footprint_median_mib=cell["footprint_mib"]["median"],footprint_max_mib=cell["footprint_mib"]["max"],encode_min=cell["encode_count"]["min"],encode_max=cell["encode_count"]["max"],resync_min=cell["resync_count"]["min"],resync_max=cell["resync_count"]["max"],head_reads_min=cell["branch_read_count"]["min"],head_reads_max=cell["branch_read_count"]["max"])
            writer.writerow(row)
    if args.plots:
        write_plots(result,args.output)
    print("SUMMARY",result["trial_count"],"completed;",result["matrix_attempt_count"],"matrix attempts;",len(result["cells"]),"cells; foreground",result["foreground"]["echo_proxy_ms"])


if __name__=="__main__":
    main()
