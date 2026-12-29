"""Local Windows host for the Android system-calendar bridge."""

from __future__ import annotations

import argparse
from contextlib import closing
from datetime import date, datetime
from hashlib import sha256
from hmac import compare_digest
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import secrets
import sqlite3
from time import monotonic, sleep
import uuid

from .outlook import OutlookCalendar, OutlookError


MAX_REQUEST_BYTES = 4 * 1024 * 1024


def normalize_event(event: object) -> dict:
    if not isinstance(event, dict):
        raise ValueError("每条日程应为 JSON 对象")
    event_id, title = event.get("id"), event.get("title")
    all_day, start, end = event.get("all_day"), event.get("start"), event.get("end")
    if not isinstance(event_id, str) or not event_id.strip() or len(event_id) > 1024:
        raise ValueError("日程 ID 无效")
    if not isinstance(title, str):
        raise ValueError("日程标题无效")
    if type(all_day) is not bool or not isinstance(start, str) or not isinstance(end, str):
        raise ValueError("日程时间字段缺失或无效")
    try:
        if all_day:
            start_value = date.fromisoformat(start)
            end_value = date.fromisoformat(end)
            if (start, end) != (start_value.isoformat(), end_value.isoformat()):
                raise ValueError
        else:
            if not start.endswith("Z") or not end.endswith("Z") or "T" not in start or "T" not in end:
                raise ValueError
            start_value = datetime.fromisoformat(start)
            end_value = datetime.fromisoformat(end)
            start = start_value.isoformat().replace("+00:00", "Z")
            end = end_value.isoformat().replace("+00:00", "Z")
    except ValueError:
        raise ValueError("全天日程需要日历日期，定时日程需要 UTC 时间") from None
    if end_value < start_value or (all_day and end_value == start_value):
        raise ValueError("日程结束时间无效")
    return {"id": event_id, "title": title, "all_day": all_day, "start": start, "end": end}


def normalize_snapshot(events: object) -> list[dict]:
    if not isinstance(events, list):
        raise ValueError("events 应为日程列表")
    normalized = [normalize_event(event) for event in events]
    if len({event["id"] for event in normalized}) != len(normalized):
        raise ValueError("日程列表包含重复 ID")
    return normalized


class CalendarSync:
    def __init__(self, outlook: OutlookCalendar, state_path: Path):
        self.outlook = outlook
        self.state_path = state_path
        with closing(sqlite3.connect(state_path)) as connection, connection:
            connection.execute("""
                CREATE TABLE IF NOT EXISTS outlook_mirrors (
                    source_id TEXT NOT NULL,
                    source_event_id TEXT NOT NULL,
                    target_calendar TEXT NOT NULL,
                    target_event_id TEXT NOT NULL,
                    content_hash TEXT NOT NULL,
                    PRIMARY KEY (source_id, source_event_id, target_calendar)
                )
                """)

    def sync(self, request: object) -> dict:
        if not isinstance(request, dict):
            raise ValueError("同步请求应为 JSON 对象")
        source_id = request.get("source_id")
        if not isinstance(source_id, str) or not source_id.strip() or len(source_id) > 200:
            raise ValueError("安卓来源 ID 无效")
        android_events = normalize_snapshot(request.get("events"))
        try:
            outlook_events = normalize_snapshot(self.outlook.list_source_events())
        except ValueError as exc:
            raise OutlookError(f"Outlook 来源日历返回了无效日程：{exc}") from None

        changed = 0
        with closing(sqlite3.connect(self.state_path)) as connection:
            for event in android_events:
                key = (source_id, event["id"], self.outlook.target_calendar)
                fingerprint = sha256(json.dumps(event, sort_keys=True).encode()).hexdigest()
                previous = connection.execute(
                    """SELECT target_event_id, content_hash FROM outlook_mirrors
                       WHERE source_id = ? AND source_event_id = ? AND target_calendar = ?""",
                    key,
                ).fetchone()
                if previous is not None and previous[1] == fingerprint:
                    continue
                # This value survives a retry after Graph creates an event but the response is lost.
                transaction_id = str(uuid.uuid5(uuid.NAMESPACE_URL, json.dumps(key)))
                outlook_id = self.outlook.write_target_event(
                    event, transaction_id, event_id=previous[0] if previous else None,
                )
                with connection:
                    connection.execute(
                        """INSERT INTO outlook_mirrors VALUES (?, ?, ?, ?, ?)
                           ON CONFLICT(source_id, source_event_id, target_calendar) DO UPDATE SET
                           target_event_id = excluded.target_event_id,
                           content_hash = excluded.content_hash""",
                        (*key, outlook_id, fingerprint),
                    )
                changed += 1
        return {"events": outlook_events, "outlook_updated": changed}


class SyncServer(HTTPServer):
    def __init__(self, port: int, service: CalendarSync, token: str):
        self.service = service
        self.bridge_token = token
        super().__init__(("127.0.0.1", port), SyncHandler)


class SyncHandler(BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(20)
        super().setup()

    def do_POST(self):
        if self.path != "/sync":
            self.send_json(404, {"error": "接口不存在"})
            return
        authorization = self.headers.get("Authorization", "").encode()
        expected = f"Bearer {self.server.bridge_token}".encode()
        if not compare_digest(authorization, expected):
            self.send_json(401, {"error": "桥接码无效"})
            return
        if self.headers.get_content_type() != "application/json":
            self.send_json(415, {"error": "同步请求应使用 JSON"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_REQUEST_BYTES:
            self.send_json(413, {"error": "同步请求为空或超过 4 MiB"})
            return
        try:
            request = json.loads(self.rfile.read(length))
            result = self.server.service.sync(request)
        except (json.JSONDecodeError, UnicodeDecodeError, RecursionError):
            self.send_json(400, {"error": "无法读取同步请求的 JSON"})
        except ValueError as exc:
            self.send_json(400, {"error": str(exc)})
        except OutlookError as exc:
            self.send_json(502, {"error": str(exc)})
        except sqlite3.Error:
            self.send_json(500, {"error": "Windows 本地同步记录写入失败"})
        else:
            self.send_json(200, result)

    def send_json(self, status: int, body: dict):
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, format, *args):
        # Requests can contain private calendar data. The bridge uses only the response status.
        pass


def authorize_outlook(outlook: OutlookCalendar):
    login = outlook.begin_login()
    print(login["message"], flush=True)
    deadline = monotonic() + login["expires_in"]
    interval = login.get("interval", 5)
    while monotonic() < deadline:
        sleep(interval)
        if outlook.poll_login():
            return
    raise OutlookError("Outlook 登录码已过期，请重新启动命令")


def main() -> int:
    parser = argparse.ArgumentParser(description="Pace Windows 和安卓系统日历联调")
    parser.add_argument("--client-id", default=os.environ.get("PACE_OUTLOOK_CLIENT_ID"))
    parser.add_argument("--tenant", default=os.environ.get("PACE_OUTLOOK_TENANT", "common"))
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("calendars", help="列出已授权 Outlook 账户的日历")
    serve = commands.add_parser("serve", help="启动 Windows 本机 USB 联调服务")
    serve.add_argument("--source", required=True, help="Outlook 来源日历 ID")
    serve.add_argument("--target", required=True, help="Outlook 接收日历 ID")
    serve.add_argument("--state", type=Path, default=Path("pace-sync.sqlite3"))
    serve.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    if not args.client_id:
        parser.error("请设置 PACE_OUTLOOK_CLIENT_ID 或传入 --client-id")
    if args.command == "serve" and args.source == args.target:
        parser.error("Outlook 来源日历和接收日历必须不同")

    try:
        outlook = OutlookCalendar(
            args.client_id, args.tenant, getattr(args, "source", ""), getattr(args, "target", ""),
        )
        authorize_outlook(outlook)
        if args.command == "calendars":
            print(json.dumps(outlook.list_calendars(), ensure_ascii=False, indent=2))
            return 0

        calendars = {calendar["id"]: calendar for calendar in outlook.list_calendars()}
        if args.source not in calendars or not calendars.get(args.target, {}).get("canEdit"):
            parser.error("请从当前账号选择有效的来源日历和可写的接收日历")
        token = secrets.token_urlsafe(24)
        with SyncServer(args.port, CalendarSync(outlook, args.state), token) as server:
            print(f"Windows 桥接已启动，端口 {server.server_port}", flush=True)
            print(f"安卓联调桥接码：{token}", flush=True)
            server.serve_forever()
    except KeyboardInterrupt:
        return 0
    except (OutlookError, OSError, sqlite3.Error) as exc:
        parser.exit(1, f"无法运行日历同步：{exc}\n")


if __name__ == "__main__":
    raise SystemExit(main())
