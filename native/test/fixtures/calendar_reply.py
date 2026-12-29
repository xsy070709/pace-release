"""Offline model boundary for the Flutter subprocess test. No account or API key."""
from datetime import datetime
import json
from pathlib import Path
import sys
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from pace import embedded


class Clock(datetime):
    @classmethod
    def now(cls, tz=None):
        return cls(2026, 12, 20, 8, tzinfo=tz)


def offline(messages, operation, *args, **kwargs):
    text = next(json.loads(m["content"])["notice"] for m in reversed(messages) if m["role"] == "user")
    if text in ("把答辩放到12月23日19:00。", "查一下答辩，顺便把它放到明晚七点。"):
        return None, "行，给你记上了。"
    if text == "今天有什么安排？":
        return None, "请问要查看哪一组？"
    agenda = "12月23日19:00-20:00答辩。12月24日19:00-20:00彩排。"
    withdrawn = text == agenda + "撤回上一条。"
    if text != agenda and not withdrawn and text != "答辩安排在12月23日19:00-20:00。12月24日21:00前提交报告。":
        raise ValueError("仅允许测试输入")
    if operation == "list_items":
        return "q", dict(first="2026-12-23", last="2026-12-24")
    assert operation == "preview_changes"
    if withdrawn:
        # The model already omitted the withdrawn rehearsal.
        return "p", dict(notes="请核对安排。", changes=[
            dict(action="add", type="event", title="答辩", source="12月23日19:00-20:00答辩。",
                 start="2026-12-23 19:00", end="2026-12-23 20:00")])
    if text == agenda:
        # The names and timestamps must match the notice even if the model
        # swaps the two excerpts. Only the selected rehearsal should be saved.
        return "p", dict(notes="请核对安排。", changes=[
            dict(action="add", type="event", title="答辩", source="彩排",
                 start="2026-12-23 19:00", end="2026-12-23 20:00"),
            dict(action="add", type="event", title="彩排", source="答辩",
                 start="2026-12-24 19:00", end="2026-12-24 20:00")])
    changes = [dict(action="add", type="event", title="答辩", source="答辩安排在12月23日19:00-20:00",
                    start="2026-12-23 19:00", end="2026-12-23 20:00"),
               dict(action="add", type="task", title="报告", source="12月24日21:00前提交报告",
                    start="2026-12-24 21:00", end="2026-12-24 21:00")]
    return "p", dict(notes="请核对安排。", changes=changes)


if __name__ == "__main__":
    with patch("pace.assistant.call", offline), patch("pace.assistant.datetime", Clock), \
            patch("socket.socket.connect", side_effect=RuntimeError("禁止网络访问")):
        embedded.main()
