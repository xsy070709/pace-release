import json
import unittest
from unittest.mock import patch

from pace.assistant import parse_model_message
from pace.local_assistant import LocalAssistant


def event(uid, day, title="评图"):
    return dict(uid=uid, title=title, type="event", all_day=False,
                start=day+"T02:00:00Z", end=day+"T03:00:00Z",
                loc="", priority=3, reminder_minutes=15)


def tool(cid, first, last):
    return dict(id=cid, type="function", function=dict(name="list_items",
                arguments=json.dumps(dict(first=first, last=last))))


class ParallelReadTests(unittest.TestCase):
    def test_multiple_queries_return_scoped_results_and_share_references(self):
        events = [event("e1", "2027-03-30"), event("e2", "2027-04-01"),
                  event("e3", "2027-04-02", "下次汇报"), event("private", "2027-04-03")]
        messages = []
        def answer(history, name, description, properties, **kwargs):
            if name == "list_items":
                calls = [tool("march", "2027-03-30", "2027-04-01"),
                         tool("april", "2027-04-01", "2027-04-02")]
                return parse_model_message(history, {"tool_calls": calls}, name, properties, False)
            messages.extend(history)
            return "p", dict(changes=[dict(action="move", ref=1, start="2027-04-02 10:00",
                                            end="2027-04-02 11:00")], notes="")
        agent = LocalAssistant(dict(events=events))
        with patch("pace.assistant.call", side_effect=answer):
            plan = agent.preview("把4月1日的评图改到4月2日上午十点。")
        tools = [m for m in messages if m["role"] == "tool"]
        self.assertEqual([m["tool_call_id"] for m in tools], ["march", "april"])
        self.assertEqual([[e["ref"] for e in json.loads(m["content"])] for m in tools], [[0, 1], [1, 2]])
        self.assertEqual(plan["rows"][0]["before"]["uid"], "e2")
        self.assertEqual(agent.last_range, dict(first="2027-03-30", last="2027-04-02"))
        self.assertNotIn("private", json.dumps(tools))

    def test_invalid_parallel_calls_do_not_expose_data_or_enable_writes(self):
        a = tool("a", "2027-01-01", "2027-01-02")
        b = tool("b", "2027-03-30", "2027-04-01")
        for name, calls in [("list_items", [a, a]), ("list_items", [a, dict(b, function={"name": "other"})]),
                            ("preview_changes", [a, b])]:
            messages = []
            with self.assertRaises(ValueError):
                parse_model_message(messages, {"tool_calls": calls}, name, {"first": {}, "last": {}}, False)
            self.assertEqual(messages, [])
        agent = LocalAssistant(dict(events=[]))
        with patch.object(agent.tools, "list_items") as read, patch("pace.assistant.call", return_value=(
                ("a", "b"), [json.loads(x["function"]["arguments"]) for x in (a, b)])):
            with self.assertRaisesRegex(ValueError, "62"):
                agent.preview("查两个学期的安排")
            read.assert_not_called()

    def test_conflicting_read_revisions_and_too_many_results(self):
        agent = LocalAssistant(dict(events=[]))
        dates = [dict(first="2027-01-01", last="2027-01-02"), dict(first="2027-01-03", last="2027-01-04")]
        with patch.object(agent.tools, "list_items", side_effect=[
                dict(events=[], revision="1"), dict(events=[], revision="2")]):
            with self.assertRaisesRegex(ValueError, "变化"):
                agent._read_ranges([], ("a", "b"), dates)
        agent = LocalAssistant(dict(events=[event(str(i), "2027-01-01") for i in range(61)]))
        with self.assertRaisesRegex(ValueError, "过多"):
            agent._read_ranges([], "a", dates[0])
