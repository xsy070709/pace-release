"""One shared CalDAV collection. Local snapshots are never uploaded wholesale."""

import base64
import hashlib
import hmac
import http.client
import json
import re
import secrets
import uuid
from datetime import datetime, timedelta, timezone
from urllib.parse import urlsplit
from xml.etree import ElementTree as ET

from icalendar import Calendar, Event

from pace.engine import conflicts, preview, project
from pace.extract import as_dt, utc
from pace.store import Conflict, ROOT, load_sample

PATH = "/pace/calendar/"
D = "{DAV:}"
C = "{urn:ietf:params:xml:ns:caldav}"
SCOPE = b"""<d:propfind xmlns:d="DAV:" xmlns:p="urn:pace:share">
<d:prop><p:calendar-id/></d:prop></d:propfind>"""
CREATE = b"""<c:mkcalendar xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:d="DAV:">
<d:set><d:prop><d:displayname>PACE</d:displayname>
<c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
</d:prop></d:set></c:mkcalendar>"""
QUERY = b"""<c:calendar-query xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:d="DAV:">
<d:prop><d:getetag/><c:calendar-data/></d:prop>
<c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT"/></c:comp-filter></c:filter>
</c:calendar-query>"""


class Unavailable(OSError):
    pass


def simple_event(raw):
    """Leave recurrence, invitations and floating times to the native clients."""
    cal = Calendar.from_ical(raw)
    items = cal.walk("VEVENT")
    if len(items) != 1 or "METHOD" in cal:
        raise ValueError
    e = items[0]
    if any(k in e for k in ("RRULE", "EXDATE", "RDATE", "RECURRENCE-ID", "ATTENDEE", "ORGANIZER")):
        raise ValueError
    if str(e.get("STATUS", "")) == "CANCELLED" or e.errors:
        raise ValueError
    start = e.decoded("DTSTART")
    timed = isinstance(start, datetime)
    span = timedelta() if timed else timedelta(days=1)
    if "DURATION" in e:
        span = e.decoded("DURATION")
    end = e.decoded("DTEND") if "DTEND" in e else start + span
    if timed != isinstance(end, datetime) or end < start:
        raise ValueError
    if timed and (not start.tzinfo or not end.tzinfo):
        raise ValueError
    fmt = utc if timed else lambda t: t.isoformat()
    title, uid = str(e["SUMMARY"]).strip(), str(e["UID"])
    if not title or not uid:
        raise ValueError
    event = dict(uid=uid, title=title, start=fmt(start), end=fmt(end), all_day=not timed)
    if str(e.get("X-PACE-TYPE", "")).upper() == "TASK":
        completed = str(e.get("X-PACE-COMPLETED", "FALSE")).upper()
        if not timed or start != end or completed not in ("TRUE", "FALSE"):
            raise ValueError("任务截止或完成状态无效")
        event.update(type="task", completed=completed == "TRUE")
    if "X-PACE-REMINDER" in e:
        minutes = str(e["X-PACE-REMINDER"])
        if minutes == "OFF":
            event["reminder_minutes"] = None
        elif minutes.isdecimal() and 0 <= int(minutes) <= 40320:
            event["reminder_minutes"] = int(minutes)
        else:
            raise ValueError("提前提醒时间无效")
    return event


def serialize(event, original=None):
    if original:
        cal = Calendar.from_ical(original)
        item = cal.walk("VEVENT")[0]
        if simple_event(original)["uid"] != event["uid"]:
            raise Conflict("事件标识不匹配")
    else:
        cal = Calendar()
        cal.add("version", "2.0")
        cal.add("prodid", "-//PACE//Calendar//CN")
        item = Event()
        item.add("uid", event["uid"])
        cal.add_component(item)
    if event["all_day"]:
        raise ValueError("请在系统日历中编辑全天事件")
    start, end = (as_dt(event[k]).astimezone(timezone.utc) for k in ("start", "end"))
    title = event["title"].strip()
    if end < start or not title or len(title) > 300 or "\n" in title or "\r" in title:
        raise ValueError("请核对标题及起止时间")
    seq = int(item.get("SEQUENCE", 0)) + int(bool(original))
    for key in ("SUMMARY", "DTSTART", "DTEND", "DURATION", "DTSTAMP", "LAST-MODIFIED", "SEQUENCE"):
        item.pop(key, None)
    item.add("summary", title)
    item.add("dtstart", start)
    if start < end:
        item.add("dtend", end)
    for key in ("X-PACE-TYPE", "X-PACE-COMPLETED", "X-PACE-REMINDER"):
        item.pop(key, None)
    if event.get("type") == "task":
        if start != end or type(event.get("completed")) is not bool:
            raise ValueError("任务须提供截止时间与完成状态")
        item.add("X-PACE-TYPE", "TASK")
        item.add("X-PACE-COMPLETED", "TRUE" if event["completed"] else "FALSE")
    if "reminder_minutes" in event:
        minutes = event["reminder_minutes"]
        if minutes is not None and (type(minutes) is not int or not 0 <= minutes <= 40320):
            raise ValueError("提前提醒须为 0 至 40320 分钟")
        item.add("X-PACE-REMINDER", "OFF" if minutes is None else str(minutes))
    now = datetime.now(timezone.utc)
    item.add("dtstamp", now)
    item.add("last-modified", now)
    item.add("sequence", seq)
    return cal.to_ical()


class SharedCalendar:
    def __init__(self, host, port, password):
        self.host, self.port = host, port
        self.auth = "Basic " + base64.b64encode(("pace:" + password).encode()).decode()
        self.sample = load_sample(ROOT / "fixtures" / "notice-a.json")
        self.samples = {"A": dict(self.sample, name="PACE 共享日历")}
        self.pending = {}
        # Only a verified delete from this host may remove a phone mirror.
        self.deleted_events = {}

    def request(self, method, path, body=None, **extra):
        headers = {"Authorization": self.auth, **extra}
        if body:
            headers["Content-Type"] = (
                "text/calendar" if method == "PUT" else "application/xml"
            ) + "; charset=utf-8"
        connection = http.client.HTTPConnection(self.host, self.port, timeout=3)
        try:
            connection.request(method, path, body, headers)
            response = connection.getresponse()
            data = response.read(8_388_609)
            if len(data) > 8_388_608:
                raise Unavailable("共享日历超过演示容量")
            status = response.status
        except (OSError, http.client.HTTPException) as exc:
            raise Unavailable("无法读回，请检查网络并刷新") from exc
        finally:
            connection.close()
        if status in (409, 412) or (status == 404 and method == "DELETE"):
            raise Conflict("另一端已经修改，请刷新后重试")
        if status in (401, 403):
            raise Unavailable("账户或口令无效")
        if status == 404 and method == "PROPFIND":
            return None
        if not 200 <= status < 300:
            raise Unavailable(f"日历服务返回 {status}，请重新读取")
        return data

    def provision(self):
        self.request("PROPFIND", "/pace/", Depth="0")
        if self.request("PROPFIND", PATH, Depth="0") is None:
            self.request("MKCALENDAR", PATH, CREATE)
        self.collection_id(initialize=True)

    def collection_id(self, initialize=False):
        """Only host provisioning can set this opaque property. Peers only read it."""
        response = self.request("PROPFIND", PATH, SCOPE, Depth="0")
        if not response:
            return None
        try:
            root = ET.fromstring(response)
        except ET.ParseError:
            return None
        props = []
        for row in root.findall(D + "response"):
            if urlsplit(row.findtext(D + "href", "")).path != PATH:
                continue
            for stat in row.findall(D + "propstat"):
                node = stat.find(D + "prop/{urn:pace:share}calendar-id")
                if node is not None:
                    props.append((stat.findtext(D + "status", "").split()[1:2], node.text))
        if len(props) != 1:
            return None
        status, value = props[0]
        if status == ["200"] and re.fullmatch("[0-9a-f]{32}", value or ""):
            return value
        if initialize and status == ["404"]:
            self.request("PROPPATCH", PATH, (
                '<d:propertyupdate xmlns:d="DAV:" xmlns:p="urn:pace:share"><d:set><d:prop>'
                f'<p:calendar-id>{uuid.uuid4().hex}</p:calendar-id>'
                '</d:prop></d:set></d:propertyupdate>').encode())
        return None

    def snapshot(self):
        xml = self.request("REPORT", PATH, QUERY, Depth="1")
        rows, versions, skipped = {}, [], 0
        try:
            root = ET.fromstring(xml)
            if root.tag != D + "multistatus":
                raise ValueError
            for response in root.findall(D + "response"):
                path = urlsplit(response.findtext(D + "href")).path
                etag = response.findtext(".//" + D + "getetag")
                raw = response.findtext(".//" + C + "calendar-data")
                if not re.fullmatch(PATH + r"[^/]+", path) or not etag or not raw:
                    raise ValueError
                versions.append((path, etag))
                try:
                    event = simple_event(raw)
                except (ValueError, KeyError, TypeError, AttributeError, OverflowError):
                    skipped += 1
                    continue
                if event["uid"] in rows:
                    raise ValueError
                rows[event["uid"]] = (event, path, etag, raw)
        except (ET.ParseError, ValueError, TypeError, KeyError) as exc:
            raise Unavailable("日历返回不完整，保留上次结果") from exc
        if len(versions) > 300:
            raise Unavailable("演示日历最多 300 条")
        calendar_id = self.collection_id()
        # Even empty calendars must reject each other's pending tickets.
        revision = hashlib.sha256(json.dumps([calendar_id, sorted(versions)]).encode()).hexdigest()
        events = project([r[0] for r in rows.values()], [])
        state = dict(
            self.sample,
            events=events,
            revision=revision,
            skipped=skipped,
            conflicts=conflicts(events),
        )
        if calendar_id:
            state["calendar_id"] = calendar_id
        return state, rows

    def get(self, case="A"):
        return self.snapshot()[0]

    def mobile_snapshot(self, device):
        """Bind delete approvals to the device and the exact CalDAV resource version."""
        state, rows = self.snapshot()
        versions = {}
        for uid, (_, path, etag, _) in rows.items():
            data = json.dumps([device, uid, path, etag]).encode()
            versions[uid] = hmac.new(self.auth.encode(), data, hashlib.sha256).hexdigest()
        return state, versions

    def checked(self, revision):
        state, rows = self.snapshot()
        if state["revision"] != revision:
            raise Conflict("另一端已经修改，请刷新后重试")
        return state, rows

    def write(self, rows, event, action):
        uid = event["uid"]
        if action == "add":
            if uid in rows or len(rows) >= 300:
                raise Conflict("已存在同一日程或日历已满")
            path = PATH + hashlib.sha256(uid.encode()).hexdigest() + ".ics"
            self.request("PUT", path, serialize(event), **{"If-None-Match": "*"})
            return
        if uid not in rows:
            raise Conflict("已找不到原日程")
        old, path, tag, raw = rows[uid]
        if old["all_day"]:
            raise ValueError("请在系统日历中修改全天日程")
        if action == "delete":
            self.request("DELETE", path, **{"If-Match": tag})
        elif action == "move":
            self.request("PUT", path, serialize(event, raw), **{"If-Match": tag})
        else:
            raise ValueError("操作无效")

    def change(self, revision, event, action):
        _, rows = self.checked(revision)
        self.write(rows, event, action)
        state, after = self.snapshot()
        self.verify(after, event, action)
        uid = event["uid"]
        if action == "delete":
            self.deleted_events[uid] = rows[uid][0]
            if len(self.deleted_events) > 300:
                self.deleted_events.pop(next(iter(self.deleted_events)))
        else:
            self.deleted_events.pop(uid, None)
        return state

    @staticmethod
    def verify(after, event, action):
        saved = after.get(event["uid"])
        if (action == "delete" and saved) or (
            action != "delete" and (not saved or saved[0] != event)
        ):
            raise Conflict("读回结果有变化，请刷新核对")

    def propose(self, case, notice, role, revision):
        state, _ = self.checked(revision)
        proposal = preview(state, notice, role)
        if state["skipped"]:
            raise ValueError("存在特殊日程，请先在系统日历中核对，自动匹配已暂停")
        ticket = secrets.token_hex(12)
        options = {
            r["id"]: (r["kind"], r["after"].copy())
            for r in proposal["rows"]
            if r["id"] in proposal["editable"]
        }
        self.pending = {ticket: (revision, options)}
        return dict(proposal, ticket=ticket, revision=revision)

    def apply(self, case, ticket, ids):
        if ticket not in self.pending:
            raise Conflict("请重新核对")
        revision, options = self.pending.pop(ticket)
        if not ids or len(set(ids)) != len(ids) or not set(ids) <= options.keys():
            raise ValueError("请选择有效的变更")
        _, rows = self.checked(revision)
        added = 0
        try:
            for i in ids:
                action, event = options[i]
                self.write(rows, event, action)
                added += int(action == "add")
            state, after = self.snapshot()
            for i in ids:
                action, event = options[i]
                self.verify(after, event, action)
        except (OSError, ValueError) as exc:
            raise Conflict("部分操作可能已生效，请刷新后重新核对") from exc
        return dict(
            added=added, moved=len(ids) - added, count=len(after), revision=state["revision"]
        )

    def seed(self):
        state, rows = self.snapshot()
        if rows or state["skipped"]:
            raise ValueError("仅允许对空的共享日历载入演示数据")
        for event in self.sample["events"]:
            self.write(rows, event, "add")
        return self.get()


def new_event(title, start, end):
    return dict(
        uid=uuid.uuid4().hex + "@pace.local",
        title=title.strip(),
        start=utc(start),
        end=utc(end),
        all_day=False,
    )
