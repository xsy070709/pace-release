"""Run the two-client Flutter suites in independent processes on loopback."""

import argparse
import base64
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time


NATIVE = Path(__file__).resolve().parent
SUITES = ("schedule_cutover_ui", "schedule_conflict_and_guard", "incremental_ui")


def fresh_port(used):
    for _ in range(32):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
            if port not in used:
                used.add(port)
                return port
    raise RuntimeError("No fresh loopback port")


def summarize(lines, trace=None):
    """Correlate outcomes with error events, regardless of arrival order."""
    started, outcomes, interrupted, reported = set(), {}, set(), set()
    phases, errors = {}, set()
    planned = 0
    finished = False
    for line in lines:
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        kind = event.get("type")
        if trace is not None and kind in ("testStart", "testDone", "error", "done"):
            # Never persist free-form names, messages, stacks, paths or logs.
            item = {"type": kind}
            test_id = event["test"]["id"] if kind == "testStart" else event.get("testID")
            for key, value in (("time", event.get("time")), ("testID", test_id)):
                if type(value) is int and 0 <= value <= 2**53 - 1:
                    item[key] = value
            if kind == "testDone" and event.get("result") in ("success", "failure", "error"):
                item["result"] = event["result"]
            for key in ("skipped", "hidden", "success", "isFailure"):
                if isinstance(event.get(key), bool):
                    item[key] = event[key]
            trace.append(item)
        if kind == "group" and event["group"]["parentID"] is None:
            planned = event["group"]["testCount"]
        elif kind == "testStart":
            test = event["test"]
            for prefix, phase in (("loading ", "load"), ("(setUpAll)", "setup"), ("(tearDownAll)", "teardown")):
                if test["name"].startswith(prefix):
                    phases[test["id"]] = phase
                    break
            else:
                started.add(test["id"])
        elif kind in ("error", "print") and "testID" in event:
            message = event.get("error") or event.get("message") or ""
            if "did not complete" in message.lower():
                interrupted.add(event["testID"])
            elif kind == "error":
                reported.add(event["testID"])
                if "Shell subprocess crashed" in message:
                    interrupted.add(event["testID"])
                # A nonzero exit after every scenario passed can come from
                # teardown. Expose only known categories, never raw logs.
                phase = phases.get(event["testID"], "test" if event["testID"] in started else "runner")
                hint = next((s for s in ("WinError 10048", "PathAccessException", "SocketException",
                                         "TimeoutException", "HTTPS fixture failed to stop", "HTTPS fixture exited abnormally",
                                         "HTTPS fixture exited before readiness", "HTTPS fixture readiness timed out",
                                         "Shell subprocess crashed") if s in message), "error")
                errors.add(f"{phase}/{hint}")
        elif kind == "testDone" and event.get("hidden") is not True:
            outcomes[event["testID"]] = "skip" if event.get("skipped") is True else event["result"]
        elif kind == "done":
            finished = event.get("success") is True
    incomplete = (started & interrupted) | (started - outcomes.keys())
    # Some Windows test runner crashes emit only testDone(result=error)
    # for the current and subsequent cases. Neither the process exit code
    # nor the duration proves that an individual assertion failed.
    unclassified = {i for i in started - incomplete - reported if outcomes[i] == "error"}
    if unclassified:
        errors.add("test/error_without_event")
        incomplete.update(unclassified)
    actual = [outcomes[i] for i in started - incomplete]
    passed, skipped = actual.count("success"), actual.count("skip")
    return dict(passed=passed, failed=len(actual) - passed - skipped,
                skipped=skipped, incomplete=len(incomplete),
                not_started=max(0, planned - len(started)), errors=sorted(errors), success=finished)


def run_file(flutter, suite, port, env, fast, trace_dir=None):
    public = Path(env["PACE_CLOUD_TEST_CERT_FILE"]).read_bytes()
    # A private key accidentally concatenated to the certificate must never
    # reach the command line or the compiled Flutter test snapshot.
    if public.count(b"-----BEGIN ") != 1 or b"PRIVATE KEY" in public:
        raise ValueError("Expected a single public test certificate")
    ssl.PEM_cert_to_DER_cert(public.decode("ascii").strip())
    command = [flutter, "test", "--machine", "--concurrency=1", "--no-pub",
               f"--dart-define=PACE_CLOUD_ORIGIN=https://127.0.0.1:{port}",
               "--dart-define=PACE_LOCAL_CLOUD_CERT=" + base64.b64encode(public).decode("ascii")]
    if fast:
        command.append("--dart-define=PACE_DEMO_FAST_SYNC=true")
    command.append(f"test/{suite}_e2e_test.dart")
    with tempfile.TemporaryDirectory(prefix="pace-e2e-") as folder:
        run = Path(folder)
        lease = run / "active"
        lease.touch()
        print(f"Running {suite} on loopback port {port}", flush=True)
        try:
            result = subprocess.run(command, cwd=NATIVE, env=dict(env, PACE_LOOPBACK_RUN=folder),
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        finally:
            lease.unlink(missing_ok=True)
            deadline = time.monotonic() + 5
            while (run / "fixture.pid").exists() and not (run / "closed").exists():
                if time.monotonic() >= deadline:
                    break
                time.sleep(0.05)
        registered = (run / "fixture.pid").is_file()
        closed = (run / "closed").is_file()
        late_exit = (run / "late-exit").is_file()
        trace = []
        status = summarize(result.stdout.splitlines(), trace)
        ok = (result.returncode == 0 and registered and closed and status["success"] and not status["errors"]
              and status["passed"] > 0 and not any(
                  status[k] for k in ("failed", "skipped", "incomplete", "not_started")))
        report = dict(suite=suite, port=port, exit=result.returncode, registered=registered,
                      closed=closed, late_exit=late_exit, ok=ok, **status)
        if trace_dir is not None:
            with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=trace_dir, delete=False,
                                             prefix=f"{suite}-{port}-", suffix=".json") as f:
                json.dump(dict(report, events=trace), f, indent=2)
                report["trace_file"] = Path(f.name).name
        elif not ok:
            report["events"] = trace
        print(json.dumps(report), flush=True)
        return ok


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fast", action="store_true", help="Use the demo foreground poll interval")
    parser.add_argument("--trace-dir", type=Path, help="Save per-file timing and outcome events without raw messages")
    args = parser.parse_args()
    flutter = shutil.which("flutter")
    if not flutter:
        parser.error("Flutter is required on PATH")
    env = dict(os.environ, PACE_SYNC_SERVER_ROOT=str(NATIVE.parent), PACE_PYTHON=sys.executable)
    # The Windows venv launcher starts a second process and waits for it.
    # Have Dart own the listener directly, as in pace.sync.host.
    if os.name == "nt" and sys.prefix != sys.base_prefix:
        env["PACE_LOOPBACK_EXECUTABLE"] = sys._base_executable
    else:
        env.pop("PACE_LOOPBACK_EXECUTABLE", None)
    for name in ("PACE_CLOUD_TEST_CERT_FILE", "PACE_CLOUD_TEST_KEY_FILE"):
        if not Path(env.get(name, "")).is_file():
            parser.error(f"Missing {name}")
        env[name] = str(Path(env[name]).resolve())
    used = set()
    if args.trace_dir is not None:
        args.trace_dir.mkdir(parents=True, exist_ok=True)
    # A failed file must not suppress, or share its port with, the next one.
    results = [run_file(flutter, suite, fresh_port(used), env, args.fast, args.trace_dir) for suite in SUITES]
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
