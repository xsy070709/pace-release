"""单进程演示服务。用不可变版本号和预览票据保护确认过程。"""

from __future__ import annotations
import json
import secrets
import sqlite3
import threading
from collections import OrderedDict
from pathlib import Path
from pace.engine import preview, project, conflicts
from pace.extract import as_dt

from calendar_sync.ics import parse_ics

ROOT = Path(__file__).resolve().parents[1]


class Conflict(ValueError):
    pass


def load_sample(path):
    """每次从 .ics 建立基线。配置文件不保存第二份事件副本。"""
    path = Path(path)
    x = json.loads(path.read_text(encoding="utf-8-sig"))
    if set(x) != {"name", "year", "role", "notice"}:
        raise ValueError("请在 JSON 中仅指定 name、year、role、notice，另附同名 .ics")
    x["events"] = parse_ics(path.with_suffix(".ics").read_bytes())
    if (
        not all(isinstance(x.get(k), str) for k in ("role", "name", "notice"))
        or type(x["year"]) is not int
        or not 1900 <= x["year"] <= 2100
    ):
        raise ValueError("样例需要日历名、身份、通知和年份")
    if len(x["events"]) > 300:
        raise ValueError("小型演示最多使用 300 条日程")
    uids = set()
    for e in x["events"]:
        if not e["uid"] or e["uid"] in uids or not e["title"].strip():
            raise ValueError("事件标识冲突或标题缺失")
        uids.add(e["uid"])
        if not e["all_day"] and as_dt(e["end"]) < as_dt(e["start"]):
            raise ValueError("原日历的时间无效")
    return x


def dump(x):
    return json.dumps(x, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


class Store:
    def __init__(self, path=":memory:", extra=None):
        self.lock = threading.RLock()
        self.samples = {
            c: load_sample(ROOT / "fixtures" / ("notice-" + c.lower() + ".json"))
            for c in ("A", "B")
        }
        if extra:
            self.samples["C"] = load_sample(extra)
        self.tickets = OrderedDict()
        self.db = sqlite3.connect(str(path), check_same_thread=False, timeout=4)
        self.db.executescript(
            """
        CREATE TABLE IF NOT EXISTS calendars(id TEXT PRIMARY KEY,rev TEXT NOT NULL,events TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS receipts(ticket TEXT PRIMARY KEY,cal TEXT,choice TEXT,result TEXT);
        """
        )
        with self.db:
            for c, s in self.samples.items():
                self.db.execute(
                    "INSERT OR IGNORE INTO calendars VALUES (?,?,?)",
                    (c, secrets.token_hex(12), dump(s["events"])),
                )
        if extra:
            self.reset("C")

    def close(self):
        with self.lock:
            self.db.close()

    def get(self, c):
        with self.lock:
            if c not in self.samples:
                raise ValueError("未知日历")
            rev, data = self.db.execute(
                "SELECT rev,events FROM calendars WHERE id=?", (c,)
            ).fetchone()
            events = project(json.loads(data), [])
            return dict(self.samples[c], events=events, revision=rev, conflicts=conflicts(events))

    def reset(self, c):
        with self.lock, self.db:
            self.db.execute(
                "UPDATE calendars SET rev=?,events=? WHERE id=?",
                (secrets.token_hex(12), dump(self.samples[c]["events"]), c),
            )
            self.db.execute("DELETE FROM receipts WHERE cal=?", (c,))

    def propose(self, c, notice, role, revision):
        with self.lock:
            state = self.get(c)
            if state["revision"] != revision:
                raise Conflict("日历已经变化，请刷新后重新核对")
            proposal = preview(state, notice, role)
            ticket = secrets.token_urlsafe(18)
            # 留存拟写入的值，不缓存原始通知。客户端不能替换标题或时间。
            options = {
                r["id"]: r["after"].copy()
                for r in proposal["rows"]
                if r["id"] in proposal["editable"]
            }
            self.tickets[ticket] = (c, revision, options)
            if len(self.tickets) > 100:
                self.tickets.popitem(last=False)
            return dict(proposal, ticket=ticket, revision=revision)

    @staticmethod
    def _validate(ticket, ids):
        if (
            not isinstance(ticket, str)
            or not isinstance(ids, list)
            or any(type(i) is not int for i in ids)
        ):
            raise ValueError("请确认要写入的条目")
        if len(set(ids)) != len(ids):
            raise ValueError("不能重复选择一个条目")

    def _selection(self, c, ticket, ids):
        stored = self.tickets.get(ticket)
        if not stored or stored[0] != c:
            raise Conflict("找不到当前预览，请重新核对")
        state = self.get(c)
        if state["revision"] != stored[1]:
            raise Conflict("日历已修改，请重新核对")
        options = stored[2]
        if not set(ids) <= options.keys():
            raise ValueError("选项包含不可写的条目")
        events = {e["uid"]: e for e in state["events"]}
        events.update({options[i]["uid"]: options[i] for i in ids})
        if len(events) > 300:
            raise ValueError("超出单个测试日历容量")
        return state, list(events.values())

    def selection(self, c, ticket, ids):
        """仅计算所勾选建议的影响，和写入共用校验，允许取消全部。"""
        self._validate(ticket, ids)
        with self.lock:
            state, events = self._selection(c, ticket, ids)
            return dict(
                revision=state["revision"],
                ids=ids,
                result_count=len(events),
                conflicts=conflicts(events),
            )

    def apply(self, c, ticket, ids):
        self._validate(ticket, ids)
        if not ids:
            raise ValueError("至少选择一项")
        choice = dump(sorted(ids))
        with self.lock, self.db:
            self.db.execute("BEGIN IMMEDIATE")
            receipt = self.db.execute(
                "SELECT cal,choice,result FROM receipts WHERE ticket=?", (ticket,)
            ).fetchone()
            if receipt:
                if receipt[:2] != (c, choice):
                    raise Conflict("同一次确认不能变更选项")
                return dict(json.loads(receipt[2]), replayed=True)
            state, events = self._selection(c, ticket, ids)
            rev = secrets.token_hex(12)
            self.db.execute(
                "UPDATE calendars SET rev=?,events=? WHERE id=?", (rev, dump(events), c)
            )
            new = len(events) - len(state["events"])
            result = dict(
                revision=rev, added=new, moved=len(ids) - new, count=len(events), replayed=False
            )
            self.db.execute(
                "INSERT INTO receipts VALUES (?,?,?,?)", (ticket, c, choice, dump(result))
            )
            return result
