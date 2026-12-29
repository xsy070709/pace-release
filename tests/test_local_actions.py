import json
from pathlib import Path
import unittest
from unittest.mock import patch

from pace.assistant import Assistant
from pace.extract import as_dt
from pace.local_assistant import LocalAssistant, preview


def plan(events, text, *changes):
    calls = [("q", dict(first="2027-03-01", last="2027-03-31")),
             ("p", dict(notes="", changes=[dict(c) for c in changes]))]
    with patch("pace.assistant.call", side_effect=calls):
        return preview(dict(text=text, group="", events=events))


def add(i, kind="task"):
    start = f"2027-03-0{i} 09:00"
    return dict(action="add", title=f"图纸{i}", type=kind, start=start,
                end=start if kind == "task" else f"2027-03-0{i} 10:00",
                loc="北楼", remark="带纸笔")


class Actions(unittest.TestCase):
    def test_shared_deletion_cases(self):
        path = Path(__file__).resolve().parents[1] / "native/android/app/src/test/resources/deletion_cases.json"
        fixture = json.loads(path.read_text(encoding="utf-8"))
        items = {k: dict(uid=k, title=t, type="event", start=fixture["start"],
                         end="2027-03-01T02:00:00Z", all_day=False)
                 for k, t in fixture["titles"].items()}
        assistant = LocalAssistant(dict(events=list(items.values())))
        for text, uid, allowed, *clock in fixture["cases"]:
            with self.subTest(text=text, uid=uid, clock=clock):
                with patch("pace.local_assistant.now_beijing", create=True,
                           return_value=as_dt(clock[0] if clock else fixture["now"])):
                    change = dict(action="delete", source="删除乙会议")
                    if allowed:
                        assistant.deletion(text, items[uid], change)
                        self.assertEqual(change, dict(action="delete", uid=uid, source=text))
                    else:
                        with self.assertRaises(ValueError):
                            assistant.deletion(text, items[uid], change)

    def test_delete_cannot_disambiguate_by_model_or_change_fields(self):
        a = plan([], "新增", add(1))["rows"][0]["after"]
        other = dict(a, uid="other", title="任务图纸1")
        for events, change in [
            ([a, other], {}), ([a, dict(a, title="图纸2")], {}),
            ([a], dict(remark="")), ([a], dict(title="图纸2")), ([a], dict(start=a["end"] + "0")),
        ]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                plan(events, "删除任务图纸1", dict(action="delete", ref=0, **change))

    def test_round_trip(self):
        for kind in ("task", "event"):
            with self.subTest(kind=kind):
                changes = [add(i, kind) for i in range(1, 4)]
                draft = plan([], "新增三项", *changes)
                self.assertEqual(draft["editable"], [0, 1, 2])
                items = [r["after"] for r in draft["rows"][:2]]
                self.assertEqual(plan(items, "再次新增", *changes)["editable"], [2])
                self.assertEqual((items[0]["loc"], items[0]["remark"]), ("北楼", "带纸笔"))
                move = dict(action="move", ref=0)
                edited = plan(items, "修改说明", dict(move, remark="带电脑"))["rows"][0]
                self.assertEqual(edited["after"], dict(items[0], remark="带电脑"))
                self.assertEqual(plan(items, "不变", move)["editable"], [])
                cleared = plan(items, "清空地点说明", dict(move, loc="", remark=""))["rows"][0]
                self.assertEqual(cleared["after"], dict(items[0], loc="", remark=""))
                mixed = plan(items, "删除图纸1，移动图纸2", dict(action="delete", ref=0),
                             dict(move, ref=1, loc="南楼"))
                self.assertEqual(mixed["editable"], [0, 1])
                deletion, other = mixed["rows"]
                self.assertEqual(deletion["kind"], "delete")
                self.assertEqual(deletion["before"], items[0])
                self.assertIsNone(deletion["after"])
                self.assertEqual(other["after"], dict(items[1], loc="南楼"))
                self.assertEqual(items[1]["loc"], "北楼")

    def test_reject_unsafe_requests(self):
        item = plan([], "新增", add(1))["rows"][0]["after"]
        duplicate = dict(item, uid="other", title=" 图 纸1 ", start="2027-04-02T01:00:00Z",
                         end="2027-04-02T01:00:00Z")
        delete = dict(action="delete", ref=0)
        for text in ("查询图纸1", "不删除图纸1", "不要移除图纸1", "删除它", "删除图纸1的说明",
                     "删除图纸2，保留图纸1"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                plan([item], text, delete)
        for items, changes in [
            ([], [delete]), ([item, duplicate], [delete]),
            ([item], [delete, delete]), ([item], [dict(delete, ref=-1)]),
            ([item], [dict(delete, uid=item["uid"])]), ([item], [dict(delete, type="event")]),
            ([item], [dict(action="move", ref=0, remark=None)]), ([item], [{}]),
        ]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                plan(items, "删除图纸1", *changes)
        with self.assertRaises(ValueError):
            Assistant(None).deletion("删除图纸1", item, delete)
