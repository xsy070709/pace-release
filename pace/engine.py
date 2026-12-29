"""核对与冲突检测。提取器不接触日历，也不选择要修改的 UID。"""

from __future__ import annotations
from collections import defaultdict
from datetime import timedelta
from hashlib import sha256
from itertools import combinations
from pace.extract import Fact, as_dt, key, utc, extract

EDIT = {"move", "add"}
LABEL = {
    "add": "补记",
    "move": "改期",
    "same": "已记",
    "ignore": "不相关",
    "review": "待核实",
    "duplicate": "重复",
}


def describe(e):
    if not e:
        return ""
    if e["all_day"]:
        return e["start"] + " 全天"
    start, end = as_dt(e["start"]), as_dt(e["end"])
    value = start.strftime("%m/%d %H:%M")
    if end > start:
        value += "–" + end.strftime("%H:%M" if start.date() == end.date() else "%m/%d %H:%M")
    return value


def conflicts(events):
    """只分析有明确起止的占用时段。截止点、全天标记均不占用小时。"""
    timed = [e for e in events if not e["all_day"] and e["end"] != e["start"]]
    result = []
    for a, b in combinations(timed, 2):
        left = max(as_dt(a["start"]), as_dt(b["start"]))
        right = min(as_dt(a["end"]), as_dt(b["end"]))
        if left < right:
            result.append(
                {
                    "titles": [a["title"], b["title"]],
                    "uids": [a["uid"], b["uid"]],
                    "start": utc(left),
                    "end": utc(right),
                    "minutes": int((right - left).total_seconds() / 60),
                }
            )
    return result


def conflict_text(c):
    s = describe(dict(c, all_day=False))
    return f"{s}   {' / '.join(c['titles'])}   重叠 {c['minutes']} 分钟"


def match(f, events):
    def row(kind, why, before=None, after=None):
        return {
            "kind": kind,
            "title": (after or before or {}).get("title", f.title or "未确定事项"),
            "source": f.source,
            "reason": why,
            "before": before,
            "after": after,
        }

    if f.action in {"review", "ignore"}:
        return row(f.action, f.reason)
    candidates = [e for e in events if key(e["title"]) == key(f.title)]
    if f.action == "deadline" and not candidates:
        # 避免把“作业”和“作业截止”当成两件必然不同的事。
        stem = key(f.title).removesuffix("截止")
        if any(key(e["title"]) == stem for e in events):
            return row("review", "有相近的标题，请核对是否已经登记")
        uid = sha256((key(f.title) + "|" + f.start).encode()).hexdigest()[:24] + "@pace.local"
        if any(e["uid"] == uid for e in events):
            return row("review", "已有日程使用相同标识，请核对")
        return row(
            "add",
            "当前日历没有同名条目，截止时刻不计为占用时段",
            None,
            {"uid": uid, "title": f.title, "start": f.start, "end": f.start, "all_day": False},
        )
    if not candidates:
        return row("review", "未找到相同标题的原日程，不能直接把改期当新增")
    if len(candidates) > 1:
        if not f.old:
            return row("review", "存在多条同名记录，缺少唯一的原时间")
        old = [
            e
            for e in candidates
            if e["start"] == f.old and (not f.old_end or e["end"] == f.old_end)
        ]
        if len(old) != 1 or any(e["start"] == f.start for e in candidates if e not in old):
            return row("review", "原时段不能唯一定位，或目标时段已有同名记录")
        candidates = old
    e = candidates[0]
    if e["all_day"]:
        return row("review", "全天日程不能直接改成有起止时间的事件", e)
    if f.action == "deadline":
        if e["start"] == f.start and e["end"] == f.end:
            return row("same", "截止时间一致，保留原条目", e, e)
        return row("review", "同名记录的日期或类型不同，请核实是否为另一次提交", e)
    if f.action != "move":
        return row("review", "不支持此操作")
    if e["start"] == f.start and (not f.end or e["end"] == f.end):
        return row("same", "已经是通知中的时段，无需重复修改", e, e)
    if f.old and (e["start"] != f.old or f.old_end and e["end"] != f.old_end):
        return row("review", "原时间与日历不符，可能是过期通知", e)
    if not f.old:
        return row("review", "缺少变更前的时间，先核对原记录", e)
    duration = as_dt(e["end"]) - as_dt(e["start"])
    if duration <= timedelta():
        return row("review", "原记录只有一个时刻，无法确认活动时长", e)
    if not f.end and duration.total_seconds() % 60:
        return row("review", "原时长不是整分钟，请手工核对", e)
    proposed = f.end or utc(as_dt(f.start) + duration)
    why = (
        "标题、组别与原时段匹配"
        if f.end
        else f"原时段匹配，沿用原时长 {int(duration.total_seconds()/60)} 分钟"
    )
    return row("move", why, e, dict(e, start=f.start, end=proposed))


def project(events, rows, accepted=None):
    updated = {e["uid"]: e for e in events}
    for r in rows:
        if r["kind"] in EDIT and (accepted is None or r["id"] in accepted):
            e = r["after"]
            updated[e["uid"]] = e
    return sorted(updated.values(), key=lambda e: (e["start"], e["title"]))


def reconcile(events, facts):
    """不丢弃无法理解的子句。同一事项出现互相矛盾的指令时整项暂停。"""
    rows = []
    seen = defaultdict(set)
    for f in facts:
        if f.action in {"move", "deadline"}:
            seen[key(f.title)].add((f.action, f.start, f.end, f.old, f.old_end))
    used = set()
    for i, f in enumerate(facts):
        k = key(f.title)
        if f.action in {"move", "deadline"}:
            if len(seen[k]) > 1:
                f = Fact(f.source, title=f.title, reason="同一通知内有不同版本的时间，请先核实")
            elif k in used:
                rows.append(
                    dict(
                        id=i,
                        kind="duplicate",
                        title=f.title,
                        source=f.source,
                        reason="同一通知内已识别此事项",
                        before=None,
                        after=None,
                    )
                )
                continue
            used.add(k)
        row = match(f, events)
        rows.append(dict(row, id=i))
    projected = project(events, rows)
    return {
        "rows": rows,
        "conflicts": conflicts(projected),
        "result_count": len(projected),
        "editable": [r["id"] for r in rows if r["kind"] in EDIT],
    }


def preview(state, notice, role):
    facts = extract(notice, state["year"], role, state["name"])
    return reconcile(state["events"], facts)
