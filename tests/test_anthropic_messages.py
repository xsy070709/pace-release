"""Native Anthropic Messages fixtures through the actual desktop helper.

No model account, billing or private data. The HTTP server is loopback only.
"""
import base64
import copy
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

from pace.anthropic_messages import messages_payload, messages_response
from pace.provider import Provider, _dpapi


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


def call(i, args, name="calendar_step", thoughts=False, usage=None, stop="tool_use"):
    blocks = []
    if thoughts:
        blocks.extend([dict(type="thinking", thinking="fixture-private-thought", signature="fixture-signature"),
                       dict(type="redacted_thinking", data="fixture-redacted")])
    blocks.append(dict(type="tool_use", id=f"tool_{i}", name=name, input=args))
    response = dict(type="message", role="assistant", stop_reason=stop, content=blocks)
    if usage is not None:
        response["usage"] = usage
    return response


def answer(text, stop="end_turn"):
    return dict(type="message", role="assistant", stop_reason=stop, content=[dict(type="text", text=text)])


def without_cache(turns):
    result = copy.deepcopy(turns)
    for turn in result:
        for block in turn["content"]:
            block.pop("cache_control", None)
    return result


class AnthropicMessagesTest(unittest.TestCase):
    def helper(self, script, cache=True, run=True, workspace=None, text="2027年1月2日20点新建任务提交", followup=None):
        requests = []
        key = "synthetic-anthropic-key"
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_): pass
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                i = len(requests)
                requests.append(dict(path=self.path, data=body,
                    key=self.headers.get("x-api-key"), version=self.headers.get("anthropic-version"),
                    authorization=self.headers.get("Authorization")))
                raw = json.dumps(script[i]).encode()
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
                secret = base64.b64encode(_dpapi(key.encode())).decode() if os.name == "nt" else ""
                Path(folder, "provider.json").write_text(json.dumps(dict(
                    provider="custom", baseUrl=f"http://127.0.0.1:{server.server_port}",
                    model="synthetic-claude", secret=secret, protocol="anthropic_messages", promptCache=cache)))
                payload = dict(text=text, group="", previous=None, range=None,
                               events=[item("one", "2027-01-01"), item("two", "2027-01-02"), item("outside", "2027-07-01")])
                if workspace is not None: payload["workspace"] = workspace
                lines = [dict(op="assistant_preview", body=payload, **({"runId": 8} if run else {}))]
                if followup is not None:
                    next_payload = dict(payload, text=followup)
                    next_payload.pop("workspace", None)
                    lines.append(dict(op="assistant_preview", body=next_payload, runId=9))
                lines.append(dict(op="assistant_state", body={}))
                p = subprocess.run([sys.executable, "-m", "pace.embedded", "--folder", folder],
                                   input="\n".join(json.dumps(x, ensure_ascii=False) for x in lines)+"\n",
                                   encoding="utf-8", capture_output=True, timeout=25)
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertNotIn("fixture-private-thought", p.stdout)
                self.assertNotIn("fixture-signature", p.stdout)
                self.assertNotIn("fixture-redacted", p.stdout)
                self.assertNotIn(key, p.stdout)
                output = [json.loads(line) for line in p.stdout.splitlines()]
                for req in requests:
                    self.assertEqual(req["path"], "/v1/messages")
                    self.assertEqual(req["version"], "2023-06-01")
                    self.assertEqual(req["key"], key if os.name == "nt" else None)
                    self.assertIsNone(req["authorization"])
                return requests, [frame for frame in output if "agentProgress" in frame], output[-2], output[-1]
        finally:
            server.shutdown()
            server.server_close()
            worker.join()

    def test_five_round_messages_real_helper_cache_and_opaque_continuation(self):
        script = [
            call(0, query("2027-01-01", "2027-07-01"), thoughts=True,
                 usage=dict(input_tokens=10, output_tokens=30, cache_read_input_tokens=0, cache_creation_input_tokens=1200)),
            call(1, query("2027-01-01", "2027-01-01"),
                 usage=dict(input_tokens=50, output_tokens=15, cache_read_input_tokens=1200, cache_creation_input_tokens=0)),
            call(2, query("2027-01-01", "2027-01-02"), usage=dict(input_tokens=14, output_tokens=10)),
            call(3, proposal(99)), call(4, proposal(3))]
        requests, frames, result, state = self.helper(script)
        self.assertEqual(len(requests), 5)
        self.assertEqual(result.get("editable"), [0], result)
        self.assertEqual(result["calendar_write"]["state"], "not_written")
        self.assertEqual(result["rows"][0]["after"]["priority"], 3)
        self.assertTrue(any(f["agentProgress"]["phase"] == "retrying" for f in frames))
        payloads = [r["data"] for r in requests]
        for i, body in enumerate(payloads):
            self.assertEqual(body["max_tokens"], 3000)
            self.assertEqual(body["tools"], payloads[0]["tools"])
            self.assertEqual(body["system"], payloads[0]["system"])
            self.assertEqual(body["tool_choice"], {"type": "auto", "disable_parallel_tool_use": True})
            self.assertEqual(body["system"][-1]["cache_control"], {"type": "ephemeral"})
            self.assertEqual(body["messages"][-1]["content"][-1]["cache_control"], {"type": "ephemeral"})
            self.assertTrue(all(m["role"] in ("assistant","user") for m in body["messages"]))
            self.assertNotIn("outside", json.dumps(body))
            if i:
                prior = without_cache(payloads[i-1]["messages"])
                self.assertEqual(without_cache(body["messages"])[:len(prior)], prior)
        replay = payloads[1]["messages"][-2]["content"]
        self.assertEqual(replay, script[0]["content"])  # exact thinking, redacted thinking and tool use
        outputs = [b for m in payloads[-1]["messages"] for b in m["content"] if b["type"] == "tool_result"]
        self.assertEqual([b["tool_use_id"] for b in outputs], ["tool_0","tool_1","tool_2","tool_3"])
        self.assertTrue(outputs[0]["is_error"])
        self.assertFalse(outputs[1].get("is_error", False))
        self.assertTrue(outputs[3]["is_error"])
        self.assertEqual([x["title"] for x in json.loads(outputs[1]["content"])], ["one"])
        supplement = json.loads(outputs[2]["content"])
        self.assertEqual(supplement["already_read"], 1)
        self.assertEqual([x["title"] for x in supplement["items"]], ["two"])
        usage = [c["usage"] for c in result["agent_metrics"]["calls"]]
        self.assertEqual(usage[0], dict(inputTokens=1210, outputTokens=30, cachedInputTokens=0,
                                       uncachedInputTokens=10, cacheCreationInputTokens=1200))
        self.assertEqual(usage[1]["inputTokens"], 1250)
        self.assertEqual(usage[2], dict(uncachedInputTokens=14, outputTokens=10))
        self.assertIsNone(usage[3])
        self.assertTrue(state["messages"])

    def test_typed_invalid_parameters_recover_without_cache_legacy_endpoint(self):
        # Even the old no-progress transport chooses a consistent harness for
        # Anthropic; missing genuine tool parameters receive typed is_error.
        requests, frames, result, _ = self.helper([
            call(0, {"notes": ""}), call(1, query("2027-01-01", "2027-01-01")),
            answer("请问是哪一项日程？")], cache=False, run=False)
        self.assertEqual(len(requests), 3)
        self.assertEqual(frames, [])
        self.assertEqual(result["rows"], [])
        self.assertNotIn("cache_control", json.dumps(requests, ensure_ascii=False))
        returned = requests[1]["data"]["messages"][-1]["content"][0]
        self.assertEqual(returned["tool_use_id"], "tool_0")
        self.assertTrue(returned["is_error"])

    def test_truncated_or_text_simulated_tool_cannot_write(self):
        for script, count in [
            ([call(0, proposal(3), stop="max_tokens")], 1),
            ([answer(json.dumps(proposal(3))), answer("请补充日期。")], 2),
        ]:
            requests, _, result, _ = self.helper(script, cache=False)
            self.assertEqual(len(requests), count)
            self.assertFalse(result.get("rows"))
            if count == 1:
                self.assertIn("error", result)
            else:
                self.assertNotIn('"type": "tool_use"', json.dumps(requests[1]["data"]["messages"]))

    def test_payload_for_workspace_forces_single_tool_and_keeps_system_out_of_roles(self):
        messages = [{"role":"system", "content":"only local preview"},
                    {"role":"user", "content":"find note"}]
        payload = messages_payload(messages, "preview_workspace", "preview", {"type":"object"},
                                   "synthetic", False)
        self.assertEqual(payload["tool_choice"],
                         {"type":"tool", "name":"preview_workspace", "disable_parallel_tool_use":True})
        self.assertEqual(payload["system"], [{"type":"text","text":"only local preview"}])
        self.assertEqual(payload["messages"][0]["role"], "user")
        self.assertNotIn("cache_control", json.dumps(payload))
        self.assertNotIn("cache_control", json.dumps(messages))
        with self.assertRaises(RuntimeError):
            messages_response(call(1, proposal(3), stop="max_tokens"))

    def test_configuration_normalizes_endpoint_and_requires_new_secret_for_new_origin(self):
        with tempfile.TemporaryDirectory() as folder, patch("pace.provider._dpapi", side_effect=lambda b,decrypt=False:b[::-1]), \
             patch("pace.codex_provider.status", return_value="ready"):
            provider = Provider(folder)
            first = provider.set(provider="custom", baseUrl="https://example.com/v1/messages", model="synthetic",
                                 apiKey="fixture-key", protocol="anthropic_messages", promptCache=True)
            self.assertEqual(first["baseUrl"], "https://example.com/v1")
            self.assertTrue(first["promptCache"])
            self.assertTrue(first["hasKey"])
            self.assertTrue(provider.set(provider="custom", baseUrl="https://example.com/v1",
                model="synthetic", apiKey="", protocol="anthropic_messages", promptCache=False)["hasKey"])
            second = provider.set(provider="custom", baseUrl="https://other.example.com", model="synthetic",
                                  apiKey="", protocol="anthropic_messages")
            self.assertEqual(second["baseUrl"], "https://other.example.com/v1")
            self.assertFalse(second["hasKey"])
            self.assertFalse(second["promptCache"])
            with patch("pace.provider.build_opener") as send, self.assertRaises(RuntimeError):
                provider.call(messages=[], name="calendar_step", description="fixture", properties={})
            send.assert_not_called()
