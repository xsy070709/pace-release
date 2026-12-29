from datetime import datetime, timedelta
import re

from pace.agent_tools import AgentTools
from pace.assistant import Assistant, CHANGE, RULES, STRING
from pace.engine import conflicts
from pace.extract import TZ, as_dt


def now_beijing():
    return datetime.now(TZ)


def _norm(s):
    return "".join(s.split()).lower()


_VERB = r"(?:删除|删掉|移除|清除|delete)"
_PREFIX = re.compile(
    r"(?:(今天|明天|后天|昨天|(?:[0-9]{4}年)?[0-9]{1,2}月[0-9]{1,2}[日号]|"
    r"[0-9]{4}-[0-9]{1,2}-[0-9]{1,2})的?)?(任务|日程|活动|事项)?")
_OFFSET = {"今天": 0, "明天": 1, "后天": 2, "昨天": -1}


def _target_matches(target, event, today):
    name = _norm(event["title"])
    if not name:
        return False
    for left, right in ("“”", "「」", "『』", '""', "''", ("", "")):
        suffix = left + name + right
        if target.endswith(suffix):
            prefix = _PREFIX.fullmatch(target[:-len(suffix)])
            if prefix:
                break
    else:
        return False
    day, kind = prefix.groups()
    if kind in ("任务", "日程", "活动") and (kind == "任务") != (event.get("type") == "task"):
        return False
    if not day:
        return True
    when = as_dt(event["start"]).date()
    if day in _OFFSET:
        return when == today + timedelta(days=_OFFSET[day])
    parts = list(map(int, re.findall("[0-9]+", day)))
    return parts == [when.year, when.month, when.day][-len(parts):]


def _delete_targets(text, events):
    # Validate every clause of the current request, including context before a line break.
    today = now_beijing().date()
    request = re.sub(r"[。！!]$", "", text.strip())
    clauses = re.split("[，,；;]", request)
    seen, deletes = set(), set()
    for i, raw in enumerate(clauses):
        if re.search(r"[\r\n\u2028\u2029]", raw):
            return set()
        clause = _norm(raw)
        if i and i == len(clauses) - 1 and clause == "保留其他安排":
            continue
        clause = re.sub(r"^(?:请|麻烦)?(?:帮我)?", "", clause)
        direct = re.fullmatch(_VERB + r"(.+)", clause) or re.fullmatch(r"[把将](.+)" + _VERB, clause)
        # A separate, explicitly named move can accompany a deletion. Never infer
        # authority from a quoted sentence, explanation or an unknown second intent.
        action = direct or re.fullmatch(r"移动(.+)", clause)
        if not action:
            return set()
        matches = [e for e in events if _target_matches(action[1], e, today)]
        if len(matches) != 1 or matches[0]["uid"] in seen:
            return set()
        uid = matches[0]["uid"]
        seen.add(uid)
        if direct:
            deletes.add(uid)
    return deletes


class LocalTools(AgentTools):
    def __init__(self, events):
        super().__init__(self)
        self.events = events

    def get(self):
        return dict(events=self.events, revision="preview", skipped=0)

    def preview_changes(self, revision, changes):
        if not 1 <= len(changes) <= 40:
            raise ValueError("请提供 1 至 40 项变更")
        # Deletions stay local. Never put them on a shared gateway ticket.
        current = {e["uid"]: e for e in self.events}
        targets = [c["uid"] for c in changes if "uid" in c]
        if len(set(targets)) != len(targets) or not set(targets) <= current.keys():
            raise ValueError("原事项不存在或同一事项被重复操作，请重新预览。")
        writes = [c.copy() for c in changes if c.get("action") != "delete"]
        extras = []
        for change in writes:
            if change.get("action") == "add":
                change.setdefault("reminder_minutes", 60 if change.get("type") == "task" else 15)
            fields = {k: change.pop(k) for k in ("priority", "loc", "remark") if k in change}
            if "priority" in fields and (type(fields["priority"]) is not int or not 1 <= fields["priority"] <= 5):
                raise ValueError("重要性应为 1 至 5 级")
            for key in ("loc", "remark"):
                if key in fields and not isinstance(fields[key], str):
                    raise ValueError("地点和说明必须是文本，清空请用空字符串。")
            if change.get("reminder_minutes") == 0:
                raise ValueError("原版只支持提前提醒或关闭提醒。")
            extras.append(fields)
        ordinary = super().preview_changes(revision, writes)["rows"] if writes else []
        for row, fields in zip(ordinary, extras):
            before = row["before"]
            after = row["after"]
            after.setdefault("type", "event")
            for key, default in (("priority", 3), ("loc", ""), ("remark", "")):
                after[key] = fields.get(key, (before or {}).get(key, default))
            if before:
                original = {"remark": "", "loc": "", "priority": 3, "type": "event", **before}
                row["kind"] = "same" if original == after else "move"
        rows = []
        pending = iter(ordinary)
        for change in changes:
            if change["action"] == "delete":
                before = current.pop(change["uid"])
                row = dict(kind="delete", before=before, after=None, source=change["source"])
            else:
                row = next(pending)
                if row["kind"] != "same":
                    current[row["after"]["uid"]] = row["after"]
            rows.append(dict(row, id=len(rows)))
        return dict(rows=rows, editable=[r["id"] for r in rows if r["kind"] != "same"],
                    conflicts=conflicts(list(current.values())))


class _CalendarReviewRequired(ValueError):
    """A valid lookup found a candidate that cannot be authorized from text."""


class LocalAssistant(Assistant):
    rules = RULES.replace("撤销、删除、", "撤销、") + """
界面上的同名 event 和 task 分别表示计划时段与任务截止；改截止、完成、恢复用 task，改计划时段用 event。
可以通过 priority 设置1至5级重要性，5最高，loc 设置地点。仅用户明确要求才修改这些字段。
说明或详情使用 remark。地点和说明都可单独用 move 修改，清空传空字符串，未提及则省略。
修改或清空字段也必须先调用 list_items 再调用 preview_changes。不得仿写历史预览、输出 uid 或用文字代替工具。
用户本轮明确要求删除时，先查询，唯一匹配后才提议 delete，给出 ref、原文 source。如果要求取消课程或核对重复，先查询原时段。若无法唯一匹配，用查询结果帮助用户逐项核对；不要推断同名同时间就是重复。
撤销改期不代表删除。删除需要用户再次确认。多项操作一次返回多个 changes，不要分批追问。
提醒只可关闭或提前1至40320分钟。不能操作笔记、项目管理或重复系列，无法办理时明确告知。
"""
    extra_fields = ("priority", "loc", "remark")
    change_schema = dict(CHANGE, properties=dict(CHANGE["properties"], loc=STRING, remark=STRING,
                         action=dict(type="string", enum=["add", "move", "delete"]),
                         priority=dict(type="integer", minimum=1, maximum=5)))

    def _read_ranges(self, messages, cid, dates, prior=None):
        result = super()._read_ranges(messages, cid, dates, prior)
        if prior is None and not isinstance(cid, tuple):
            _, events, actual = result
            self.calendar_query = dict(uids=[event["uid"] for event in events], **actual)
        else:
            self.calendar_query = None
        return result

    def preview(self, text, group="", *, conversation=None):
        self.calendar_query = None
        try:
            result = super().preview(text, group, conversation=conversation)
        except _CalendarReviewRequired:
            if conversation is None or self.calendar_query is None:
                raise
            result = dict(rows=[], editable=[], conflicts=[],
                          notes="请核对相关日程，选择需要处理的事项。",
                          calendar_review=True)
        if self.calendar_query is not None:
            result["calendar_query"] = self.calendar_query
        return result

    def deletion(self, text, event, change):
        events = self.tools.events
        if (any(k in change and change[k] != event.get(k) for k in ("title", "type", "start", "end"))
                or any(k in change for k in ("loc", "remark", "priority", "completed", "reminder_minutes"))):
            raise ValueError("删除对象或字段不一致，请重新核对。")
        if (sum(_norm(e["title"]) == _norm(event["title"]) for e in events) != 1 or
                sum(e["uid"] == event["uid"] for e in events) != 1):
            raise _CalendarReviewRequired("有同名事项，请在日历中核对具体条目后手动删除。")
        if event["uid"] not in _delete_targets(text, events):
            raise _CalendarReviewRequired("请在本轮明确写出删除指令和事项全名，并核对日期。")
        change.clear()
        change.update(action="delete", uid=event["uid"], source=text)

    def __init__(self, req):
        self.review_notices = True
        self.tools = LocalTools(req["events"])
        if "workspace" in req:
            from pace.workspace_registry import WorkspaceRegistry
            self.workspace_registry = WorkspaceRegistry(req["workspace"], req["text"])
            self.workspace_preview_enabled = req.get("workspace_mutations") is True
            self.workspace_note_read_enabled = req.get("workspace_note_read") is True
            self.rules = self.rules.replace("不能操作笔记、项目管理或重复系列", "不能写入笔记、项目管理、倒数日或重复系列")
        self.previous = req.get("previous")
        self.last_range = req.get("range")


def preview(req):
    assistant = LocalAssistant(req)
    result = assistant.preview(req["text"], req["group"])
    result["range"] = assistant.last_range
    return result
