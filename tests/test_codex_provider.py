import json
import os
import subprocess
import unittest
from unittest.mock import patch

from pace import codex_provider as provider


class Result:
    def __init__(self, stdout="", stderr="", code=0):
        self.stdout, self.stderr, self.returncode = stdout, stderr, code


class CodexProviderTests(unittest.TestCase):
    @patch.object(provider, "_executable", return_value="codex")
    @patch.object(provider, "_environment", return_value={"CODEX_HOME": "isolated"})
    @patch("pace.codex_provider.subprocess.run")
    def test_status_distinguishes_authentication_without_logging_in(self, run, env, exe):
        for result, expected in [(Result(stderr="Logged in using ChatGPT"), "ready"),
                                 (Result(stderr="Logged in using an API key"), "api_key"),
                                 (Result(stderr="Not logged in", code=1), "login")]:
            run.return_value = result
            self.assertEqual(provider.status(), expected)
            self.assertEqual(run.call_args.args[0], ["codex", "login", "status"])
        run.side_effect = subprocess.TimeoutExpired("codex", 15)
        self.assertEqual(provider.status(), "missing")

    @patch.object(provider, "_executable", return_value="codex")
    @patch.object(provider, "_environment", return_value={"CODEX_HOME": "isolated"})
    @patch.object(provider, "status")
    @patch("pace.codex_provider.subprocess.Popen")
    def test_login_never_replaces_api_auth_and_starts_only_when_signed_out(self, popen, status, env, exe):
        status.return_value = "api_key"
        self.assertIn("API", provider.login())
        popen.assert_not_called()
        status.return_value = "login"
        self.assertIn("浏览器", provider.login())
        self.assertEqual(popen.call_args.args[0], ["codex", "login"])
        self.assertEqual(popen.call_args.kwargs["stdout"], subprocess.DEVNULL)

    @patch.object(provider, "_executable", return_value="codex")
    @patch.object(provider, "_environment", return_value={"CODEX_HOME": "isolated"})
    @patch.object(provider, "status", return_value="ready")
    @patch("pace.codex_provider.subprocess.run")
    def test_call_supplies_context_without_shell_and_translates_tool_call(self, run, status, env, exe):
        run.return_value = Result(json.dumps({"kind": "tool", "content": '{"first":"2027-01-01","last":"2027-01-02"}'}))
        messages = [{"role": "user", "content": "明天"}]
        cid, args = provider.call(messages, "list_items", "查询", {"first": {"type": "string"}, "last": {"type": "string"}})
        self.assertEqual(args["first"], "2027-01-01")
        self.assertEqual(messages[-1]["tool_calls"][0]["id"], cid)
        invocation = run.call_args.args[0]
        for flag in ("--ephemeral", "--ignore-user-config", "--ignore-rules", "--no-subagents", "shell_tool", 'forced_login_method="chatgpt"'):
            self.assertIn(flag, invocation)
        self.assertEqual(json.loads(run.call_args.kwargs["input"])["messages"][0]["content"], "明天")
        self.assertNotIn("shell", run.call_args.kwargs)

    @patch.object(provider, "_executable", return_value="codex")
    @patch.object(provider, "_environment", return_value={"CODEX_HOME": "isolated"})
    @patch.object(provider, "status", return_value="ready")
    @patch("pace.codex_provider.subprocess.run")
    def test_reply_and_invalid_output(self, run, status, env, exe):
        run.return_value = Result('{"kind":"reply","content":"你好"}')
        self.assertEqual(provider.call([], "query", "", {}, allow_reply=True), (None, "你好"))
        with self.assertRaises(ValueError):
            provider.call([], "query", "", {})
        run.return_value = Result('{"kind":"tool","content":"{}"}')
        with self.assertRaises(ValueError):
            provider.call([], "query", "", {"first": {"type":"string"}})
        run.return_value = Result("secret diagnostic", code=1)
        with self.assertRaisesRegex(RuntimeError, "Codex 请求失败"):
            provider.call([], "query", "", {})

    @patch.object(provider, "status", return_value="api_key")
    @patch("pace.codex_provider.subprocess.run")
    def test_call_refuses_api_authentication(self, run, status):
        with self.assertRaisesRegex(RuntimeError, "ChatGPT"):
            provider.call([], "query", "", {})
        run.assert_not_called()

    @patch.dict(os.environ, {"LOCALAPPDATA": "", "OPENAI_API_KEY": "secret", "CODEX_ACCESS_TOKEN": "secret"})
    @patch("pace.codex_provider.Path.mkdir")
    def test_environment_does_not_forward_api_credentials(self, mkdir):
        env = provider._environment()
        self.assertNotIn("OPENAI_API_KEY", env)
        self.assertNotIn("CODEX_ACCESS_TOKEN", env)
        self.assertTrue(env["CODEX_HOME"].replace("\\", "/").endswith("/PACE/codex"))


if __name__ == "__main__":
    unittest.main()
