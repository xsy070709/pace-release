"""Offline checks for the optional paired-client assistant."""
import io
import json
import threading
import tempfile
from pathlib import Path
import unittest
from http.client import HTTPMessage
from unittest.mock import Mock, patch
from urllib import request, error

from pace.mobile import make_server
from pace.memory_store import MemoryStore


class ClientGatewayTest(unittest.TestCase):
    def rejected(self, path, lengths, *, enabled=True, chunked=False, body=None):
        server = make_server(None, "127.0.0.1", 0, "test", assistant=enabled)
        self.addCleanup(server.server_close)
        handler = object.__new__(server.RequestHandlerClass)
        handler.path = path
        handler.connection = Mock()
        handler.headers = HTTPMessage()
        for length in lengths:
            handler.headers.add_header("Content-Length", length)
        if chunked:
            handler.headers.add_header("Transfer-Encoding", "chunked")
        handler.rfile = io.BytesIO(b"bad!trailing") if body is None else body
        replies = []
        handler.reply = lambda status, data: replies.append((status, handler.rfile.tell()))
        with patch("pace.mobile.json.loads", side_effect=AssertionError("unexpected parse")):
            handler.do_POST()
        return replies, handler.rfile.read()

    def test_early_reply_precedes_bounded_discard(self):
        for path, enabled, status in [
            ("/tools/assistant_preview", True, 401),
            ("/tools/assistant_state", False, 403),
            ("/unknown", True, 404),
        ]:
            with self.subTest(path=path):
                self.assertEqual(self.rejected(path, ["4"], enabled=enabled),
                                 ([(status, 0)], b"trailing"))

    def test_early_reply_skips_ambiguous_or_excessive_bodies(self):
        untouched = ([(401, 0)], b"bad!trailing")
        for sizes in [[], ["-1"], ["bad"], ["4", "4"], ["65537"]]:
            with self.subTest(sizes=sizes):
                self.assertEqual(self.rejected("/tools/assistant_state", sizes), untouched)
        self.assertEqual(self.rejected("/sync", ["4"], chunked=True), untouched)
        self.assertEqual(self.rejected("/sync", [str(4 * 1024 * 1024 + 1)]), untouched)

    def test_early_reply_discard_has_one_deadline_and_tolerates_disconnect(self):
        body = io.BytesIO(b"x" * 32768)
        with patch("pace.mobile.monotonic", side_effect=[0, 0.02, 0.11]):
            self.assertEqual(self.rejected("/sync", ["32768"], body=body),
                             ([(401, 0)], b"x" * 16384))
        for cause in [TimeoutError(), ConnectionResetError()]:
            body = Mock(wraps=io.BytesIO())
            body.read1.side_effect = cause
            self.assertEqual(self.rejected("/sync", ["4"], body=body), ([(401, 0)], b""))
            body.read1.assert_called_once_with(4)
        self.assertEqual(self.rejected("/sync", ["128"]), ([(401, 0)], b""))

    def state(self, enable, token="test", memory=None, payload=None):
        server = make_server(None, "127.0.0.1", 0, "test", assistant=enable, memory=memory)
        self.addCleanup(server.server_close)
        thread = threading.Thread(target=server.handle_request, daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        req = request.Request(f"http://127.0.0.1:{server.server_port}/tools/assistant_state",
                              data=json.dumps(payload if payload is not None else {}).encode(),
                              headers={"Authorization": "Bearer " + token})
        try:
            with request.build_opener(request.ProxyHandler({})).open(req, timeout=5) as r:
                return r.status, json.load(r)
        except error.HTTPError as exc:
            return exc.code, None

    def test_state_requires_pairing_and_opt_in(self):
        self.assertEqual(self.state(False)[0], 403)
        self.assertEqual(self.state(True, token="wrong")[0], 401)
        self.assertEqual(self.state(True, payload={"extra": 1})[0], 400)
        self.assertIn("error", self.state(True)[1])

    def test_state_returns_selected_history_and_redacted_memories(self):
        with tempfile.TemporaryDirectory() as folder:
            store = MemoryStore(Path(folder) / "assistant.sqlite3")
            store.select_thread("工作")
            store.append("默认", "其他对话", "不可混入")
            for i in range(25):
                store.append("工作", f"问题 {i}", f"回答 {i}")
            store.append("工作", "安排会议", "可以安排。\n待确认的预览，未核实写入：[{\"title\":\"计划\"}]")
            store.remember("偏好", "上午")
            store.remember("偏好", "下午")
            status, state = self.state(True, memory=store)
            self.assertEqual(status, 200)
            self.assertEqual(state["current"], "工作")
            self.assertEqual(set(state["conversations"]), {"默认", "工作"})
            self.assertEqual(len(state["messages"]), 40)
            self.assertEqual(state["messages"][0], {"role": "user", "text": "问题 6"})
            self.assertEqual(state["messages"][-1], {"role": "assistant", "text": "可以安排。"})
            self.assertEqual(state["memories"], [{"key": "偏好", "value": "下午"}])
            self.assertNotIn("其他对话", json.dumps(state, ensure_ascii=False))
            self.assertNotIn("未核实写入", json.dumps(state, ensure_ascii=False))

    def post(self, enable, token="test", memory=None, text="会议地点改到教室"):
        server = make_server(None, "127.0.0.1", 0, "test", assistant=enable, memory=memory)
        self.addCleanup(server.server_close)
        server.timeout = 3
        thread = threading.Thread(target=server.handle_request, daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        event = dict(uid="e1", type="event", title="会议", all_day=False,
                     start="2027-01-01T01:00:00Z", end="2027-01-01T02:00:00Z",
                     priority=3, loc="", reminder_minutes=15)
        payload = dict(text=text, group="", events=[event], previous=None, range=None)
        req = request.Request(f"http://127.0.0.1:{server.server_port}/tools/assistant_preview",
                              data=json.dumps(payload).encode(),
                              headers={"Authorization": "Bearer " + token})
        try:
            with request.build_opener(request.ProxyHandler({})).open(req, timeout=5) as r:
                return r.status, json.load(r)
        except error.HTTPError as exc:
            return exc.code, None

    @patch("pace.assistant.call")
    def test_paired_memory_after_gateway_restart(self, model):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "assistant.sqlite3"
            def send(text, token="test"):
                return self.post(True, token, MemoryStore(path), text)
            self.assertEqual(send("记住 会议偏好=下午")[0], 200)
            self.assertEqual(send("查看记忆", "wrong"), (401, None))
            self.assertEqual(send("新对话 生活")[0], 200)
            self.assertIn("下午", send("查看记忆")[1]["notes"])
            model.assert_not_called()
            model.return_value = None, "可以下午开。"
            answer = send("你建议什么时候开会？")[1]
            self.assertEqual(answer["notes"], "可以下午开。")
            self.assertNotIn("calendar_turn", answer)
            reopened = self.state(True, memory=MemoryStore(path))[1]
            self.assertNotIn("calendar_turn", str(reopened))
            self.assertEqual(reopened["messages"][-1]["calendar_write"],
                             dict(state="not_written", editable_count=0, count=0))
            context = json.loads(model.call_args.args[0][-1]["content"])
            self.assertEqual(context["personal_memory"], {"会议偏好": "下午"})
            self.assertNotIn("events", context)
            self.assertNotIn("会议地点改到教室", str(context))

    @patch("pace.assistant.call")
    def test_requires_opt_in_and_pairing(self, model):
        self.assertEqual(self.post(False)[0], 403)
        self.assertEqual(self.post(True, "wrong")[0], 401)
        with self.assertRaises(ValueError):
            make_server(None, "0.0.0.0", 0, "test", assistant=True)
        model.assert_not_called()

    @patch("pace.assistant.call")
    def test_local_preview(self, model):
        for location, expected in [("教室", [0]), ("", [])]:
            model.side_effect = [
                ("a", dict(first="2027-01-01", last="2027-01-01")),
                ("b", dict(notes="", changes=[dict(ref=0, action="move", loc=location)]))]
            status, result = self.post(True)
            self.assertEqual(status, 200)
            self.assertEqual(result["editable"], expected)
            self.assertEqual(result["rows"][0]["before"]["loc"], "")
            self.assertEqual(result["rows"][0]["after"]["loc"], location)
