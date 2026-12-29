"""Local calendar outcomes are separate from model prose and workspace tools."""
import json
import sqlite3
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from pace.embedded import Embedded


class CalendarReceiptTest(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = folder.name
        self.app = Embedded(self.path)

    def reopen(self):
        self.app = Embedded(self.path)
        messages = self.app.dispatch("assistant_state", {})["messages"]
        self.assertNotIn("calendar_turn", json.dumps(messages))
        return messages[-1]["calendar_write"]

    def preview(self, text):
        return self.app.dispatch("assistant_preview", dict(text=text, group="", events=[], previous=None, range=None))

    def draft(self):
        with patch("pace.local_assistant.LocalAssistant.preview", return_value=dict(
                rows=[dict(kind="add", after={"title": "答辩"}), dict(kind="add", after={"title": "报告"})],
                notes="请核对安排。", editable=[0, 1])):
            result = self.preview("把答辩和报告排到明天上午。")
        return result["calendar_turn"]

    def record(self, token, state, count=1, **extra):
        return self.app.dispatch("calendar_receipt",
                                 dict(thread="默认", turn=token, state=state, count=count, **extra))

    def test_no_tool_reopens_as_read_only_even_for_ambiguous_success(self):
        for text in ("把答辩放到12月23日19:00。", "查一下答辩，顺便把它放到明晚七点。", "今天有什么安排？"):
            with self.subTest(text=text), patch("pace.assistant.call", return_value=(None, "行，给你记上了。")):
                answer = self.preview(text)
                self.assertEqual(answer["rows"], [])
                self.assertEqual(self.reopen(), dict(state="not_written", editable_count=0, count=0))
                with self.assertRaises(ValueError):
                    self.record(answer["calendar_turn"], "saving")

    def test_two_phase_result_and_partial_selection(self):
        turn = self.draft()
        self.assertEqual(self.reopen(), dict(state="not_written", editable_count=2, count=0))
        for state, n in (("saved", 1), ("saving", 3), ("saving", 0), ("saving", True),
                         ("saving", 1.0), ("saving", -1), ("saving", 2**65)):
            with self.assertRaises(ValueError):
                self.record(turn, state, n)
        with self.assertRaises(ValueError):
            self.record(turn, "saving", notes="已保存")
        self.record(turn, "saving", 2)
        self.assertEqual(self.reopen()["state"], "saving")
        for state, n in (("saving", 2), ("saved", 1), ("unverified", 2)):
            with self.assertRaises(ValueError):
                self.record(turn, state, n)
        self.record(turn, "failed", 2)
        self.assertEqual(self.reopen()["state"], "failed")
        self.record(turn, "saving")
        self.record(turn, "saved")
        self.assertEqual(self.reopen(), dict(state="saved", editable_count=2, count=1))
        with self.assertRaises(ValueError):
            self.record(turn, "saving")
        with patch("pace.assistant.call", return_value=(None, "还需要什么？")) as model:
            self.preview("我想了解一下明天的安排。")
        sent = str(model.call_args.args[0])
        self.assertNotIn("calendar_write", sent)
        self.assertNotIn(turn, sent)
        self.assertNotIn("calendar_receipt", sent)

    def test_clear_stale_thread_wrong_scope_and_uncertain_result(self):
        old, turn = self.draft(), self.draft()
        with self.assertRaises(ValueError):
            self.record(old, "saving")
        self.preview("新对话 其他")
        with self.assertRaises(ValueError):
            self.record(turn, "saving")
        self.preview("切换对话 默认")
        self.record(turn, "saving")
        self.record(turn, "unknown")
        self.assertEqual(self.reopen()["state"], "unknown")
        with self.assertRaises(ValueError):
            self.record(turn, "saved")
        other = Embedded(self.path, "acct_" + "a" * 32)
        self.assertEqual(other.dispatch("assistant_state", {})["messages"], [])
        self.app = other
        with self.assertRaises(ValueError):
            self.record(turn, "saving")
        self.app = Embedded(self.path)
        self.preview("清空当前对话")
        with sqlite3.connect(self.app.db_path) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM calendar_receipts").fetchone()[0], 0)
        db.close()

    def test_migration_keeps_display_only_and_redaction_still_works(self):
        self.app.memory.remember("事项", "答辩")
        turn = self.draft()
        self.preview("忘记 事项")
        migrated = Embedded(self.path, "acct_" + "b" * 32)
        state = migrated.dispatch("assistant_migrate_legacy", {})
        self.assertNotIn("答辩", str(state))
        self.assertEqual(state["messages"][-1]["calendar_write"]["editable_count"], 2)
        self.app = migrated
        with self.assertRaises(ValueError):
            self.record(turn, "saving")
