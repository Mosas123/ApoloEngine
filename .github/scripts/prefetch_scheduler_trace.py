"""Record a bounded host System Trace around the focused iOS Simulator test."""

import json
import os
import pathlib
import signal
import subprocess
import time
import xml.etree.ElementTree as ET


def stop_recorder(proc):
    if proc.poll() is None:
        proc.send_signal(signal.SIGINT)
        try:
            proc.wait(timeout=25)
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
            # Let xctrace finish writing its document at the configured
            # recording limit before falling back to an interrupt.
            try:
                recorder.wait(timeout=65)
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
    return has_scheduler_tables(schemas)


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
        "CODE_SIGNING_ALLOWED=NO", "-parallel-testing-enabled", "NO",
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
        "--all-processes", "--time-limit", "150s", "--no-prompt", "--output", str(trace),
    ]
    if points_of_interest:
        recorder.extend(["--instrument", "Points of Interest"])
    test = [
        "xcodebuild", "test-without-building", *xcode,
        "-only-testing:ApoloEngineTests/HTTPStreamTests/testBoundedPrefetchWakeSchedulerTrace",
        "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
        "-maximum-test-execution-time-allowance", "120",
    ]
    test_status = capture(recorder, test, output)
    marker_count = sum("G22_SCHEDULER_EVENT " in line for line in (output / "xcodebuild.log").read_text().splitlines())
    sched_tables = export_index(trace, output)
    print(f"G22_SCHEDULER_RESULT test_exit={test_status} marker_count={marker_count} scheduler_tables={sched_tables}")
    # Availability of the trace is reported independently of the XCTest gate.
    return test_status or (0 if sched_tables and marker_count else 1)


if __name__ == "__main__":
    raise SystemExit(main())
