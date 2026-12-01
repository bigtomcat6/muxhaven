#!/usr/bin/env python3
"""Owned native App/Host benchmark. No provider, installed Host, or launchd changes."""
import argparse,fcntl,hashlib,itertools,json,math,os,platform,shutil,signal,statistics,subprocess,sys,tempfile,time,uuid
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
RUNTIME=Path(__file__).with_name("runtime")
WORK=ROOT/".superpowers/sdd/2026-10-27-workspace-02-responsiveness/runtime-v2"

def trials():
    # Keep each three-rate comparison adjacent and rotate both factors across repeats.
    conditions=[(32,160,50,True)]+[(n,c,r,v) for n in [1,8,32] for c,r in [(80,24),(160,50)] for v in [False,True] if (n,c,r,v)!=(32,160,50,True)]
    values=[]
    for repeat in range(5):
        for index,(n,c,r,v) in enumerate(conditions[repeat:]+conditions[:repeat]):
            rates=[120,60,30];offset=(repeat+index)%3
            for cadence in rates[offset:]+rates[:offset]:
                values.append(dict(cadence=cadence,sessions=n,columns=c,rows=r,visible=v,repeat=repeat,warmup=30,seconds=60))
    return values

def quantile(values,q):
    return sorted(values)[max(0,math.ceil(len(values)*q)-1)] if values else None

def qualifies(base_cpu,candidate_cpu,base_p95,candidate_p95,*,attributed_visible,switch_p95=None,foreground_p95=None):
    return bool(attributed_visible and base_cpu and base_cpu>0 and candidate_cpu is not None and candidate_cpu<=base_cpu*.85 and base_p95 is not None and candidate_p95 is not None and candidate_p95<=min(50,base_p95*1.1) and switch_p95 is not None and switch_p95<=150 and foreground_p95 is not None and foreground_p95<=250)

def validate_result(condition,result):
    for key in ["columns","rows","sessions"]:
        if result.get(key)!=condition[key]:raise ValueError("wrong "+key)
    if result.get("duration",0)<condition["seconds"]:raise ValueError("short measurement")
    if result.get("history_rows",0)<2000:raise ValueError("incomplete scrollback")
    if not result.get("input_ms") or result.get("client_eof",True):raise ValueError("missing input or disconnected client")

def event(*args):
    print(*args,flush=True)
    with (WORK/"events.log").open("a") as stream:stream.write(time.strftime("%Y-%m-%dT%H:%M:%SZ",time.gmtime())+" "+" ".join(map(str,args))+"\n")

def run_logged(args,log,**kw):
    with log.open("wb") as stream:subprocess.run([str(a) for a in args],stdout=stream,stderr=subprocess.STDOUT,check=True,**kw)

def assert_not_running(binaries):
    commands=subprocess.check_output(["/bin/ps","-axww","-o","comm="],text=True).splitlines()
    for binary in binaries:
        if not binary.exists():continue
        mapped=subprocess.run(["/usr/sbin/lsof","-a","-d","txt","-t",str(binary)],capture_output=True,timeout=10)
        if mapped.returncode==0 or str(binary) in commands:raise RuntimeError("Refusing to replace running owned fixture: "+str(binary))

def power_source():
    value=subprocess.check_output(["/usr/bin/pmset","-g","batt"],text=True)
    return "AC" if "AC Power" in value else "battery" if "Battery Power" in value else "unknown"

def build():
    import plistlib
    dest=WORK/"build";dest.mkdir(parents=True,exist_ok=True)
    assert_not_running([dest/"Owned App.app/Contents/MacOS/benchmark-app"]+[dest/str(rate)/"Owned Host.app/Contents/MacOS/benchmark-host" for rate in [120,60,30]])
    run_logged(["swift","build","-c","release"],WORK/"production-release-build.log",cwd=ROOT)
    products=ROOT/".build/out/Products/Release"
    if not (products/"MuxHavenCore.o").exists():raise RuntimeError("Expected native SwiftPM product directory")
    common=["xcrun","swiftc","-swift-version","6","-package-name",ROOT.name.replace("-","_"),"-O","-target","arm64-apple-macos26.0","-I",str(products),"-I",str(ROOT/"Packages/CSQLite"),"-lsqlite3","-framework","AppKit","-framework","SwiftUI","-framework","MetalKit"]
    objects=[products/(name+".o") for name in ["MuxHavenCore","MuxHavenIngress","SwiftTerm"]]
    source_hashes={}
    for directory in ["Packages/MuxHavenCore/Sources","Packages/MuxHavenIngress/Sources","Packages/MuxHavenHost/Sources","Apps/MuxHavenMac"]:
        for path in (ROOT/directory).rglob("*.swift"):source_hashes[str(path.relative_to(ROOT))]=hashlib.sha256(path.read_bytes()).hexdigest()
    commit=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    manifest=dict(driver_sources={str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest() for p in [Path(__file__)]+list(RUNTIME.glob("*")) if p.is_file()},commit=commit,source_hashes=source_hashes,variants={},swiftterm="37cc25eeb8f3a06a86b2f13179d3c570d61cf478")
    def bundle(path,executable,build):
        (path/"Contents/MacOS").mkdir(parents=True,exist_ok=True);(path/"Contents/Resources").mkdir(exist_ok=True)
        info=dict(CFBundleExecutable=executable,CFBundlePackageType="APPL",CFBundleIdentifier="org.muxhaven.benchmark."+build+"."+uuid.uuid4().hex,CFBundleName="MuxHaven benchmark "+build,CFBundleVersion=build,CFBundleShortVersionString="0.0-owned",LSMinimumSystemVersion="26.0",NSPrincipalClass="NSApplication",NSHighResolutionCapable=True)
        (path/"Contents/Info.plist").write_bytes(plistlib.dumps(info))
        (path/"Contents/Resources/runtime-build.json").write_text(json.dumps(dict(commit=commit,dirty=True,prototype=build)))
    for cadence,interval in [(120,8333334),(60,16666667),(30,33333334)]:
        variant=dest/str(cadence);sources=variant/"sources";sources.mkdir(parents=True,exist_ok=True)
        files=[]
        for path in sorted((ROOT/"Packages/MuxHavenHost/Sources/MuxHavenHost").rglob("*.swift")):
            text=path.read_text()
            if path.name=="PresentationCadence.swift":text=text.replace(".nanoseconds(8_333_334)",".nanoseconds("+str(interval)+")")
            if path.name=="PresentationPerformanceTrace.swift":text=text.replace("        guard isEnabled else { return }","        guard isEnabled else { return }\n        BenchmarkMetrics.mark(phase.rawValue)")
            if path.name=="BranchReadService.swift":text=text.replace("                    if let head = readHead(key)","                    BenchmarkMetrics.mark(\"branchRead\")\n                    if let head = readHead(key)")
            target=sources/path.relative_to(ROOT/"Packages/MuxHavenHost/Sources/MuxHavenHost");target.parent.mkdir(parents=True,exist_ok=True);target.write_text(text);files.append(target)
        shutil.copy2(RUNTIME/"Metrics.swift",sources/"BenchmarkMetrics.swift");files.append(sources/"BenchmarkMetrics.swift")
        run_logged(common+["-whole-module-optimization","-parse-as-library","-module-name","MuxHavenHost","-emit-module","-emit-module-path",str(variant/"MuxHavenHost.swiftmodule"),"-emit-object"]+files+["-o",str(variant/"MuxHavenHost.o")],WORK/("compile-host-"+str(cadence)+".log"),cwd=ROOT)
        app=variant/"Owned Host.app";bundle(app,"benchmark-host","host"+str(cadence))
        run_logged(["xcrun","swiftc","-I",str(variant)]+common[2:]+["-parse-as-library",RUNTIME/"HostMain.swift"]+objects+[variant/"MuxHavenHost.o","-o",app/"Contents/MacOS/benchmark-host"],WORK/("link-host-"+str(cadence)+".log"),cwd=ROOT)
        subprocess.run(["codesign","--force","--deep","--sign","-",str(app)],check=True,capture_output=True)
        manifest["variants"][str(cadence)]=dict(interval_ns=interval,executable_sha256=hashlib.sha256((app/"Contents/MacOS/benchmark-host").read_bytes()).hexdigest(),source_hashes={str(f.relative_to(sources)):hashlib.sha256(f.read_bytes()).hexdigest() for f in files})
        print("BUILT_CADENCE",cadence,flush=True)
    variant=dest/"120";app=dest/"Owned App.app";bundle(app,"benchmark-app","gui")
    sources=dest/"app-sources";sources.mkdir(exist_ok=True);files=[];unchanged=[]
    for path in sorted((ROOT/"Apps/MuxHavenMac").rglob("*.swift")):
        if path.name in ["AppDelegate.swift","MuxHavenMacApp.swift"]:continue
        text=path.read_text()
        if path.name=="TerminalProfile.swift":text=text.replace("systemTerminalDefault() ?? fallback","fallback")
        if path.name=="TerminalAttachmentView.swift":text=text.replace("        func send(source: TerminalView, data: ArraySlice<UInt8>) {\n","        func send(source: TerminalView, data: ArraySlice<UInt8>) {\n            BenchmarkInputAudit.noteSend(source:source,data:data,controlling:controlling,allowsInput:allowsInput)\n")
        if path.name=="TerminalPerformanceTrace.swift":text=text.replace("        guard isEnabled else { return }","        guard isEnabled else { return }\n        AppBenchmarkMetrics.mark(phase.rawValue)")
        if text==path.read_text():unchanged.append(str(path.relative_to(ROOT)))
        target=sources/path.relative_to(ROOT/"Apps/MuxHavenMac");target.parent.mkdir(parents=True,exist_ok=True);target.write_text(text);files.append(target)
    (sources/"AppBenchmarkMetrics.swift").write_text((RUNTIME/"Metrics.swift").read_text().replace("BenchmarkMetrics","AppBenchmarkMetrics"));files.append(sources/"AppBenchmarkMetrics.swift")
    files.append(RUNTIME/"AppMain.swift")
    for resource in products.glob("*.bundle"):
        target=app/"Contents/Resources"/resource.name
        if target.exists():shutil.rmtree(target)
        shutil.copytree(resource,target)
    run_logged(["xcrun","swiftc","-I",str(variant)]+common[2:]+["-parse-as-library","-module-name","MuxHavenMac"]+files+objects+[variant/"MuxHavenHost.o","-o",app/"Contents/MacOS/benchmark-app"],WORK/"compile-app.log",cwd=ROOT)
    run_logged(["xcrun","swiftc","-I",str(variant)]+common[2:]+["-parse-as-library",RUNTIME/"ControlMain.swift"]+objects+[variant/"MuxHavenHost.o","-o",dest/"control"],WORK/"compile-control.log",cwd=ROOT)
    subprocess.run(["codesign","--force","--deep","--sign","-",str(app)],check=True,capture_output=True)
    baseline=manifest["variants"]["120"]["source_hashes"]
    for rate in ["60","30"]:
        changed=[name for name,digest in baseline.items() if manifest["variants"][rate]["source_hashes"][name]!=digest]
        if changed != ["Presentation/PresentationCadence.swift"]:raise RuntimeError("Unmatched Host source variants: "+repr(changed))
    manifest["shared_objects"]={p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in objects}
    manifest["app_generated_sources"]={str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest() for p in files}
    manifest["app_unchanged_bodies"]=unchanged
    manifest["app_executable_sha256"]=hashlib.sha256((app/"Contents/MacOS/benchmark-app").read_bytes()).hexdigest()
    manifest["instrumentation"]=["Host trace cumulative count","actual branch read count","App trace cumulative count","pinned fallback font/profile","owned entrypoints and geometry","bounded input-origin/control audit and error-only synthetic rows","child numeric-tag receipt/application audit; no lock across output"]
    (WORK/"build-manifest.json").write_text(json.dumps(manifest,indent=2)+"\n")
    print("BUILT_APP_UNCHANGED_BODIES",len(unchanged),flush=True)

def wait_for_gui_exit(gui):
    # Only the owned GUI join, after measurement: ordinary RPC30s plus5s drain.
    return gui.wait(timeout=35)

def wait_file(path,timeout,process=None):
    until=time.monotonic()+timeout
    while not path.exists():
        if process is not None and process.poll() is not None:raise RuntimeError("Owned process exited before "+path.name)
        if time.monotonic()>=until:raise TimeoutError(str(path))
        time.sleep(.02)
    return json.loads(path.read_text())

def host_sample(host,root):
    path=root/"host-metrics.json";before=path.stat().st_mtime_ns if path.exists() else 0
    host.send_signal(signal.SIGUSR1);until=time.monotonic()+3
    while not path.exists() or path.stat().st_mtime_ns==before:
        if host.poll() is not None or time.monotonic()>until:raise RuntimeError("Owned Host sample unavailable")
        time.sleep(.005)
    return json.loads(path.read_text())

def owned_tree_count(host):
    data=subprocess.check_output(["/bin/ps","-axo","pid=,ppid="],text=True)
    pairs=[tuple(map(int,line.split())) for line in data.splitlines() if len(line.split())==2]
    owned={host.pid}
    while True:
        updated=owned|{pid for pid,parent in pairs if parent in owned}
        if updated==owned:return len(owned)+1 # Host descendants plus the independently launched GUI.
        owned=updated

def run_trial(condition,label):
    root=Path(tempfile.mkdtemp(prefix="mhp-",dir="/private/tmp"));root.chmod(0o700)
    (root/"home").mkdir(mode=0o700);(root/"repo").mkdir();shutil.copy2(RUNTIME/"workload.py",root/"workload.py")
    namespace="org.muxhaven.perf."+uuid.uuid4().hex
    condition=dict(condition,namespace=namespace)
    (root/"condition.json").write_text(json.dumps(condition))
    env={"PATH":"/usr/bin:/bin:/usr/sbin:/sbin","HOME":str(root/"home"),"CFFIXED_USER_HOME":str(root/"home"),"SHELL":"/bin/zsh","LANG":"en_AU.UTF-8","TERM":"xterm-256color","MUXHAVEN_PERFORMANCE_TRACE":"1","GIT_CONFIG_NOSYSTEM":"1","GIT_CONFIG_GLOBAL":"/dev/null"}
    subprocess.run(["/usr/bin/git","-C",str(root/"repo"),"init","-q","-b","fixture"],env=env,check=True)
    dest=WORK/"build";host_binary=dest/str(condition["cadence"])/"Owned Host.app/Contents/MacOS/benchmark-host"
    stream=None;host=None;gui=None;success=False;cleanup=False;acquisition_error=None
    record=dict(build_manifest_sha256=hashlib.sha256((WORK/"build-manifest.json").read_bytes()).hexdigest(),condition=condition,root=str(root),label=label,power_before=power_source(),load_before=os.getloadavg(),started_utc=time.strftime("%Y-%m-%dT%H:%M:%SZ",time.gmtime()))
    output=WORK/"results";output.mkdir(exist_ok=True)
    try:
        stream=(root/"host.log").open("wb")
        host=subprocess.Popen([str(host_binary),str(root),namespace],env=env,stdout=stream,stderr=subprocess.STDOUT)
        record["host_pid"]=host.pid
        event("TRIAL_START",label,"rate",condition["cadence"],"ptys",condition["sessions"],"grid",str(condition["columns"])+"x"+str(condition["rows"]),"visible",condition["visible"],"root",str(root))
        wait_file(root/"host-identity.json",15,host)
        subprocess.run([str(dest/"control"),str(root),namespace,"seed"],env=env,check=True,stdout=subprocess.DEVNULL,timeout=25)
        args=["/usr/bin/open","-n","-W","-F","-o",str(root/"gui.log"),"--stderr",str(root/"gui.log")]
        for key,value in env.items():args += ["--env",key+"="+value]
        args += [str(dest/"Owned App.app"),"--args",str(root)]
        gui=subprocess.Popen(args,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
        until=time.monotonic()+condition["warmup"]+30
        while not (root/"measure-ready.json").exists():
            if (root/"error.json").exists():raise RuntimeError((root/"error.json").read_text())
            if gui.poll() is not None:raise RuntimeError("Owned app launcher exited: "+gui.stderr.read().decode(errors="replace"))
            if time.monotonic()>until:raise TimeoutError("App readiness")
            time.sleep(.05)
        record["host_samples"]=[host_sample(host,root)];(root/"host-start-ack").touch()
        record["app_start"]=wait_file(root/"measure-start.json",5);record["process_counts"]=[owned_tree_count(host)]
        deadline=time.monotonic()+condition["seconds"]+20;next_sample=time.monotonic()+1
        while not (root/"measure-window-end.json").exists():
            if (root/"error.json").exists():raise RuntimeError((root/"error.json").read_text())
            if time.monotonic()>deadline:raise TimeoutError("Measurement")
            if time.monotonic()>=next_sample:
                record["host_samples"].append(host_sample(host,root));next_sample=time.monotonic()+1
                if len(record["host_samples"])%10==0:record["process_counts"].append(owned_tree_count(host))
            time.sleep(.01)
        record["host_samples"].append(host_sample(host,root));(root/"host-end-ack").touch()
        record["app_end"]=wait_file(root/"measure-end.json",10);validate_result(condition,record["app_end"])
        first,last=record["app_start"],record["app_end"]
        if first["pid"]!=last["pid"]:raise ValueError("App identity changed")
        if any(sample["modelVisible"]!=condition["visible"] for sample in last["resources"]):raise ValueError("Measured window visibility changed")
        accepted=last["counts"].get("inputSent",0)-first["counts"].get("inputSent",0)
        if accepted!=len(last["input_ms"]):raise ValueError("Input counter and echo observations disagree")
        if record["host_samples"][-1].get("counts",{}).get("encode",0)<=record["host_samples"][0].get("counts",{}).get("encode",0):raise ValueError("Host encode counter missing")
        if condition.get("foregroundReturns"):
            for index in range(3):
                expected=(index+1)*300+15
                event("FOREGROUND_WAIT",index+1,"of3")
                until=time.monotonic()+320
                while not (root/"foreground-results.json").exists():
                    if (root/"error.json").exists():raise RuntimeError((root/"error.json").read_text())
                    if time.monotonic()>until:break
                    time.sleep(1)
                if (root/"foreground-results.json").exists():break
            record["foreground"]=wait_file(root/"foreground-results.json",10)
        wait_for_gui_exit(gui)
        if gui.returncode:raise RuntimeError("Owned launcher exit "+str(gui.returncode))
        record["load_after"]=os.getloadavg();record["power_after"]=power_source();success=True
    except BaseException as error:
        acquisition_error=error;record["error"]=str(error);raise
    finally:
        # Cleanup ownership starts at Popen. File/log errors must not skip a join.
        issues=[]
        try:(root/"stop").touch()
        except OSError as error:issues.append("Stop request failed: "+str(error))
        gui_joined=gui is None
        if gui is not None:
            try:gui.wait(timeout=12);gui_joined=True
            except BaseException as error:issues.append("Owned GUI failed to join: "+str(error))
        host_joined=host is None
        if host is not None:
            try:
                # These are only this fixture's PTYs, even if its GUI cannot quit.
                if host.poll() is None:
                    cleanup_log=None
                    try:cleanup_log=(root/"cleanup.log").open("wb")
                    except OSError as error:issues.append("Cleanup log unavailable: "+str(error))
                    try:
                        subprocess.run([str(dest/"control"),str(root),namespace,"cleanup"],env=env,check=True,stdout=subprocess.DEVNULL,stderr=cleanup_log if cleanup_log is not None else subprocess.DEVNULL,timeout=20)
                    finally:
                        if cleanup_log is not None:
                            try:cleanup_log.close()
                            except OSError as error:issues.append("Cleanup log close failed: "+str(error))
                host.wait(timeout=12);host_joined=host.returncode==0
            except BaseException as error:issues.append("Owned Host cleanup failed: "+str(error))
        if stream is not None:
            try:stream.close()
            except OSError as error:issues.append("Host log close failed: "+str(error))
        cleanup=gui_joined and host_joined
        record["success"]=success;record["cleanup_joined"]=cleanup
        if issues:record["cleanup_error"]="; ".join(issues)
        try:(output/(label+".json")).write_text(json.dumps(record,indent=2)+"\n")
        except OSError as error:issues.append("Receipt write failed: "+str(error))
        if issues:
            detail="; ".join(issues)
            if acquisition_error is not None:
                if hasattr(acquisition_error,"add_note"):acquisition_error.add_note(detail)
                else:print(detail,file=sys.stderr)
            else:raise RuntimeError(detail)
        if success and not cleanup:raise RuntimeError("Owned cleanup did not join")
    event("TRIAL_DONE",label,"samples",len(record["app_end"]["input_ms"]),"p95_ms",round(quantile(record["app_end"]["input_ms"],.95),3),"history",record["app_end"]["history_rows"],"cleanup",cleanup)
    return record

def run_all(smoke=False):
    if not (WORK/"build-manifest.json").exists():raise RuntimeError("Build the benchmark first")
    if not smoke:
        manifest=json.loads((WORK/"build-manifest.json").read_text())
        for path,digest in dict(manifest["source_hashes"],**manifest["driver_sources"]).items():
            if hashlib.sha256((ROOT/path).read_bytes()).hexdigest()!=digest:raise RuntimeError("Source differs from frozen build: "+path)
        for rate in [120,60,30]:
            binary=WORK/"build"/str(rate)/"Owned Host.app/Contents/MacOS/benchmark-host"
            if hashlib.sha256(binary.read_bytes()).hexdigest()!=manifest["variants"][str(rate)]["executable_sha256"]:raise RuntimeError("Host binary changed")
        if hashlib.sha256((WORK/"build/Owned App.app/Contents/MacOS/benchmark-app").read_bytes()).hexdigest()!=manifest["app_executable_sha256"]:raise RuntimeError("App binary changed")
        machine=dict(os_version=platform.mac_ver()[0],architecture=platform.machine(),memory_bytes=int(subprocess.check_output(["/usr/sbin/sysctl","-n","hw.memsize"],text=True)),power_source=power_source(),python=sys.version,workload_python=subprocess.check_output(["/usr/bin/python3","--version"],text=True).strip(),command=sys.argv)
        # Preserve the first acquisition snapshot; machine.json describes this resume.
        try:
            with (WORK/"machine-initial.json").open("x") as initial:
                initial.write(json.dumps(machine,indent=2)+"\n")
        except FileExistsError:
            pass # An existing initial snapshot is immutable across resumption.
        (WORK/"machine.json").write_text(json.dumps(machine,indent=2)+"\n")
    assertion=subprocess.Popen(["/usr/bin/caffeinate","-di","-w",str(os.getpid())])
    try:
        if smoke:
            configs=[dict(cadence=120,sessions=1,columns=80,rows=24,visible=True,repeat=0,warmup=3,seconds=3),dict(cadence=60,sessions=8,columns=160,rows=50,visible=False,repeat=0,warmup=3,seconds=7),dict(cadence=30,sessions=32,columns=160,rows=50,visible=True,repeat=0,warmup=3,seconds=7)]
            for index,condition in enumerate(configs):run_trial(condition,"smoke-"+time.strftime("%H%M%S")+"-"+str(index))
        else:
            for index,condition in enumerate(trials()):
                label="trial-%02d"%index;existing=WORK/"results"/(label+".json")
                if existing.exists():
                    record=json.loads(existing.read_text())
                    if any(record.get("condition",{}).get(key)!=value for key,value in condition.items()):raise RuntimeError("Different condition: "+label)
                    if record.get("build_manifest_sha256")!=hashlib.sha256((WORK/"build-manifest.json").read_bytes()).hexdigest():raise RuntimeError("Different frozen build: "+label)
                    if record.get("success") and record.get("cleanup_joined"):continue
                    raise RuntimeError("Preserved failed trial requires diagnosis: "+label)
                run_trial(condition,label)
            condition=dict(cadence=120,sessions=32,columns=160,rows=50,visible=True,repeat=0,warmup=30,seconds=60,foregroundReturns=3)
            run_trial(condition,"foreground")
            analyze()
    finally:
        assertion.terminate();assertion.wait(timeout=5)

def analyze():
    results=[]
    for path in sorted((WORK/"results").glob("trial-*.json")):
        record=json.loads(path.read_text())
        if not record.get("success") or not record.get("cleanup_joined"):raise ValueError("Unqualified trial "+path.name)
        validate_result(record["condition"],record["app_end"])
        first,last=record["host_samples"][0],record["host_samples"][-1];app_first,app_last=record["app_start"],record["app_end"]
        app_cpu=100*(app_last["cpu_seconds"]-app_first["cpu_seconds"])/(app_last["uptime"]-app_first["uptime"])
        host_cpu=100*(last["cpu_seconds"]-first["cpu_seconds"])/(last["uptime"]-first["uptime"])
        app_peak=max([app_first["footprint"],app_last["footprint"]]+[v["footprint"] for v in app_last["resources"]]);host_peak=max(v["footprint"] for v in record["host_samples"])
        def delta(a,b,key):return b.get("counts",{}).get(key,0)-a.get("counts",{}).get(key,0)
        results.append(dict(condition=record["condition"],combined_cpu=app_cpu+host_cpu,app_cpu=app_cpu,host_cpu=host_cpu,combined_peak_footprint_mb=(app_peak+host_peak)/1048576,input_p50_ms=quantile(app_last["input_ms"],.5),input_p95_ms=quantile(app_last["input_ms"],.95),switch_p95_ms=quantile(app_last["switch_ms"],.95),encode_count=delta(first,last,"encode"),resync_count=delta(first,last,"fullResync"),branch_read_count=delta(app_first["library"],app_last["library"],"branchRead"),process_counts=record["process_counts"],history_rows=app_last["history_rows"]))
    (WORK/"summary.json").write_text(json.dumps(dict(trial_count=len(results),results=results,visible_frame_attribution=False,decision="retain120; visible-latency selection gate remains open"),indent=2)+"\n")
    print("ANALYZED",len(results),"TRIALS",flush=True)

def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument("action",choices=["build","smoke","run","analyze"]);args=parser.parse_args()
    WORK.mkdir(parents=True,exist_ok=True)
    with (WORK/"operation.lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        if args.action=="build":build()
        elif args.action=="analyze":analyze()
        else:run_all(smoke=args.action=="smoke")

if __name__=="__main__":main()
