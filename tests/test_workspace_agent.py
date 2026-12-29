import json
import tempfile
import unittest
from unittest.mock import patch

from pace.embedded import Embedded
from pace.workspace_agent import PARAMETERS


class WorkspaceAgentTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name
        self.app = Embedded(self.folder)
        self.memory = self.app.memory

    def header(self):
        state = self.app.dispatch("assistant_state", {})
        self.assertEqual(state["workspaceTools"], 1)
        return dict(thread=state["current"], version=state["workspaceVersion"])

    def proposal(self, **extra):
        return self.app.dispatch("workspace_proposal", {**self.header(), "today": "2026-12-25",
                                                       "text": "列出我的笔记", **extra})

    def save(self, **extra):
        return self.app.dispatch("workspace_receipt", {**self.header(), "entity": "note",
                                                      "action": "create", "ids": [17], **extra})

    def test_tool_has_no_workspace_history_facts_or_attachment_contents(self):
        self.memory.append("默认", "无关历史", "无关的附件路径")
        self.memory.remember("宠物名", "不会外发")
        self.save()
        args = {**dict.fromkeys(PARAMETERS, ""), "action": "list", "entity": "note"}
        before = self.memory.history("默认")
        with patch.object(self.app.provider, "call", return_value=("id", args)) as call:
            result = self.proposal()
        self.assertEqual(result["proposal"], args)
        self.assertEqual(self.memory.history("默认"), before)
        messages, name, _, properties = call.call_args.args
        self.assertEqual(name, "preview_workspace")
        self.assertEqual(set(properties), set(args))
        self.assertEqual(json.loads(messages[1]["content"]), dict(today="2026-12-25", request="列出我的笔记",
                         recent=[dict(entity="note", action="create", ids=[17])]))
        self.assertNotIn("无关", str(messages))
        self.assertNotIn("不会外发", str(messages))

    def test_confirmed_content_free_receipt_persists_and_follows_clear_thread(self):
        head = self.header()
        with patch.object(self.app.provider, "call", side_effect=AssertionError("network")):
            r = self.save()
            with self.assertRaises(ValueError):
                self.save(**head)
        self.app = Embedded(self.folder)
        state = self.app.dispatch("assistant_state", {})
        self.assertEqual(state["workspaceVersion"], r["version"])
        self.assertEqual(state["messages"][-1]["text"], r["receipt"])
        self.assertIn("笔记 #17", r["receipt"])
        self.memory.select_thread("班级")
        self.assertEqual(self.memory.workspace_context("班级"), (0, []))
        with self.assertRaises(ValueError):
            self.save(**head)
        self.save(entity="countdown", ids=[12])
        self.memory.clear_thread("默认")
        self.memory.select_thread("默认")
        self.assertEqual(self.memory.workspace_context("默认"), (0, []))
        with self.memory._connect() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM workspace_receipts").fetchone()[0], 1)
        self.memory.clear()
        with self.memory._connect() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM workspace_receipts").fetchone()[0], 0)

    def test_only_the_latest_three_verified_receipts_can_inform_a_followup(self):
        for i in range(4):
            self.save(ids=[i+1])
        args = {**dict.fromkeys(PARAMETERS, ""), "action": "read", "entity": "note", "target": "#4"}
        with patch.object(self.app.provider, "call", return_value=("id", args)) as call:
            self.assertEqual(self.proposal()["previous"]["ids"], [4])
            self.assertEqual([r["ids"] for r in json.loads(call.call_args.args[0][1]["content"])["recent"]],
                             [[4], [3], [2]])
            self.save(action="delete", ids=[4])
            self.assertIsNone(self.proposal()["previous"])
            self.save(entity="task", action="link", ids=[5, 6])
            self.assertIsNone(self.proposal()["previous"])

    def test_ordinary_history_is_not_workspace_authority_and_does_not_transmit_receipts(self):
        self.save(ids=[7])
        self.assertEqual(self.memory.history("默认", include_workspace=False), [])
        self.memory.append("默认", "本机操作 · 笔记", "本机已保存 · 新建 · 笔记 #888")
        args = {**dict.fromkeys(PARAMETERS, ""), "action": "read", "entity": "note", "target": "#888"}
        with patch.object(self.app.provider, "call", return_value=("id", args)) as call:
            self.assertIsNone(self.proposal()["previous"])
            self.assertEqual(json.loads(call.call_args.args[0][1]["content"])["recent"], [])
        self.assertEqual(len(self.memory.history("默认")), 2)

    def test_structured_receipts_reject_bad_ids_extra_fields_and_unknown_actions(self):
        for extra in (dict(ids=[]), dict(ids=[True]), dict(ids=[1, 1]), dict(ids=[1, 2]),
                      dict(ids=[0]), dict(action="list"), dict(title="隐藏"), dict(entity="task"),
                      dict(entity="event"), dict(action="link"), dict(entity="project", action="append"),
                      dict(ids=list(range(1, 22)), action="delete"), dict(version=False)):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                self.save(**extra)
        self.assertEqual(self.memory.history("默认"), [])

    def test_invalid_request_rejected_before_contacting_model(self):
        for extra in [dict(text="配对码：不要发"), dict(text=""), dict(text="长"*4001),
                      dict(events=[]), dict(previous={}), dict(today="2027-02-29"), dict(today="20271201"),
                      dict(version=8), dict(thread="不存在")]:
            with self.subTest(extra=extra), patch.object(self.app.provider, "call",
                    side_effect=AssertionError("network")), self.assertRaises(ValueError):
                self.proposal(**extra)

    def test_tool_failure_or_changed_thread_cannot_create_a_receipt(self):
        args = {**dict.fromkeys(PARAMETERS, ""), "action": "list", "entity": "note"}
        for response in [(None, "已完成"), ("id", dict(args, entity="event")),
                         ("id", dict(args, action="save")), ("id", dict(args, target=None)),
                         ("id", dict(args, ticket="X")), ("id", dict(args, entity="task", action="delete"))]:
            with self.subTest(value=response), patch.object(self.app.provider, "call",
                    return_value=response), self.assertRaises(ValueError):
                self.proposal()

        def switch(*unused):
            self.memory.select_thread("新对话")
            return "id", args
        with patch.object(self.app.provider, "call", side_effect=switch), self.assertRaises(ValueError):
            self.proposal()
        self.assertEqual(self.memory.history("默认"), [])
        self.assertEqual(self.memory.history("新对话"), [])

    def test_reference_consumed_by_query_hold_cancel_or_failure_without_recording_content(self):
        for action in ("read", "search", "list", "clarify", "edit", "failure"):
            with self.subTest(action=action):
                self.save(ids=[1])
                original = self.memory.history("默认")
                current = {**dict.fromkeys(PARAMETERS, ""), "entity": "note", "action": action}
                if action in ("read", "search", "edit"):
                    current["target"] = "#2"
                stale = dict(current, action="append", target="#1", detail="复核")
                if action == "failure":
                    with patch.object(self.app.provider, "call", side_effect=RuntimeError("offline")), self.assertRaises(RuntimeError):
                        self.proposal()
                else:
                    with patch.object(self.app.provider, "call", return_value=("id", current)):
                        self.proposal(text="查看笔记 #2")
                # No new receipt was sent. Restarting the process must not revive an older target.
                self.app = Embedded(self.folder)
                with patch.object(self.app.provider, "call", return_value=("id", stale)) as call:
                    result = self.proposal(text="给刚才那条笔记追加：复核")
                    self.assertIsNone(result["previous"])
                    self.assertEqual(json.loads(call.call_args.args[0][1]["content"])["recent"], [])
                self.assertEqual(self.memory.history("默认"), original)

    def test_reference_is_thread_local_and_invalid_version_does_not_consume_it(self):
        self.save(ids=[1])
        self.memory.select_thread("乙")
        self.save(ids=[2])
        args = {**dict.fromkeys(PARAMETERS, ""), "entity": "note", "action": "read", "target": "#2"}
        with patch.object(self.app.provider, "call", return_value=("id", args)):
            with self.assertRaises(ValueError):
                self.proposal(version=0)
            self.assertEqual(self.proposal()["previous"]["ids"], [2])
            self.assertIsNone(self.proposal()["previous"])
            self.memory.select_thread("默认")
            self.assertEqual(self.proposal()["previous"]["ids"], [1])
            self.save(ids=[3])
            self.assertEqual(self.proposal()["previous"]["ids"], [3])
        self.memory.clear()
        with self.memory._connect() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM workspace_used").fetchone()[0], 0)
