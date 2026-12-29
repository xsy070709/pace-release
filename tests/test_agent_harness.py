"""Actual desktop JSONL helper + loopback protocol tests (no model credentials)."""
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def item(uid, day):
    return dict(uid=uid, title=uid, type="event", all_day=False,
                start=day+"T01:00:00Z", end=day+"T02:00:00Z",
                loc="", remark="", priority=3, reminder_minutes=15)


def query(first, last):
    return dict(notes="", changes=[], query_again=dict(first=first, last=last))


def proposal(priority):
    return dict(notes="请核对", query_again=None, changes=[dict(
        action="add", type="task", title="提交", start="2027-01-02 20:00",
        end="2027-01-02 20:00", priority=priority, source="2027年1月2日20点新建任务提交")])


class AgentHarnessTest(unittest.TestCase):
    def run_helper(self, mode, script, text="2027年1月2日20点新建任务提交", workspace=None, followup=None):
        requests = []
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_POST(self):
                request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                i = len(requests)
                requests.append((self.path, request))
                args = script[i]
                call_id = f"call_{i}"
                if mode == "responses":
                    contents = ([dict(type="reasoning", id=f"rs_{i}", encrypted_content="opaque-test")]
                                if i == 0 else [])
                    if isinstance(args, str):
                        contents.append(dict(type="message", content=[dict(type="output_text", text=args)]))
                    else:
                        contents.append(dict(type="function_call", name="calendar_step",
                                             call_id=call_id, arguments=json.dumps(args)))
                    result = dict(status="completed", output=contents)
                    if i == 0:
                        result["usage"] = dict(input_tokens=1200, output_tokens=30,
                                               input_tokens_details=dict(cached_tokens=0))
                else:
                    message = (dict(content=args) if isinstance(args, str) else
                               dict(content="", tool_calls=[dict(id=call_id, type="function",
                                    function=dict(name="calendar_step", arguments=json.dumps(args)))]))
                    if i == 0 and not isinstance(args, str):
                        message["reasoning_content"] = "opaque-test"
                    result = dict(choices=[dict(message=message)])
                    if i == 0:
                        result["usage"] = dict(prompt_tokens=1200, completion_tokens=30,
                                               prompt_cache_hit_tokens=0)
                raw = json.dumps(result).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            with tempfile.TemporaryDirectory() as folder:
                Path(folder, "provider.json").write_text(json.dumps(dict(
                    provider="custom", baseUrl=f"http://127.0.0.1:{server.server_port}/v1",
                    model="synthetic-model", secret="", protocol=mode)), encoding="utf-8")
                payload = dict(text=text, group="", previous=None, range=None, events=[
                    item("one", "2027-01-01"), item("two", "2027-01-02"), item("outside", "2027-07-01")])
                if workspace is not None: payload["workspace"] = workspace
                lines = [dict(op="assistant_preview", body=payload, runId=7)]
                if followup is not None:
                    next_payload = dict(payload, text=followup)
                    next_payload.pop("workspace", None)
                    lines.append(dict(op="assistant_preview", body=next_payload, runId=9))
                lines.append(dict(op="assistant_state", body={}))
                p = subprocess.run([sys.executable, "-m", "pace.embedded", "--folder", folder],
                                   input="\n".join(json.dumps(x, ensure_ascii=False) for x in lines)+"\n",
                                   encoding="utf-8", capture_output=True, timeout=25)
                self.assertEqual(p.returncode, 0, p.stderr)
                output = [json.loads(line) for line in p.stdout.splitlines()]
                frames = [frame for frame in output if "agentProgress" in frame]
                self.assertTrue(all(frame["agentProgress"]["runId"] in ({7, 9} if followup is not None else {7}) for frame in frames))
                self.assertNotIn("opaque-test", p.stdout)
                return requests, frames, output[-2], output[-1]
        finally:
            server.shutdown()
            server.server_close()
            worker.join()

    def test_actual_adapters_retry_expand_query_and_maintain_cache_prefix(self):
        script = [query("2027-01-01", "2027-07-01"),
                  query("2027-01-01", "2027-01-01"),
                  query("2027-01-01", "2027-01-02"), proposal(99), proposal(3)]
        for mode in ("chat_completions", "responses"):
            with self.subTest(mode=mode):
                requests, frames, result, state = self.run_helper(mode, script)
                self.assertEqual(len(requests), 5)
                self.assertEqual(result.get("editable"), [0], result)
                self.assertEqual(result["calendar_write"]["state"], "not_written")
                self.assertEqual(result["rows"][0]["after"]["priority"], 3)
                self.assertTrue(any(x["agentProgress"]["phase"] == "retrying" for x in frames))
                self.assertTrue(any(x["agentProgress"]["phase"] == "reading" for x in frames))
                self.assertNotIn("opaque-test", json.dumps(state))
                history_key = "input" if mode == "responses" else "messages"
                path = "/v1/responses" if mode == "responses" else "/v1/chat/completions"
                for i, (url, req) in enumerate(requests):
                    self.assertEqual(url, path)
                    self.assertEqual(req["tools"], requests[0][1]["tools"])
                    self.assertEqual(req["max_output_tokens" if mode == "responses" else "max_tokens"], 3000)
                    if i:
                        before = requests[i-1][1][history_key]
                        self.assertEqual(req[history_key][:len(before)], before)
                    self.assertNotIn("outside", json.dumps(req[history_key]))
                self.assertIn("opaque-test", json.dumps(requests[1][1][history_key]))
                tools = [x for x in requests[-1][1][history_key]
                         if x.get("type") == "function_call_output" or x.get("role") == "tool"]
                self.assertEqual(len(tools), 4)
                payloads = [json.loads(x["output"] if mode == "responses" else x["content"]) for x in tools]
                self.assertFalse(payloads[0]["ok"])
                self.assertEqual([a["title"] for a in payloads[1]], ["one"])
                self.assertEqual([a["title"] for a in payloads[2]["items"]], ["two"])
                self.assertEqual(payloads[2]["already_read"], 1)
                self.assertFalse(payloads[3]["ok"])
                self.assertEqual([x.get("call_id", x.get("tool_call_id")) for x in tools],
                                 [f"call_{i}" for i in range(4)])
                self.assertEqual(result["agent_metrics"]["calls"][0]["usage"]["cachedInputTokens"], 0)
                self.assertIsNone(result["agent_metrics"]["calls"][1]["usage"])

    def test_agent_exhaustion_is_read_only_and_direct_question_can_end_after_read(self):
        for script, expected in (
            ([query("2027-01-01", "2027-07-01")] * 5, 5),
            ([query("2027-01-01", "2027-01-01"), "请问是上午还是下午？"], 2),
        ):
            requests, _, result, _ = self.run_helper("chat_completions", script, "安排会议")
            self.assertEqual(len(requests), expected)
            self.assertEqual(result["editable"], [])
            self.assertEqual(result["rows"], [])
            self.assertTrue(result["notes"])
