"""Reconcile selected phone events with the shared calendar."""
import hashlib
import hmac
import json
import re
from datetime import datetime
from http.server import BaseHTTPRequestHandler, HTTPServer
from time import monotonic

from pace.store import Conflict
from pace.agent_tools import AgentTools


def fingerprint(event):
    payload = {k: event[k] for k in ("title", "start", "end")}
    return hashlib.sha256(json.dumps(payload, ensure_ascii=False, sort_keys=True,
                                     separators=(",", ":")).encode()).hexdigest()


def reconcile(calendar, device, events, receive=False, deletions=None):
    if not isinstance(device, str) or not device or not isinstance(events, list) or type(receive) is not bool:
        raise ValueError("invalid request")
    ids = set()
    for event in events:
        if not isinstance(event, dict) or not all(isinstance(event.get(k), str) for k in ("id", "title", "start", "end", "base")):
            raise ValueError("invalid event")
        if not event["id"] or event["id"] in ids or not event["title"].strip():
            raise ValueError("invalid id or title")
        ids.add(event["id"])
        uid = event.get("uid")
        if uid is not None and (not isinstance(uid, str) or not uid or uid.endswith("@pace.mobile") or not event["base"]):
            raise ValueError("invalid imported uid")
        if "complete_version" in event and (not uid or not isinstance(event["complete_version"], str)
                or not re.fullmatch("[0-9a-f]{64}", event["complete_version"])):
            raise ValueError("invalid completion")
        for key in ("start", "end"):
            if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", event[key]):
                raise ValueError("invalid time")
            datetime.strptime(event[key], "%Y-%m-%dT%H:%M:%SZ")
        if event["end"] < event["start"] or (event["base"] and not re.fullmatch(r"[0-9a-f]{64}", event["base"])):
            raise ValueError("invalid time or base")
    imported = [event["uid"] for event in events if "uid" in event]
    if len(set(imported)) != len(imported):
        raise ValueError("duplicate imported uid")
    if deletions is None:
        deletions = []
    if not isinstance(deletions, list) or len(deletions) > 300:
        raise ValueError("invalid deletions")
    for item in deletions:
        if (not receive or not isinstance(item, dict)
                or not all(isinstance(item.get(k), str) and item[k] for k in ("id", "uid", "base", "delete_version"))
                or item["id"] in ids or item["uid"] in imported or item["uid"].endswith("@pace.mobile")
                or not all(re.fullmatch("[0-9a-f]{64}", item[k]) for k in ("base", "delete_version"))):
            raise ValueError("invalid deletion")
        ids.add(item["id"])
        imported.append(item["uid"])
    result = {"events": [], "conflicts": [], "missing": [], "incoming": [], "deleted": [],
              "acknowledged_deletions": [], "restore_deletions": []}
    def snapshot():
        if hasattr(calendar, "mobile_snapshot"):
            return calendar.mobile_snapshot(device)
        return calendar.get(), {}

    state, versions = snapshot()
    for item in deletions:
        uid = item["uid"]
        remote = next((e for e in state["events"] if e["uid"] == uid), None)
        if remote is None:
            # A retry after a lost acknowledgement must never create a replacement.
            if state.get("skipped"):
                result["conflicts"].append(item["id"])
                continue
        elif (remote["all_day"] or item["base"] != fingerprint(remote)
              or not hmac.compare_digest(item["delete_version"], versions.get(uid, ""))):
            result["conflicts"].append(item["id"])
            if not remote["all_day"]:
                result["restore_deletions"].append(item["id"])
                imported.remove(uid)
            continue
        else:
            state = calendar.change(state["revision"], remote, "delete")
        result["acknowledged_deletions"].append(item["id"])

    def metadata(event):
        extra = {k: event[k] for k in ("type", "completed", "reminder_minutes") if k in event}
        if event["uid"] in versions and not event["uid"].endswith("@pace.mobile"):
            extra["delete_version"] = versions[event["uid"]]
        return extra

    for item in events:
        uid = item.get("uid") or hashlib.sha256(json.dumps([device, item["id"]], ensure_ascii=False, separators=(",", ":")).encode()).hexdigest() + "@pace.mobile"
        local = dict(uid=uid, title=item["title"], start=item["start"], end=item["end"], all_day=False)
        remote = next((e for e in state["events"] if e["uid"] == uid), None)
        local_hash = fingerprint(local)
        if remote is None and item["base"]:
            removed = getattr(calendar, "deleted_events", {}).get(uid)
            if (item.get("uid") and removed and fingerprint(removed) == local_hash and item["base"] == local_hash
                    and not state.get("skipped")):
                result["deleted"].append(item["id"])
            else:
                result["missing"].append(item["id"])
            continue
        if remote is None:
            state = calendar.change(state["revision"], local, "add")
            remote = next(e for e in state["events"] if e["uid"] == uid)
        elif remote["all_day"]:
            result["conflicts"].append(item["id"])
            continue
        elif fingerprint(remote) != local_hash:
            if item["base"] and item["base"] == fingerprint(remote):
                if remote.get("type") == "task" and local["start"] != local["end"]:
                    result["conflicts"].append(item["id"])
                    continue
                state = calendar.change(state["revision"], {**remote, **local}, "move")
                if item.get("uid"):
                    state, versions = snapshot()
                remote = next((e for e in state["events"] if e["uid"] == uid), None)
                if remote is None:
                    raise Conflict("同步时日程发生变化，请刷新")
            elif not item["base"] or item["base"] != local_hash:
                result["conflicts"].append(item["id"])
                continue
        if "complete_version" in item and not remote.get("completed"):
            if (remote.get("type") != "task" or local_hash != item["base"]
                    or item["base"] != fingerprint(remote)
                    or not hmac.compare_digest(item["complete_version"], versions.get(uid, ""))):
                result["conflicts"].append(item["id"])
            else:
                calendar.change(state["revision"], dict(remote, completed=True), "move")
                state, versions = snapshot()
                remote = next((e for e in state["events"] if e["uid"] == uid), None)
                if remote is None:
                    raise Conflict("同步时任务发生变化，请刷新")
        result["events"].append(dict(id=item["id"], title=remote["title"], start=remote["start"],
                                     end=remote["end"], base=fingerprint(remote), **metadata(remote)))
    if receive:
        for event in state["events"]:
            if event["uid"].endswith("@pace.mobile") or event["uid"] in imported or event["all_day"]:
                continue
            result["incoming"].append(dict(uid=event["uid"], title=event["title"], start=event["start"],
                                           end=event["end"], base=fingerprint(event), **metadata(event)))
    return result


def make_server(calendar, bind, port, token, *, assistant=False, memory=None):
    if not token:
        raise ValueError("token required")
    agent = AgentTools(calendar)
    def delete_item(uid, revision):
        if (not isinstance(uid, str) or not uid.endswith('@pace.local')
                or len(uid) <= len('@pace.local') or not isinstance(revision, str) or not revision):
            raise ValueError('无效日程或版本')
        state = calendar.get()
        if state['revision'] != revision:
            raise Conflict('日历已变化，请重新读取')
        event = next((e for e in state['events'] if e['uid'] == uid), None)
        if event is None or event['all_day']:
            raise ValueError('找不到可删除的普通日程')
        after = calendar.change(revision, event, 'delete')
        return {'uid': uid, 'revision': after['revision'], 'deleted': True}
    routes = {
        "/tools/list_items": (agent.list_items, set()),
        "/tools/preview_changes": (agent.preview_changes, {"revision", "changes"}),
        "/tools/commit_changes": (agent.commit_changes, {"ticket", "revision", "ids"}),
        "/items/delete": (delete_item, {"uid", "revision"}),
    }

    if assistant:
        if bind != "127.0.0.1":
            raise ValueError("助手仅支持本机或 USB 转发")
        from pace.local_assistant import preview
        from pace.personal import respond
        import sqlite3

        def assistant_preview(**payload):
            try:
                answer = respond(memory, payload) if memory is not None else preview(payload)
                # This legacy HTTP route has no local confirmation channel.
                answer.pop("calendar_turn", None)
                return answer
            except sqlite3.Error:
                return {"error": "无法读写个人记忆，请检查本地数据库。"}
            except (RuntimeError, ValueError, OSError, AttributeError, OverflowError):
                return {"error": "助手预览失败，请检查密钥、网络和指令"}

        def assistant_state():
            if memory is None:
                return {"error": "个人记忆服务未启用"}
            try:
                current = memory.active_thread()
                messages = memory.history(current, 20, display=True)
                return {"current": current, "conversations": memory.threads(),
                        "messages": messages,
                        "memories": [{"key": k, "value": v}
                                     for k, v in memory.facts().items()]}
            except sqlite3.Error:
                return {"error": "无法读取个人记忆，请检查本地数据库。"}

        routes["/tools/assistant_preview"] = (
            assistant_preview, {"text", "group", "events", "previous", "range"})
        routes["/tools/assistant_state"] = (assistant_state, set())

    class Handler(BaseHTTPRequestHandler):
        def setup(self):
            super().setup()
            self.connection.settimeout(10)

        def reply(self, status, payload):
            body = json.dumps(payload, ensure_ascii=False).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def body_limit(self):
            return 4 * 1024 * 1024 if self.path in ("/sync", "/tools/assistant_preview") else 65536

        def reject(self, status, message):
            self.close_connection = True
            self.reply(status, {"error": message})
            # Closing with unread POST data can reset the connection on Windows
            # before the client sees the error. Never parse a rejected body or
            # wait for it before replying. Bound the entire drain on this
            # single-threaded server, even if the client keeps sending.
            sizes = self.headers.get_all("Content-Length", [])
            if ("Transfer-Encoding" in self.headers or len(sizes) != 1
                    or not re.fullmatch(r"[0-9]{1,7}", sizes[0])):
                return
            remaining = int(sizes[0])
            if not 0 < remaining <= self.body_limit():
                return
            deadline = monotonic() + 0.1
            try:
                while remaining:
                    timeout = deadline - monotonic()
                    if timeout <= 0:
                        break
                    self.connection.settimeout(timeout)
                    block = self.rfile.read1(min(remaining, 16384))
                    if not block:
                        break
                    remaining -= len(block)
            except OSError:
                pass  # The error response has already been sent.

        def do_POST(self):
            if self.path in ("/tools/assistant_preview", "/tools/assistant_state") and not assistant:
                return self.reject(403, "请在电脑端使用 --assistant 启用助手")
            if self.path != "/sync" and self.path not in routes:
                return self.reject(404, "无此接口")
            if not hmac.compare_digest(self.headers.get("Authorization", "").encode(),
                                       ("Bearer " + token).encode()):
                return self.reject(401, "请核对配对码")
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= self.body_limit():
                    return self.reply(400, {"error": "请求大小无效"})
                data = json.loads(self.rfile.read(length))
                if not isinstance(data, dict):
                    raise ValueError
                if self.path == "/sync":
                    result = reconcile(calendar, data["device"], data["events"],
                                       data.get("receive", False), data.get("deletions"))
                else:
                    action, fields = routes[self.path]
                    if self.path == "/tools/list_items" and set(data) == {"start", "end"}:
                        if not all(isinstance(v, str) for v in data.values()):
                            raise ValueError
                    elif set(data) != fields:
                        return self.reply(400, {"error": "工具参数不匹配"})
                    result = action(**data)
            except Conflict as exc:
                return self.reply(409, {"error": str(exc)})
            except (ValueError, KeyError, TypeError, RecursionError):
                return self.reply(400, {"error": "请检查请求字段与时间格式"})
            except OSError:
                return self.reply(503, {"error": "暂时无法核实日历，请重新读取"})
            self.reply(200, result)

        def log_message(self, format, *args):
            pass

    return HTTPServer((bind, port), Handler)
