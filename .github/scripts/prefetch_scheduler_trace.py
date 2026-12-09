"""Record a bounded host System Trace around the focused iOS Simulator test."""

from datetime import datetime
import json
import os
import pathlib
import re
import signal
import subprocess
import time
import xml.etree.ElementTree as ET


def stop_recorder(proc):
    if proc.poll() is None:
        proc.send_signal(signal.SIGINT)
        try:
            proc.wait(timeout=75)
        except subprocess.TimeoutExpired:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
    return proc.returncode


def capture(recorder_args, test_args, output):
    recording_log = output / "recording.log"
    with recording_log.open("wb") as log:
        recorder = subprocess.Popen(recorder_args, stdout=log, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 12
            while recorder.poll() is None and time.monotonic() < deadline:
                text = recording_log.read_text(errors="replace").lower()
                if "starting recording" in text:
                    time.sleep(2)
                    break
                time.sleep(0.25)
            print(f"G22_SCHEDULER_TEST_START recorder_active={recorder.poll() is None}", flush=True)
            with (output / "xcodebuild.log").open("w") as test_log:
                test = subprocess.Popen(test_args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                for line in test.stdout:
                    print(line, end="")
                    test_log.write(line)
                test_status = test.wait()
            # Allow an already-finishing recording to save, then end the
            # trace without adding a long idle period after the suite.
            try:
                recorder.wait(timeout=15)
            except subprocess.TimeoutExpired:
                pass
        finally:
            recorder_status = stop_recorder(recorder)
    print(recording_log.read_text(errors="replace"), flush=True)
    print(f"G22_SCHEDULER_RECORDER_EXIT={recorder_status}", flush=True)
    return test_status


def read_trace_index(source, toc, log):
    try:
        with log.open("wb") as output:
            result = subprocess.run(
                ["xcrun", "xctrace", "export", "--input", str(source), "--toc", "--output", str(toc)],
                stdout=output, stderr=subprocess.STDOUT, timeout=90, check=False,
            )
        if result.returncode == 0 and toc.is_file():
            root = ET.parse(toc).getroot()
            return sorted({schema for node in root.iter() if (schema := node.get("schema"))})
    except (subprocess.TimeoutExpired, ET.ParseError) as error:
        print(f"G22_SCHEDULER_INDEX_ERROR source={source.name} error={error}", flush=True)
    return []


def has_scheduler_tables(schemas):
    return any("thread-state" in schema or "context-switch" in schema or "schedul" in schema
               for schema in schemas)


def read_intervals(log):
    pattern = re.compile(
        r"G22_SCHEDULER_EVENT (?P<trial>[^\n]+?) pid=(?P<pid>\d+) tid=(?P<tid>\d+) "
        r"phase=(?P<phase>[\w.]+) uptimeNs=(?P<uptime>\d+) unixNs=(?P<wall>\d+)"
    )
    trials = {}
    for match in pattern.finditer(log.read_text(errors="replace")):
        sample = match.groupdict()
        key = int(sample["pid"]), sample["trial"]
        trials.setdefault(key, {})[sample["phase"]] = sample

    intervals = []
    for (pid, trial), events in trials.items():
        control = " control=" in trial
        sent = events.get("beforeSignal" if control else "probe.signal")
        phases = ("success", "timeout") if control else ("probe.success", "probe.timeout")
        returned = next((events[phase] for phase in phases if phase in events), None)
        if sent is None or returned is None:
            continue
        latency_ns = int(returned["uptime"]) - int(sent["uptime"])
        if latency_ns < 0:
            continue
        intervals.append({
            "trial": trial, "pid": pid, "signal_tid": int(sent["tid"]),
            "waiter_tid": int(returned["tid"]), "outcome": returned["phase"],
            "signal_unix_ns": int(sent["wall"]), "return_unix_ns": int(returned["wall"]),
            "latency_ms": latency_ns / 1e6,
        })
    return sorted(intervals, key=lambda interval: interval["latency_ms"], reverse=True)


def export_table(source, output, run_number, schema, name, time_range=None):
    args = [
        "xcrun", "xctrace", "export", "--input", str(source),
        "--output", str(output / f"{name}.xml"),
        "--xpath", f'/trace-toc/run[@number="{run_number}"]/data/table[@schema="{schema}"]',
    ]
    if time_range is not None:
        start_ns, end_ns = time_range
        args.extend(["--time-start", f"{start_ns}ns", "--time-end", f"{end_ns}ns"])
    try:
        with (output / f"{name}.log").open("wb") as log:
            status = subprocess.run(args, stdout=log, stderr=subprocess.STDOUT, timeout=55).returncode
        xml = output / f"{name}.xml"
        if status != 0 or not xml.is_file():
            return False
        # A successful export can contain only a schema and zero rows.
        return any(node.tag == "row" for _, node in ET.iterparse(xml, events=("start",)))
    except (subprocess.TimeoutExpired, ET.ParseError):
        return False


def export_scheduler_windows(source, toc, output, schemas):
    intervals = read_intervals(output / "xcodebuild.log")
    root = ET.parse(toc).getroot()
    run = root.find("run")
    summary = run.find("./info/summary")
    start_date = summary.findtext("start-date")
    end_date = summary.findtext("end-date")
    trace_start, trace_end = (
        int(datetime.fromisoformat(date).timestamp() * 1e9) for date in (start_date, end_date)
    )
    covered = [
        entry for entry in intervals
        if trace_start <= entry["signal_unix_ns"] <= entry["return_unix_ns"] <= trace_end
    ]
    print(f"G22_SCHEDULER_TRACE_COVERAGE completed_intervals={len(intervals)} "
          f"fully_covered={len(covered)} slow_covered={sum(x['latency_ms'] > 1000 for x in covered)}", flush=True)
    run_number = run.attrib["number"]
    selected = []
    for interval in covered:
        start_ns = max(0, interval["signal_unix_ns"] - trace_start - 200_000_000)
        end_ns = min(trace_end - trace_start, interval["return_unix_ns"] - trace_start + 200_000_000)
        if end_ns - start_ns > 20_000_000_000:
            continue
        if any(start_ns <= window["end_ns"] and window["start_ns"] <= end_ns for window in selected):
            continue
        selected.append({"start_ns": start_ns, "end_ns": end_ns, "trial": interval["trial"]})
        if len(selected) == 3:
            break

    for schema in ("thread-info", "time-info"):
        if schema in schemas:
            export_table(source, output, run_number, schema, schema)
    for index, window in enumerate(selected, start=1):
        window["exported"] = [
            schema for schema in ("thread-state", "context-switch") if schema in schemas
            and export_table(source, output, run_number, schema, f"window-{index}-{schema}",
                             (window["start_ns"], window["end_ns"]))
        ]
    (output / "scheduler-windows.json").write_text(json.dumps({
        "trace_start_unix_ns": trace_start, "trace_end_unix_ns": trace_end,
        "intervals": intervals, "covered_intervals": covered, "windows": selected,
    }, indent=2) + "\n")
    return sum(bool(window["exported"]) for window in selected)


def export_index(trace, output):
    if not trace.is_dir():
        return False
    source = trace
    schemas = read_trace_index(source, output / "trace-toc.xml", output / "export.log")
    if not has_scheduler_tables(schemas):
        raw_capture = next(trace.glob("*/Attachments/*.atrc"), None)
        if raw_capture is not None:
            source = raw_capture
            schemas = read_trace_index(source, output / "raw-trace-toc.xml", output / "raw-export.log")
            if not has_scheduler_tables(schemas):
                recovered = output / "recovered.trace"
                try:
                    with (output / "raw-import.log").open("wb") as log:
                        subprocess.run(
                            ["xcrun", "xctrace", "import", "--template", "System Trace",
                             "--input", str(raw_capture), "--output", str(recovered)],
                            stdout=log, stderr=subprocess.STDOUT, timeout=120, check=False,
                        )
                except subprocess.TimeoutExpired:
                    print("G22_SCHEDULER_RAW_IMPORT_TIMEOUT", flush=True)
                if recovered.is_dir():
                    source = recovered
                    schemas = read_trace_index(source, output / "recovered-toc.xml", output / "recovered-export.log")
    print(f"G22_SCHEDULER_TRACE_SOURCE={source.name} schemas=" + ",".join(schemas), flush=True)
    if "os-signpost" in schemas:
        signposts_path = output / "signposts.xml"
        with (output / "export-signposts.log").open("wb") as log:
            subprocess.run(
                ["xcrun", "xctrace", "export", "--input", str(source), "--output", str(signposts_path),
                 "--xpath", '/trace-toc/run/data/table[@schema="os-signpost"]'],
                stdout=log, stderr=subprocess.STDOUT, timeout=60, check=False,
            )
        found = signposts_path.is_file() and "PrefetchWake" in signposts_path.read_text(errors="replace")
        print(f"G22_SCHEDULER_SIGNPOSTS_FOUND={found}", flush=True)
    if not has_scheduler_tables(schemas):
        return False
    toc_name = {
        trace.name: "trace-toc.xml", "trace-data.atrc": "raw-trace-toc.xml",
        "recovered.trace": "recovered-toc.xml",
    }.get(source.name, "raw-trace-toc.xml")
    try:
        windows = export_scheduler_windows(source, output / toc_name, output, schemas)
    except (AttributeError, KeyError, ValueError, ET.ParseError) as error:
        print(f"G22_SCHEDULER_WINDOW_ERROR {error}", flush=True)
        windows = 0
    print(f"G22_SCHEDULER_EXPORTED_WINDOWS={windows}", flush=True)
    return windows > 0


def main():
    temp = pathlib.Path(os.environ["RUNNER_TEMP"])
    output = temp / "prefetch-scheduler"
    output.mkdir(exist_ok=True)
    trace = output / "prefetch.trace"
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))
    udid = next(device["udid"] for runtime in devices["devices"].values() for device in runtime
                if device["name"] == os.environ["APOLO_SIMULATOR_NAME"] and device["isAvailable"])
    xcode = [
        "-configuration", "Debug", "-scheme", "ApoloEngine",
        "-destination", f"platform=iOS Simulator,id={udid}",
        "-derivedDataPath", ".build/DerivedData",
        "-clonedSourcePackagesDirPath", str(temp / "a2-full-packages"),
        "-disableAutomaticPackageResolution", "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES",
        "CODE_SIGNING_ALLOWED=NO",
    ]
    boot_log = output / "simulator-boot.log"
    with boot_log.open("wb") as log:
        boot = subprocess.Popen(
            ["xcrun", "simctl", "bootstatus", udid, "-b"], stdout=log, stderr=subprocess.STDOUT
        )
        try:
            # This is the only build in the trace job. The workflow's job
            # deadline bounds compilation separately from the XCTest limits.
            with (output / "build-for-testing.log").open("w") as build_log:
                build = subprocess.Popen(
                    ["xcodebuild", "build-for-testing", *xcode],
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                )
                for line in build.stdout:
                    print(line, end="")
                    build_log.write(line)
                if build.wait():
                    raise SystemExit(f"build-for-testing failed: {build.returncode}")
            boot_status = boot.wait(timeout=360)
        finally:
            if boot.poll() is None:
                boot.kill()
                boot.wait()
    print(boot_log.read_text(errors="replace").splitlines()[-15:], flush=True)
    if boot_status != 0:
        raise SystemExit(f"Simulator bootstatus failed: {boot_status}")
    with (output / "templates.log").open("wb") as log:
        subprocess.run(["xcrun", "xctrace", "list", "templates"], stdout=log, stderr=subprocess.STDOUT, check=False)

    with (output / "instruments.log").open("w+") as log:
        subprocess.run(["xcrun", "xctrace", "list", "instruments"], stdout=log, stderr=subprocess.STDOUT, check=False)
        log.seek(0)
        points_of_interest = "Points of Interest" in log.read()

    recorder = [
        "xcrun", "xctrace", "record", "--template", "System Trace",
        "--all-processes", "--time-limit", "360s", "--no-prompt", "--output", str(trace),
    ]
    if points_of_interest:
        recorder.extend(["--instrument", "Points of Interest"])
    test = [
        "xcodebuild", "test-without-building", *xcode,
        "-skip-testing:ApoloEngineTests/HTTPStreamTests/testBoundedPrefetchWakeTraceComparison",
        "-skip-testing:ApoloEngineTests/HTTPStreamTests/testBoundedPrefetchWakeTraceComparisonMarkersFirst",
        "-skip-testing:ApoloEngineTests/HTTPStreamTests/testBoundedPrefetchWakeTraceComparisonOffFirst",
        "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
        "-maximum-test-execution-time-allowance", "300",
    ]
    test_status = capture(recorder, test, output)
    marker_count = sum("G22_SCHEDULER_EVENT " in line for line in (output / "xcodebuild.log").read_text().splitlines())
    sched_tables = export_index(trace, output)
    print(f"G22_SCHEDULER_RESULT test_exit={test_status} marker_count={marker_count} scheduler_tables={sched_tables}")
    # Availability of the trace is reported independently of the XCTest gate.
    return test_status or (0 if sched_tables and marker_count else 1)


if __name__ == "__main__":
    raise SystemExit(main())
