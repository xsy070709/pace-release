import base64
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from pace.embedded import Embedded
from pace.provider import Provider, _dpapi
from pace.assistant import parse_model_message


class EmbeddedTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.app = Embedded(self.folder.name)

    def send(self, text):
        return self.app.dispatch("assistant_preview", {
            "text": text, "group": "", "events": [], "previous": None, "range": None})

    def test_history_and_memory_persist_without_model(self):
        with patch("pace.assistant.call", side_effect=AssertionError("model used")):
            self.send("记住 会议偏好=下午")
            self.send("新对话 课程")
            state = Embedded(self.folder.name).dispatch("assistant_state", {})
        self.assertEqual(state["current"], "课程")
        self.assertEqual(state["memories"], [{"key": "会议偏好", "value": "下午"}])
        self.assertEqual(state["messages"], [])

    def test_custom_url_and_credential_isolation(self):
        provider = Provider(self.folder.name)
        # Simulate protected bytes so the test is portable and inspects configuration.
        with patch("pace.provider._dpapi", side_effect=lambda data, decrypt=False: data[::-1]), \
             patch("pace.codex_provider.status", return_value="ready"):
            result = provider.set(provider="custom", baseUrl="https://example.com/v1",
                                  model="example", apiKey="secret-credential")
            self.assertTrue(result["hasKey"])
            self.assertNotIn("secret-credential", json.dumps(result))
            self.assertNotIn("secret-credential", provider.path.read_text(encoding="utf-8"))
            self.assertTrue(provider.set(provider="custom", baseUrl="https://example.com/v1",
                                         model="example-2", apiKey="")["hasKey"])
            provider.set(provider="chatgpt", baseUrl="", model="", apiKey="")
            self.assertTrue(provider.set(provider="custom", baseUrl="https://example.com/v1",
                                         model="example", apiKey="")["hasKey"])
            self.assertFalse(provider.set(provider="custom", baseUrl="https://other.example/v1",
                                          model="example", apiKey="")["hasKey"])
            for invalid in ("http://example.com/v1", "https://user:pass@example.com/v1",
                            "https://example.com/v1?key=secret"):
                with self.assertRaises(ValueError):
                    provider.set(provider="custom", baseUrl=invalid, model="x", apiKey="")
            self.assertFalse(provider.set(provider="custom", baseUrl="http://127.0.0.1:8888/v1",
                                          model="x", apiKey="")["hasKey"])

    def test_custom_commit_does_not_probe_slow_codex_status(self):
        provider = Provider(self.folder.name)
        with patch("pace.provider._dpapi", side_effect=lambda data, decrypt=False: data[::-1]), \
             patch("pace.codex_provider.status", side_effect=AssertionError("unexpected status probe")):
            result = provider.set(provider="custom", baseUrl="https://synthetic.invalid/v1",
                                  model="synthetic", apiKey="synthetic-test-key",
                                  protocol="anthropic_messages", promptCache=True)
        self.assertEqual(result["provider"], "custom")
        self.assertEqual(result["chatgpt"], "unknown")
        self.assertEqual(Provider(self.folder.name).config["model"], "synthetic")
        self.assertTrue(Provider(self.folder.name).config["promptCache"])

    def test_protocol_switch_cannot_reuse_key_for_different_origin(self):
        provider = Provider(self.folder.name)
        with patch("pace.provider._dpapi", side_effect=lambda data, decrypt=False: data[::-1]), \
             patch("pace.codex_provider.status", return_value="ready"):
            first = provider.set(provider="custom", baseUrl="https://example.com/v1/chat/completions",
                                 model="model", apiKey="fixture-custom-key", protocol="chat_completions")
            self.assertTrue(first["hasKey"])
            switched = provider.set(provider="custom", baseUrl="https://example.com/v1/responses",
                                    model="model", apiKey="", protocol="responses")
            self.assertTrue(switched["hasKey"])
            self.assertEqual(switched["protocol"], "responses")
            for other in ("https://other.example.com/v1", "https://example.com:9443/v1",
                          "http://127.0.0.1:1234/v1"):
                provider.set(provider="custom", baseUrl="https://example.com/v1",
                             model="model", apiKey="fixture-custom-key", protocol="responses")
                result = provider.set(provider="custom", baseUrl=other, model="model", apiKey="", protocol="responses")
                self.assertFalse(result["hasKey"])
                self.assertNotIn("fixture-custom-key", provider.path.read_text(encoding="utf-8"))
                if other.startswith("https://"):
                    with patch("pace.provider.build_opener") as opener:
                        with self.assertRaises(RuntimeError):
                            provider.call([], "calendar_step", "fixture", {})
                        opener.assert_not_called()
            provider.set(provider="custom", baseUrl="https://example.com/v1",
                         model="model", apiKey="fixture-custom-key", protocol="responses")
            with self.assertRaises(ValueError):
                provider.set(provider="custom", baseUrl="http://example.com/v1",
                             model="model", apiKey="", protocol="responses")
            # Neither the secret nor origin changes on invalid configuration.
            self.assertEqual(provider.get()["baseUrl"], "https://example.com/v1")

    @unittest.skipUnless(os.name == "nt", "Windows DPAPI")
    def test_windows_credential_round_trip(self):
        raw = "中文密钥-test".encode()
        ciphertext = _dpapi(raw)
        self.assertNotEqual(ciphertext, raw)
        self.assertEqual(_dpapi(ciphertext, decrypt=True), raw)

    def test_json_line_stdio_and_exit(self):
        requests = [
            {"op": "assistant_preview", "body": {"text": "记住 早餐=面包", "group": "", "events": [], "previous": None, "range": None}},
            {"op": "assistant_state", "body": {}},
            {"op": "unknown", "body": {}},
        ]
        process = subprocess.run([sys.executable, "-m", "pace.embedded", "--folder", self.folder.name],
                                 input="\n".join(json.dumps(r, ensure_ascii=False) for r in requests) + "\n",
                                 capture_output=True, encoding="utf-8", timeout=20)
        self.assertEqual(process.returncode, 0, process.stderr)
        replies = [json.loads(line) for line in process.stdout.splitlines()]
        self.assertEqual(len(replies), 3)
        self.assertEqual(replies[1]["memories"], [{"key": "早餐", "value": "面包"}])
        self.assertIn("error", replies[2])

    def test_invalid_provider_configuration_does_not_replace_existing(self):
        with self.assertRaises(ValueError):
            self.app.dispatch("provider_set", {"provider": "invalid", "baseUrl": "", "model": "", "apiKey": ""})
        with self.assertRaises(ValueError):
            self.app.dispatch("provider_get", {"ignored": True})

    def test_local_openai_compatible_endpoint_and_tool_result(self):
        provider = Provider(self.folder.name)
        with patch("pace.codex_provider.status", return_value="missing"):
            provider.set(provider="custom", baseUrl="http://127.0.0.1:8888/v1", model="model", apiKey="")

        class Result:
            def __enter__(self):
                return io.BytesIO(json.dumps({"choices": [{"message": {"tool_calls": [{
                    "id": "abc", "function": {"name": "list_items",
                                               "arguments": "{\"first\":\"2027-01-01\"}"}}]}}]}).encode())
            def __exit__(self, *_):
                return False

        class Opener:
            def open(self, request, timeout):
                self.url = request.full_url
                self.header = request.get_header("Authorization")
                self.body = json.loads(request.data)
                return Result()

        opener = Opener()
        messages = [{"role": "user", "content": "安排日程"}]
        with patch("pace.provider.build_opener", return_value=opener):
            call_id, args = provider.call(messages, "list_items", "查询", {"first": {"type": "string"}})
        self.assertEqual((call_id, args), ("abc", {"first": "2027-01-01"}))
        self.assertEqual(opener.url, "http://127.0.0.1:8888/v1/chat/completions")
        self.assertIsNone(opener.header)
        self.assertEqual(opener.body["model"], "model")
        self.assertEqual(messages[-1]["tool_calls"][0]["id"], "abc")

    def test_model_json_query_is_processed_as_tool_call(self):
        messages = []
        props = {"first": {"type": "string"}, "last": {"type": "string"}}
        call_id, args = parse_model_message(messages, {"content":
            '```json\n{"query":{"first":"2027-01-01","last":"2027-01-02"}}\n```'},
            "list_items", props, True)
        self.assertEqual(args, {"first": "2027-01-01", "last": "2027-01-02"})
        self.assertEqual(messages[0]["tool_calls"][0]["id"], call_id)
        self.assertEqual(parse_model_message([], {"content": '{"notes":"请问几点？","changes":[]}'},
                                             "list_items", props, True), (None, "请问几点？"))
        with self.assertRaises(ValueError):
            parse_model_message([], {"content": '{"notes":"已创建","changes":[{}]}'},
                                "list_items", props, True)


if __name__ == "__main__":
    unittest.main()
