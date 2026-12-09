"""Synchronize a host System Trace with the prefetch comparator in XCTest."""

import ctypes
from datetime import datetime
import json
import os
import pathlib
import re
import signal
import subprocess
from threading import Thread
import time
from uuid import uuid4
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


class TraceNotification:
    def __init__(self, name):
        self.token = ctypes.c_int32()
        self.lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        self.lib.notify_register_check.argtypes = (ctypes.c_char_p, ctypes.POINTER(ctypes.c_int32))
        self.lib.notify_check.argtypes = (ctypes.c_int32, ctypes.POINTER(ctypes.c_int32))
        self.lib.notify_cancel.argtypes = (ctypes.c_int32,)
        for fn in (self.lib.notify_register_check, self.lib.notify_check, self.lib.notify_cancel):
            fn.restype = ctypes.c_uint32
        if self.lib.notify_register_check(name.encode(), ctypes.byref(self.token)):
            raise RuntimeError("Unable to subscribe to Instruments recording-start notification")
        self.posted()  # Darwin returns true on the initial read; discard it before launching xctrace.

    def posted(self):
        changed = ctypes.c_int32()
        status = self.lib.notify_check(self.token, ctypes.byref(changed))
        return status == 0 and bool(changed.value)

    def close(self):
        self.lib.notify_cancel(self.token)


def find_gate_file(output, device_root, name):
    shared = output / name
    if shared.is_file():
        return shared
    for pattern in (
        f"*/data/tmp/{name}",
        f"*/data/Containers/Data/Application/*/tmp/{name}",
        f"*/data/Containers/Data/PluginKitPlugin/*/tmp/{name}",
    ):
        candidate = next(device_root.glob(pattern), None)
        if candidate is not None and candidate.is_file():
            return candidate
    return None


def relay_test_log(test, path):
    with path.open("w") as log:
        for line in test.stdout:
            print(line, end="", flush=True)
            log.write(line)


def finalize_recording(recorder, deadline):
    """Prefer the recorder's own time limit; interrupt only a stuck recorder."""
    try:
        return recorder.wait(timeout=max(0, deadline - time.monotonic())), "natural"
    except subprocess.TimeoutExpired:
        return stop_recorder(recorder), "watchdog"


def capture(recorder_args, test_args, output, record_seconds):
    gate_id = str(uuid4()).upper()
    gate_name = f"apolo-scheduler-{gate_id}"
    notification_name = f"org.apoloengine.scheduler.{gate_id}"
    environment = os.environ.copy()
    environment["TEST_RUNNER_APOLO_SCHEDULER_GATE_ID"] = gate_id
    environment["TEST_RUNNER_APOLO_SCHEDULER_GATE_DIRECTORY"] = str(output)
    device_root = pathlib.Path.home() / "Library/Developer/CoreSimulator/Devices"
    recording_log = output / "recording.log"
    recorder = None
    confirmation = False
    recorder_status = None
    finalization = "not-started"

    with recording_log.open("wb") as log:
        test = subprocess.Popen(test_args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, env=environment)
        relay = Thread(target=relay_test_log, args=(test, output / "xcodebuild.log"))
        relay.start()
        notify = None
        try:
            ready = None
            while test.poll() is None and ready is None:
                ready = find_gate_file(output, device_root, f"{gate_name}.ready")
                if ready is None:
                    time.sleep(0.25)
            if ready is not None:
                print(f"G22_SCHEDULER_GATE_READY shared={ready.parent == output}", flush=True)
                try:
                    notify = TraceNotification(notification_name)
                    recorder = subprocess.Popen(
                        [*recorder_args, "--notify-tracing-started", notification_name],
                        stdout=log, stderr=subprocess.STDOUT,
                    )
                    launched = time.monotonic()
                    finalize_deadline = launched + 25 + record_seconds + 90
                    deadline = launched + 25
                    while recorder.poll() is None and time.monotonic() < deadline:
                        if notify.posted():
                            confirmation = True
                            break
                        time.sleep(0.1)
                except (OSError, RuntimeError) as error:
                    print(f"G22_SCHEDULER_GATE_SETUP_ERROR {error}", flush=True)
                finally:
                    release = ready.with_suffix(".release")
                    pending = release.with_suffix(".pending")
                    pending.write_text("started" if confirmation else "unavailable")
                    pending.replace(release)
                    print(f"G22_SCHEDULER_GATE_RELEASED confirmed={confirmation}", flush=True)

                if recorder is not None:
                    finished = ready.with_suffix(".finished")
                    while test.poll() is None and recorder.poll() is None and not finished.is_file():
                        time.sleep(0.1)
                    print(f"G22_SCHEDULER_GATE_FINISHED marker={finished.is_file()}", flush=True)
                    recorder_status, finalization = finalize_recording(recorder, finalize_deadline)
            else:
                print("G22_SCHEDULER_GATE_MISSING", flush=True)
            test_status = test.wait()
        finally:
            if notify is not None:
                notify.close()
            if recorder is not None and recorder.poll() is None:
                stop_recorder(recorder)
            if test.poll() is None:
                test.terminate()
                test.wait()
            relay.join()
    print(recording_log.read_text(errors="replace"), flush=True)
    print(f"G22_SCHEDULER_RECORDER_EXIT={recorder_status} finalization={finalization}", flush=True)
    return test_status, confirmation


def read_trace_index(source, toc, log, timeout=90):
    try:
        with log.open("wb") as output:
            result = subprocess.run(
                ["xcrun", "xctrace", "export", "--input", str(source), "--toc", "--output", str(toc)],
                stdout=output, stderr=subprocess.STDOUT, timeout=timeout, check=False,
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
    recording_mode = summary.findtext("recording-mode", default="unknown")
    trace_start, trace_end = (
        int(datetime.fromisoformat(date).timestamp() * 1e9) for date in (start_date, end_date)
    )
    covered = [
        entry for entry in intervals
        if trace_start <= entry["signal_unix_ns"] <= entry["return_unix_ns"] <= trace_end
    ]
    print(f"G22_SCHEDULER_TRACE_COVERAGE completed_intervals={len(intervals)} "
          f"fully_covered={len(covered)} slow_covered={sum(x['latency_ms'] > 1000 for x in covered)} "
          f"recording_mode={recording_mode!r} trace_span_ms={(trace_end - trace_start) / 1e6}", flush=True)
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
        "recording_mode": recording_mode,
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


def raw_capture_sizes(trace):
    return [item.stat().st_size for item in trace.glob("*/Attachments/*.atrc") if item.is_file()]


def run_recording_controls(output, points_of_interest):
    # Run after the primary capture so these recordings cannot warm up its workload.
    variants = [("system", [])]
    if points_of_interest:
        variants.append(("system-poi", ["--instrument", "Points of Interest"]))
    for name, instruments in variants:
        directory = output / f"trace-control-{name}"
        directory.mkdir()
        trace = directory / "control.trace"
        recording_log = directory / "recording.log"
        started = time.monotonic()
        with recording_log.open("wb") as log:
            proc = subprocess.Popen(
                ["xcrun", "xctrace", "record", "--template", "System Trace",
                 "--all-processes", "--time-limit", "5s", "--no-prompt",
                 "--output", str(trace), *instruments],
                stdout=log, stderr=subprocess.STDOUT,
            )
            status, finalization = finalize_recording(proc, started + 60)
        raw = raw_capture_sizes(trace)
        schemas = read_trace_index(
            trace, directory / "trace-toc.xml", directory / "export.log", timeout=30,
        ) if trace.is_dir() else []
        print(f"G22_SCHEDULER_RECORD_CONTROL variant={name} exit={status} finalization={finalization} "
              f"raw_count={len(raw)} raw_bytes={sum(raw)} template_saved={(trace / 'form.template').is_file()} "
              f"scheduler_tables={has_scheduler_tables(schemas)}", flush=True)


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

    # The limit matches retention so the comparator's first interval can
    # remain in the ring until the recorder finalizes naturally.
    record_seconds = 20
    trace_duration = f"{record_seconds}s"
    recorder = [
        "xcrun", "xctrace", "record", "--template", "System Trace",
        "--all-processes", "--time-limit", trace_duration, "--window", trace_duration,
        "--no-prompt", "--output", str(trace),
    ]
    print(f"G22_SCHEDULER_RECORD_REQUEST limit={trace_duration} window={trace_duration}", flush=True)
    if points_of_interest:
        recorder.extend(["--instrument", "Points of Interest"])
    test = [
        "xcodebuild", "test-without-building", *xcode,
        "-skip-testing:ApoloEngineTests/HTTPStreamTests/testBoundedPrefetchWakeTraceComparison",
        "-skip-testing:ApoloEngineTests/HTTPStreamTests/testBoundedPrefetchWakeTraceComparisonMarkersFirst",
        "-skip-testing:ApoloEngineTests/HTTPStreamTests/testBoundedPrefetchWakeTraceComparisonOffFirst",
        "-skip-testing:ApoloEngineTests/HTTPStreamTests/testClearQueueDemandWakeGroupFirst",
        "-skip-testing:ApoloEngineTests/HTTPStreamTests/testClearQueueDemandWakeSemaphoreFirst",
        "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
        "-maximum-test-execution-time-allowance", "300",
    ]
    test_status, confirmed = capture(recorder, test, output, record_seconds)
    raw = raw_capture_sizes(trace)
    print(f"G22_SCHEDULER_RAW_CAPTURE count={len(raw)} bytes={sum(raw)} "
          f"template_saved={(trace / 'form.template').is_file()}", flush=True)
    marker_count = sum("G22_SCHEDULER_EVENT " in line for line in (output / "xcodebuild.log").read_text().splitlines())
    run_recording_controls(output, points_of_interest)
    sched_tables = export_index(trace, output)
    print(f"G22_SCHEDULER_RESULT test_exit={test_status} marker_count={marker_count} "
          f"scheduler_tables={sched_tables} start_confirmed={confirmed}")
    # Availability of the trace is reported independently of the XCTest gate.
    return test_status or (0 if confirmed and sched_tables and marker_count else 1)


if __name__ == "__main__":
    raise SystemExit(main())
