import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from pace.memory_store import MemoryStore
from pace.personal import respond


class PersonalTest(unittest.TestCase):
    def test_calendar_query_and_unauthorized_delete_review(self):
        events = [dict(uid=f"e{i}", title="课程甲", type="event", all_day=False,
                       start=f"2027-03-0{i}T01:00:00Z", end=f"2027-03-0{i}T02:00:00Z")
                  for i in (1, 2)]
        payload = dict(text="这周取消课程甲", group="", events=events)
        self.model.side_effect = [
            ("q", dict(first="2027-03-01", last="2027-03-07")),
            ("p", dict(notes="已删除", changes=[dict(action="delete", ref=0, source="课程甲")]))]
        result = respond(self.store, payload)
        self.assertEqual(result["rows"], [])
        self.assertEqual(result["editable"], [])
        self.assertTrue(result["calendar_review"])
        self.assertEqual(result["calendar_query"], dict(uids=["e1", "e2"],
                         first="2027-03-01", last="2027-03-07"))
        self.assertNotIn("已删除", result["notes"])

    def test_calendar_metadata_only_after_actual_query(self):
        payload = dict(text="未来两周", group="", events=[])
        self.model.side_effect = [("q", dict(first="2027-03-01", last="2027-03-14")),
                                  (None, "没有安排")]
        result = respond(self.store, payload)
        self.assertEqual(result["calendar_query"], dict(uids=[], first="2027-03-01", last="2027-03-14"))
        self.model.side_effect = [(None, "普通回复")]
        self.assertNotIn("calendar_query", respond(self.store, payload))

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "user.sqlite3"
        self.store = MemoryStore(self.path)
        model = patch("pace.assistant.call")
        self.model = model.start()
        self.addCleanup(model.stop)
        self.model.return_value = None, "可以，先拆解任务。"

    def ask(self, text, group=""):
        return respond(self.store, dict(text=text, group=group, events=[],
                                       previous="过期通知", range={"first": "过期日期"}))

    def test_resume_and_switch(self):
        self.ask("我在第2组")
        self.ask("记住 课程=工程力学")
        self.ask("项目要做机械臂")
        self.ask("分为三步")
        self.store = MemoryStore(self.path)
        self.ask("第二步怎么做")
        messages = self.model.call_args.args[0]
        self.assertEqual([m["role"] for m in messages], ["system","user","assistant","user","assistant","user"])
        self.assertEqual(messages[1]["content"], "项目要做机械臂")
        self.assertEqual(messages[2]["content"], "可以，先拆解任务。")
        self.assertNotIn("过期通知", str(messages))
        self.ask("新对话 学习")
        self.ask("课程如何复习")
        messages = self.model.call_args.args[0]
        self.assertEqual(len(messages), 2)
        context = json.loads(messages[-1]["content"])
        self.assertEqual(context["personal_memory"]["课程"], "工程力学")
        self.assertEqual(context["group"], "第2组")
        self.assertIn("机械臂", self.ask("回顾 机械臂")["notes"])
        self.ask("切换对话 默认")
        self.ask("再说一遍", "第3组")
        messages = self.model.call_args.args[0]
        self.assertIn("机械臂", str(messages))
        self.assertEqual(json.loads(messages[-1]["content"])["group"], "第3组")

    def test_memory_controls_offline(self):
        self.ask("以后叫我小王")
        self.ask("请记住我的办公地点是东楼")
        self.ask("记住 办公地点=西楼")
        self.ask("记住 API_KEY=not-a-real-key")
        self.assertEqual(self.store.facts(), {"昵称":"小王","办公地点":"西楼"})
        self.ask("忘记 办公地点")
        self.assertNotIn("西楼", self.ask("查看记忆")["notes"])
        self.ask("清空全部记忆")
        self.assertTrue(self.store.facts())
        self.ask("确认清空全部记忆")
        self.assertFalse(self.store.facts())
        self.model.assert_not_called()

    def test_draft_in_followup_is_not_a_receipt(self):
        self.model.side_effect = [
            ("query", dict(first="2027-01-01", last="2027-01-01")),
            ("plan", dict(notes="", changes=[dict(action="add", title="联调",
             start="2027-01-01 10:00", end="2027-01-01 11:00", source="联调")])),
            (None,"请问要改成几点？")]
        result = self.ask("1月1日上午十点联调一小时")
        self.assertEqual(result["editable"], [0])
        self.ask("那个改一下")
        answer = self.model.call_args.args[0][2]["content"]
        self.assertIn("待确认", answer)
        self.assertIn("联调", answer)
        self.assertFalse(self.store.facts())

    def test_echoed_draft_cannot_substitute_for_tool_call(self):
        self.model.return_value = None, '待确认的预览，未核实写入：[{"uid":"t1"}]'
        answer = self.ask("清空地点和说明")
        self.assertEqual(answer["editable"], [])
        self.assertIn("日历未变更", answer["notes"])
        self.assertNotIn("t1", answer["notes"])

    def test_profile_isolation_and_errors(self):
        self.ask("我叫小林")
        other = MemoryStore(self.path.with_name("someone-else.sqlite3"))
        self.assertFalse(other.facts())
        self.model.side_effect = RuntimeError("offline")
        with self.assertRaises(RuntimeError):
            self.ask("整理材料")
        self.assertEqual(self.store.history("默认"), [])
