"""Shared Android / desktop cases for explicit event intervals, no live model."""
from datetime import datetime
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from pace.assistant import parse_model_message
from pace.extract import as_dt
from pace.local_assistant import LocalAssistant
from pace.memory_store import MemoryStore
from pace.personal import respond

FIXTURES = Path(__file__).resolve().parents[1] / "native/android/app/src/test/resources"
DATA = json.loads((FIXTURES / "notice_intervals.json").read_text(encoding="utf-8"))


class Clock(datetime):
    @classmethod
    def now(cls, tz=None):
        return as_dt(DATA["now"]).astimezone(tz)


def preview(text, changes, notes="请核对安排。", *, first="2026-12-20"):
    event = dict(DATA["original"], uid="original", all_day=False, type="event",
                 loc="", priority=3, reminder_minutes=15)
    agent = LocalAssistant(dict(events=[event]))
    calls = [("q", dict(first=first, last="2027-01-10")),
             ("p", dict(changes=[c.copy() for c in changes], notes=notes))]
    with patch("pace.assistant.datetime", Clock), patch("pace.assistant.call", side_effect=calls):
        return agent.preview(text)


class NoticeIntervals(unittest.TestCase):
    def assertWriteStatus(self, result, count):
        status = result["calendar_write"]
        self.assertEqual(status["state"], "not_written")
        self.assertEqual(status["editable_count"], count)
        self.assertEqual(count, len(result["editable"]))
        self.assertEqual(result["notes"].splitlines()[0], status["message"])
        self.assertIn("未写入", status["message"])

    def test_shared_intervals(self):
        def local(value):
            return as_dt(value).strftime("%Y-%m-%d %H:%M")

        for name, action, text, start, end, allow in DATA["cases"]:
            with self.subTest(name=name):
                change = dict(action=action, source=text, start=local(start), end=local(end))
                if action == "add":
                    change.update(title="彩排", type="event")
                else:
                    change["ref"] = 0
                result = preview(text, [change])
                self.assertEqual(result["editable"], [0] if allow else [])
                if allow:
                    after = result["rows"][0]["after"]
                    self.assertEqual((after["start"], after["end"]), (start, end))
                else:
                    self.assertEqual(result["rows"], [])
                    self.assertNotIn("ticket", result)
                    self.assertIn("暂缓", result["notes"])

    def test_named_agenda_rows_are_checked_independently(self):
        a, b = "12月23日 19:00-20:00 答辩", "12月24日19：00-20：00彩排"
        first = dict(action="add", type="event", title="答辩", source="彩排",
                     start="2026-12-23 19:00", end="2026-12-23 20:00")
        second = dict(first, title="彩排", source="答辩",
                      start="2026-12-24 19:00", end="2026-12-24 20:00")
        for text in (a + "。" + b, b + "\n" + a):
            for changes in ([first, second], [second, first]):
                with self.subTest(text=text, title=changes[0]["title"]):
                    result = preview(text, changes)
                    self.assertWriteStatus(result, 2)
                    self.assertEqual([r["after"]["title"] for r in result["rows"]],
                                     [c["title"] for c in changes])
                    self.assertEqual([r["source"] for r in result["rows"]],
                                     [a if c["title"] == "答辩" else b for c in changes])
            for wrong in (dict(first, end="2026-12-23 20:15"),
                          dict(first, start=second["start"], end=second["end"])):
                result = preview(text, [wrong, second])
                self.assertWriteStatus(result, 1)
                self.assertEqual(result["rows"][0]["after"]["title"], "彩排")

        for tail in ("答辩", "答辩第二场", "", "备选", "待定", "收尾", "或者", "彩排",
                     "只安排一场", "已作废", "不安排", "通知", "B组讲座"):
            with self.subTest(tail=tail):
                text = a + "。12月24日19:00-20:00" + tail
                self.assertEqual(preview(text, [dict(first, source="答辩")])["rows"], [])
                if tail and tail != "彩排":
                    self.assertEqual(preview(text, [first, dict(second, title=tail)])["rows"], [])

        self.assertEqual(preview(f"{a}？{b}？", [first, second])["rows"], [])
        for label in ("设备调试", "实验准备", "选修课"):
            result = preview(f"{a}。{b.replace('彩排', label)}", [first, dict(second, title=label)])
            self.assertWriteStatus(result, 2)
        for qualifier in ("两场二选一", "以上均为备选", "20:30离场", "两条通知均已作废"):
            for text in (f"{a}。{b}。{qualifier}", f"{qualifier}。{a}。{b}"):
                with self.subTest(text=text):
                    self.assertEqual(preview(text, [first, second])["rows"], [])
        for status in ("时间待定", "暂定", "撤回上一条", "取消上一条"):
            text = f"{a}。{b}。{status}。"
            result = preview(text, [dict(second, source=text), dict(first, source=text)])
            self.assertEqual([r["after"]["title"] for r in result["rows"]], ["答辩"])
            self.assertEqual([r["source"] for r in preview(text, [first])["rows"]], [a])
            self.assertEqual(preview(text, [second])["rows"], [])
            self.assertEqual(preview(text, [first, first.copy()])["rows"], [])

    def assertAgendaChoices(self, result, quotes):
        self.assertEqual([r["source"] for r in result["rows"]], quotes)
        if quotes:
            self.assertWriteStatus(result, len(quotes))
        else:
            self.assertEqual(result["editable"], [])
            self.assertNotIn("ticket", result)
            self.assertEqual(result["calendar_write"]["state"], "not_written")
            self.assertEqual(result["calendar_write"]["editable_count"], 0)
            self.assertIn("未写入", result["calendar_write"]["message"])
            self.assertIn("暂缓", result["notes"])

    def test_agenda_tasks_need_their_own_deadline(self):
        a = "12月29日19:00-20:00答辩"
        b = "12月30日19:00-20:00彩排"
        for name, tail, title, utc, allow in DATA["agendaTasks"]:
            with self.subTest(name=name):
                stamp = as_dt(utc).strftime("%Y-%m-%d %H:%M")
                task = dict(action="add", type="task", title=title, source=a, start=stamp, end=stamp)
                result = preview(f"{a}。{b}。{tail}", [task], first="2026-12-01")
                self.assertAgendaChoices(result, [tail] if allow else [])

    def test_task_cannot_bypass_an_agenda_choice_or_replace_a_missing_event(self):
        a = "12月29日19:00-20:00答辩"
        b = "12月30日19:00-20:00彩排"
        due = "12月28日21:00前提交报告"
        first = dict(action="add", type="event", title="答辩", source=b,
                     start="2026-12-29 19:00", end="2026-12-29 20:00")
        second = dict(first, title="彩排", start="2026-12-30 19:00", end="2026-12-30 20:00")
        wrong = dict(second, type="task", end=second["start"])
        report = dict(wrong, title="报告", start="2026-12-28 21:00", end="2026-12-28 21:00")
        materials = dict(report, title="答辩材料")
        line = due.replace("报告", "答辩材料")
        for mark in ("?", "？"):
            self.assertAgendaChoices(preview(f"{a}。{b}{mark}", [wrong]), [])
        for tail, changes, quotes in [
            ("", [first, wrong], []),
            ("", [first, wrong, second], [a, b]),
            (due, [first, report, second], [a, due, b]),
            (due, [second, report, first, dict(report, title="提交报告")], [b, a]),
            (due, [report, report.copy()], []),
            (due, [dict(report, completed=True)], []),
            ("两场二选一。" + due, [first, wrong, report], [due]),
            ("撤回上一条。" + due, [wrong, report, first], [due, a]),
            ("时间待定。" + line, [first, second, materials], [a, line]),
            ("撤回上一条。" + line, [materials, second, first], [line, a]),
        ]:
            for order in (1, -1):
                result = preview(f"{a}。{b}。{tail}", changes[::order])
                self.assertAgendaChoices(result, quotes[::order])

    def test_agenda_with_three_rows_needs_matching_proposals(self):
        names = ["答辩", "彩排", "组会"]
        lines = [f"12月{d}日19:00-20:00{t}" for d, t in enumerate(names, 23)]
        plan = [dict(action="add", type="event", title=t, source=lines[0],
                     start=f"2026-12-{d} 19:00", end=f"2026-12-{d} 20:00")
                for d, t in enumerate(names + ["大会"], 23)]
        for size in (2, 4):
            self.assertEqual(preview("。".join(lines), plan[:size])["rows"], [])
        text = "。".join([lines[0], lines[1], "撤回上一条", lines[2]])
        result = preview(text, plan[:3][::-1])
        self.assertEqual([r["source"] for r in result["rows"]], [lines[2], lines[0]])
        self.assertWriteStatus(result, 2)
        self.assertEqual([r["source"] for r in preview(text, [plan[2], plan[0]])["rows"]],
                         [lines[2], lines[0]])
        self.assertEqual(preview(text, plan[:1])["rows"], [])

    def test_group_meeting_minutes_are_not_a_team_number(self):
        a = "12月23日19:00-20:30组会"
        b = "12月24日19:00-20:00彩排"
        meeting = dict(action="add", type="event", title="组会", source=a,
                       start="2026-12-23 19:00", end="2026-12-23 20:30")
        rehearsal = dict(meeting, title="彩排", source=b,
                         start="2026-12-24 19:00", end="2026-12-24 20:00")
        self.assertWriteStatus(preview(a + "；" + b, [meeting, rehearsal]), 2)
        other = a.replace("组会", "第2组组会")
        self.assertEqual(preview("我是第1组。" + other, [dict(meeting, source=other)])["rows"], [])

    def test_mixed_notice_preserves_independent_task_in_either_order(self):
        moves = ("答辩改到12月23日19:00–19:30", "答辩改到12月23日19:00，持续30分钟",
                 "答辩改到12月23日19:00，19:30结束", "答辩改到12月23日19:00，答辩历时30分钟",
                 "答辩改到12月23日19:00，12月24日20:00结束")
        due = "12月22日21:00前提交报告"
        wrong = dict(action="move", ref=0, start="2026-12-23 19:00",
                     end="2026-12-23 20:00", source="答辩")
        task = dict(action="add", type="task", title="报告", start="2026-12-22 21:00",
                    end="2026-12-22 21:00", source=due)
        notices = [text for move in moves for text in (move + "。" + due, due + "。" + move)]
        for text in notices:
            for changes in ([wrong, task], [task, wrong]):
                with self.subTest(text=text, first=changes[0]["action"]):
                    result = preview(text, changes, "已经保存")
                    self.assertEqual(result["editable"], [0])
                    self.assertEqual([row["after"]["title"] for row in result["rows"]], ["报告"])
                    self.assertNotIn("已经保存", result["notes"])

    def test_preview_receipts_and_read_only_notes(self):
        text = "答辩改到12月23日19:00–19:30"
        move = dict(action="move", ref=0, start="2026-12-23 19:00",
                    end="2026-12-23 19:30", source=text)
        for changes in ([], [move]):
            for claim in ("已经保存", "已为你成功保存。", "答辩已安排好", "已 帮 您 写 入", *DATA["claims"]):
                with self.subTest(claim=claim, candidates=bool(changes)):
                    result = preview(text, changes, claim)
                    self.assertNotIn(claim, result["notes"])
                    self.assertIn("未写入", result["notes"])
        for note in ("已保存的日程中有一条答辩。", *DATA["readOnly"]):
            for query in ("查一下答辩", "查询已保存的日程"):
                self.assertEqual(preview(query, [], note)["notes"], note)

    def test_local_status_is_independent_of_model_wording(self):
        text = "答辩改到12月23日19:00，结束于20:00。"
        move = dict(action="move", ref=0, start="2026-12-23 19:00",
                    end="2026-12-23 20:00", source="答辩")
        for changes in ([], [move]):
            result = preview(text, changes, "搞定啦。")
            self.assertEqual(result["editable"], [0] if changes else [])
            self.assertIn("未写入", result["notes"].splitlines()[0])
            self.assertNotIn("搞定", result["notes"])
            self.assertWriteStatus(result, len(changes))
        with TemporaryDirectory() as tmp, patch("pace.assistant.call", return_value=(None, "搞定啦。")):
            path = Path(tmp) / "assistant.sqlite3"
            result = respond(MemoryStore(path), dict(text=text, group="", events=[]))
            self.assertIn("未写入", result["notes"].splitlines()[0])
            self.assertEqual(MemoryStore(path).history("默认")[-1]["assistant"], result["notes"])

    def test_no_tool_write_status_survives_json_and_history_reopen(self):
        request = "答辩改到12月23日19:00，20:00散会。"
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "assistant.sqlite3"
            for note, keep in DATA["writeReplies"]:
                forged = dict(notes=note, changes=[], calendar_write=dict(state="written", editable_count=7))
                for raw in (note, json.dumps(forged, ensure_ascii=False)):
                    direct = parse_model_message([], dict(content=raw), "list_items",
                                                 dict(first={}, last={}), True)
                    with self.subTest(note=note, raw=raw), patch("pace.assistant.call", return_value=direct):
                        result = respond(MemoryStore(path), dict(text=request, group="", events=[]))
                        self.assertWriteStatus(result, 0)
                        self.assertEqual(result["rows"], [])
                        if keep:
                            self.assertEqual(result["notes"].splitlines()[1:], ["助手说明：" + keep])
                        else:
                            self.assertNotIn(note, result["notes"])
                        self.assertEqual(MemoryStore(path).history("默认")[-1]["assistant"], result["notes"])

    def test_request_and_result_are_independent_of_model_wording(self):
        unknown = "一切妥当，想再看一下吗？"
        query = "查到两条已创建的任务。"
        for text in DATA["writeRequests"]:
            with self.subTest(text=text):
                result = preview(text, [], unknown)
                self.assertWriteStatus(result, 0)
                self.assertNotIn(unknown, result["notes"])
        for text in DATA["readRequests"]:
            with self.subTest(text=text):
                self.assertEqual(preview(text, [], query)["notes"], query)

    def test_duplicate_is_not_a_confirmable_change(self):
        text = "添加答辩，12月24日19:00–19:30。"
        add = dict(action="add", type="event", title="答辩", source=text,
                   start="2026-12-24 19:00", end="2026-12-24 19:30")
        result = preview(text, [add], "已同步到你的日历。")
        self.assertEqual([r["kind"] for r in result["rows"]], ["same"])
        self.assertWriteStatus(result, 0)
        self.assertIn("无需再次写入", result["notes"])
        self.assertNotIn("请逐项核对后确认", result["notes"])

    def test_accepted_or_held_previews_use_the_final_editable_count(self):
        text = "答辩改到12月23日19:00，20:00散会。"
        for note, keep in DATA["writeReplies"]:
            for end, count in (("20:00", 1), ("20:30", 0)):
                move = dict(action="move", ref=0, source="答辩", start="2026-12-23 19:00",
                            end="2026-12-23 " + end)
                with self.subTest(note=note, count=count):
                    result = preview(text, [move], note)
                    self.assertWriteStatus(result, count)
                    if count and keep:
                        self.assertEqual(result["notes"].splitlines()[1:], ["助手说明：" + keep])
                    elif not keep:
                        self.assertNotIn(note, result["notes"])

    def test_source_cannot_choose_a_different_end_date(self):
        for field in ("12月24日20:00结束", "答辩结束于12月24日20:00"):
            text = "答辩改到12月23日19:00，" + field + "。"
            for source in (text, field, "答辩", "不存在"):
                for day in ("23", "24", "25"):
                    with self.subTest(field=field, source=source, day=day):
                        move = dict(action="move", ref=0, start="2026-12-23 19:00",
                                    end=f"2026-12-{day} 20:00", source=source)
                        self.assertEqual(preview(text, [move])["editable"], [0] if day == "24" else [])

    def test_model_excerpt_cannot_detach_finish_or_duration(self):
        for field in ("20:00结束", "持续30分钟", "结束于20:00", "历时30分钟", "答辩20:00结束",
                      "到20:00为止", "20:00准时结束", "20:00散会", "20:00收尾"):
            text = "答辩改到12月23日19:00，" + field + "。"
            for excerpt in ("答辩", field, "不存在的引文"):
                with self.subTest(field=field, excerpt=excerpt):
                    move = dict(action="move", ref=0, start="2026-12-23 19:00",
                                end="2026-12-23 20:30", source=excerpt)
                    self.assertEqual(preview(text, [move])["rows"], [])

    def test_partial_move_cannot_change_only_the_end_or_hide_the_target_date(self):
        text = "答辩改到12月23日19:00，持续30分钟。"
        for change in (dict(end="2026-12-24 21:15", source="答辩"),
                       dict(start="2026-12-22 19:00", end="2026-12-22 19:30", source="持续30分钟")):
            result = preview(text, [dict(change, action="move", ref=0)])
            self.assertEqual(result["rows"], [])
            self.assertIn("暂缓", result["notes"])

    def test_status_after_a_duration_still_applies_to_the_original_subject(self):
        for status in ("时间待定", "请撤销上一条"):
            text = "答辩改到12月23日19:00，持续30分钟。" + status
            move = dict(action="move", ref=0, start="2026-12-23 19:00",
                        end="2026-12-23 19:30", source="答辩")
            self.assertEqual(preview(text, [move])["rows"], [])

    def test_location_only_edit_is_not_a_reschedule(self):
        move = dict(action="move", ref=0, loc="一楼", source="答辩")
        self.assertEqual(preview("答辩地点改到一楼。", [move])["rows"][0]["after"]["loc"], "一楼")
        text = "答辩改到12月23日19:00，持续30分钟。地点改到一楼。"
        self.assertEqual(preview(text, [move])["rows"], [])

    def test_shared_title_does_not_mix_event_and_submission_times(self):
        event = "答辩改到12月23日19:00，持续30分钟"
        due = "12月22日21:00前提交答辩PPT"
        move = dict(action="move", ref=0, start="2026-12-23 19:00",
                    end="2026-12-23 19:30", source="答辩")
        task = dict(action="add", type="task", title="答辩PPT", start="2026-12-22 21:00",
                    end="2026-12-22 21:00", source=due)
        for text in (event + "。" + due, due + "。" + event):
            result = preview(text, [move, task])
            self.assertEqual([row["after"]["title"] for row in result["rows"]], ["答辩", "答辩PPT"])

    def test_no_tool_reply_does_not_store_a_false_receipt(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "assistant.sqlite3"
            reads = ["查到已保存的日程。", *DATA["readOnly"]]
            for claim in ("已为您保存。", "答辩已经改期。", *DATA["claims"], *reads):
                with self.subTest(reply=claim), patch("pace.assistant.call", return_value=(None, claim)):
                    result = respond(MemoryStore(path), dict(text="查询答辩", group="", events=[]))
                    self.assertEqual(result["rows"], [])
                    if claim in reads:
                        self.assertEqual(result["notes"], claim)
                    else:
                        self.assertIn("未写入", result["notes"])
                    self.assertEqual(MemoryStore(path).history("默认")[-1]["assistant"], result["notes"])
