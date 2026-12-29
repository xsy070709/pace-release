"""Offline checks for the Flutter test harness. No SDK, credentials or app required."""

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from native import run_loopback as runner


class Reporting(unittest.TestCase):
    def test_exit_79_cascade_without_error_events_is_not_three_assertion_failures(self):
        events = [dict(type="group", group=dict(parentID=None, testCount=3))]
        for i, start in enumerate([0, 22000, 22000], 1):
            events.extend([
                dict(type="testStart", time=start, test=dict(id=i, name="private-marker")),
                dict(type="testDone", testID=i, time=22000, result="error", hidden=False),
            ])
        events.append(dict(type="done", time=22001, success=False))
        lines = [json.dumps(e) for e in events] + ["No tests were found."]
        status = runner.summarize(lines)
        self.assertEqual((status["failed"], status["incomplete"], status["not_started"]), (0, 3, 0))
        self.assertEqual(status["errors"], ["test/error_without_event"])
        self.assertFalse(status["success"])

    def test_machine_error_evidence_is_matched_by_test_id_even_when_out_of_order(self):
        events = [dict(type="testStart", test=dict(id=i, name="private-marker")) for i in range(4)]
        events += [dict(type="testDone", testID=i, result=r) for i, r in enumerate(
            ["error", "error", "failure", "success"])]
        events += [dict(type="print", testID=1, message="unrelated private-marker"),
                   dict(type="error", testID=0, error="private-marker"),
                   dict(type="done", success=False)]
        status = runner.summarize([json.dumps(e) for e in events])
        self.assertEqual((status["failed"], status["incomplete"], status["passed"]), (2, 1, 1))
        self.assertEqual(status["errors"], ["test/error", "test/error_without_event"])
        self.assertNotIn("private-marker", str(status))

    def test_missing_results_and_interrupted_tests_are_not_assertion_failures(self):
        events = [dict(type="testStart", test=dict(id=i, name=name)) for i, name in enumerate(
            ["loading suite", "(setUpAll)", "pass", "failure", "skipped", "lost", "interrupted"])]
        for i in range(5):
            events.append(dict(type="testDone", testID=i, result="failure" if i == 3 else "success",
                               hidden=i < 2, skipped=i == 4))
        events.extend([dict(type="error", testID=6, error="test did not complete"),
                       dict(type="testDone", testID=6, result="error"), dict(type="done", success=None)])
        events.insert(0, dict(type="group", group=dict(parentID=None, testCount=6)))
        lines = ["unrelated output", "[]"] + [json.dumps(e) for e in events]
        self.assertEqual(runner.summarize(lines),
                         dict(passed=1, failed=1, skipped=1, incomplete=2, not_started=1, errors=[], success=False))

    def test_teardown_diagnostics_never_echo_user_text_or_change_the_test_result(self):
        status = runner.summarize([
            '{"type":"testStart","test":{"id":1,"name":"example"}}',
            '{"type":"testDone","testID":1,"result":"success"}',
            '{"type":"testStart","test":{"id":2,"name":"(tearDownAll)"}}',
            '{"type":"error","testID":2,"error":"PathAccessException: private-marker"}',
            '{"type":"testDone","testID":2,"result":"error"}',
            '{"type":"done","success":false}',
        ])
        self.assertEqual(status["errors"], ["teardown/PathAccessException"])
        self.assertEqual((status["passed"], status["failed"]), (1, 0))
        self.assertNotIn("private-marker", str(status))
        self.assertFalse(status["success"])

    def test_shell_crash_is_an_interruption_even_with_a_terminal_error_event(self):
        status = runner.summarize([
            '{"type":"group","group":{"parentID":null,"testCount":3}}',
            '{"type":"testStart","test":{"id":1,"name":"example"}}',
            '{"type":"error","testID":1,"error":"Shell subprocess crashed private-marker"}',
            '{"type":"testDone","testID":1,"result":"error"}',
        ])
        self.assertEqual(status["errors"], ["test/Shell subprocess crashed"])
        self.assertEqual((status["incomplete"], status["not_started"], status["failed"]), (1, 2, 0))
        self.assertFalse(status["success"])

    def test_setup_failure_is_not_a_failed_business_assertion(self):
        status = runner.summarize([
            '{"type":"group","group":{"parentID":null,"testCount":6}}',
            '{"type":"testStart","test":{"id":1,"name":"(setUpAll)"}}',
            '{"type":"testDone","testID":1,"result":"error"}',
            '{"type":"done","success":false}',
        ])
        self.assertEqual(status["not_started"], 6)
        self.assertEqual(status["failed"], 0)
        self.assertFalse(status["success"])

    def test_process_failure_does_not_skip_later_files_or_reuse_a_port(self):
        fake = dict.fromkeys(("PACE_CLOUD_TEST_CERT_FILE", "PACE_CLOUD_TEST_KEY_FILE"), __file__)
        with patch.dict(os.environ, fake), patch.object(sys, "argv", ["runner", "--fast"]), \
                patch.object(runner.shutil, "which", return_value="flutter"), \
                patch.object(runner, "run_file", side_effect=[False, True, True]) as run:
            self.assertEqual(runner.main(), 1)
        self.assertEqual([x.args[1] for x in run.call_args_list], list(runner.SUITES))
        self.assertEqual(len({x.args[2] for x in run.call_args_list}), 3)

    def test_even_success_needs_a_closed_fixture_and_a_real_test(self):
        lines = b'{"type":"testStart","test":{"id":1,"name":"case"}}\n' \
                b'{"type":"testDone","testID":1,"result":"success"}\n{"type":"done","success":true}'
        result = subprocess.CompletedProcess([], 0, stdout=lines + b'\nprivate-marker')
        output = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp:
            leaf = Path(tmp) / "test.crt"
            leaf.write_bytes(b"-----BEGIN CERTIFICATE-----\nMA==\n-----END CERTIFICATE-----")
            env = dict(PACE_CLOUD_TEST_CERT_FILE=str(leaf))
            with patch.object(subprocess, "run", return_value=result), redirect_stdout(output):
                self.assertFalse(runner.run_file("flutter", "example", 12345, env, False))
        self.assertNotIn("private-marker", output.getvalue())

    def test_redacted_trace_preserves_timing_and_exit_without_raw_output(self):
        events = [dict(type="testStart", time=17, test=dict(id=5, name="private-marker")),
                  dict(type="print", testID=5, message="private-marker"),
                  dict(type="testDone", testID=5, time=22017, result="error", hidden=False),
                  dict(type="testStart", time=22017, test=dict(id=6, name="private-marker")),
                  dict(type="testDone", testID=6, time=22017, result="error", skipped="private-marker"),
                  dict(type="error", testID=6, error="private-marker", stackTrace="private-marker"),
                  dict(type="done", success=False, time="private-marker")]
        raw = ("private-marker\n" + "\n".join(map(json.dumps, events))).encode()
        result = subprocess.CompletedProcess([], 79, stdout=raw)
        output = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp:
            leaf = Path(tmp) / "test.crt"
            leaf.write_bytes(b"-----BEGIN CERTIFICATE-----\nMA==\n-----END CERTIFICATE-----")
            env = dict(PACE_CLOUD_TEST_CERT_FILE=str(leaf))
            with patch.object(subprocess, "run", return_value=result), redirect_stdout(output):
                for dest in (None, Path(tmp), Path(tmp)):
                    self.assertFalse(runner.run_file("flutter", "example", 12345, env, False, dest))
            inline = json.loads(output.getvalue().splitlines()[1])
            self.assertEqual((inline["exit"], inline["incomplete"], inline["failed"]), (79, 1, 1))
            traces = sorted(Path(tmp).glob("example-12345-*.json"))
            self.assertEqual(len(traces), 2)
            self.assertNotIn("private-marker", output.getvalue())
            for path in traces:
                text = path.read_text("utf8")
                self.assertNotIn("private-marker", text)
                report = json.loads(text)
                self.assertEqual(report, inline)
                self.assertEqual([item.get("time") for item in report["events"]],
                                 [17, 22017, 22017, 22017, None, None])
                self.assertEqual(report["events"][3], dict(type="testDone", result="error", time=22017, testID=6))

    def test_never_compile_a_bundled_key_into_the_test(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(subprocess, "run") as run:
            leaf = Path(tmp) / "test.crt"
            leaf.write_bytes(b"-----BEGIN CERTIFICATE-----\nMA==\n-----END CERTIFICATE-----\nPRIVATE KEY")
            with self.assertRaisesRegex(ValueError, "single public"):
                runner.run_file("flutter", "example", 12345, dict(PACE_CLOUD_TEST_CERT_FILE=str(leaf)), False)
            run.assert_not_called()


class FixtureLifetime(unittest.TestCase):
    def test_parent_pipe_or_runner_lease_closes_only_the_current_listener(self):
        # Use a real Python child and a second, unrelated socket. No process
        # discovery or PID-based kill is needed, even under a Windows venv.
        code = """
import sys, socketserver
from pathlib import Path
from native.test.loopback_cloud_server import serve
with socketserver.TCPServer(('127.0.0.1', 0), socketserver.BaseRequestHandler) as server:
    folder = Path(sys.argv[1])
    serve(server, {'port': server.server_address[1]}, sys.stdin.fileno(), folder, folder / "stop")
"""
        for stop in ("signal", "eof", "revoke", "marker"):
            with self.subTest(stop=stop), tempfile.TemporaryDirectory() as tmp, socket.socket() as other:
                other.bind(("127.0.0.1", 0))
                other.listen()
                active = Path(tmp) / "active"
                active.touch()
                with subprocess.Popen([sys.executable, "-u", "-c", code, tmp], cwd=runner.NATIVE.parent,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                    try:
                        port = json.loads(child.stdout.readline())["port"]
                        self.assertTrue((Path(tmp) / "fixture.pid").read_text("ascii").isdigit())
                        if stop == "revoke":
                            active.unlink()
                        elif stop == "marker":
                            (Path(tmp) / "stop").touch()
                        elif stop == "signal":
                            child.stdin.write(b"\n")
                            child.stdin.flush()  # Keep the write end open until the child exits.
                        else:
                            child.stdin.close()
                        self.assertEqual(child.wait(timeout=5), 0)
                    finally:
                        if child.poll() is None:
                            child.kill()
                with socket.socket() as probe:
                    probe.bind(("127.0.0.1", port))
                with socket.create_connection(other.getsockname(), timeout=2):
                    pass
