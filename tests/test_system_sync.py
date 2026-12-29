from contextlib import contextmanager
import http.client
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread
import unittest
from unittest.mock import Mock

from calendar_sync.outlook import OutlookCalendar, OutlookError
from calendar_sync.system_sync import CalendarSync, SyncServer


ANDROID_EVENT = {
    "id": "7", "title": "安卓 全天", "all_day": True, "start": "2026-12-01", "end": "2026-12-02",
}
OUTLOOK_EVENT = {
    "id": "outlook-1", "title": "Windows 日程", "all_day": False,
    "start": "2026-12-01T01:00:00Z", "end": "2026-12-01T02:00:00Z",
}


class FakeOutlook:
    target_calendar = "outlook-target"

    def __init__(self):
        self.source_events = [OUTLOOK_EVENT]
        self.writes = []
        self.fail_after_first_create = False

    def list_source_events(self):
        return self.source_events

    def write_target_event(self, event, transaction_id, event_id=None):
        self.writes.append((event, transaction_id, event_id))
        if self.fail_after_first_create and len(self.writes) == 1:
            raise OutlookError("模拟服务已写入，但响应丢失")
        return event_id or "outlook-mirror"


@contextmanager
def running_server(sync):
    with SyncServer(0, sync, "test-bridge-code") as server:
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server.server_port
        finally:
            server.shutdown()
            thread.join()


class SystemSyncTest(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.outlook = FakeOutlook()
        self.path = Path(directory.name) / "sync.sqlite3"
        self.sync = CalendarSync(self.outlook, self.path)
        self.request = {"source_id": "android-source-1", "events": [ANDROID_EVENT]}

    def test_round_trip_restart_and_update(self):
        result = self.sync.sync(self.request)
        self.assertEqual(result, {"events": [OUTLOOK_EVENT], "outlook_updated": 1})
        original, original_transaction, original_id = self.outlook.writes[0]
        self.assertEqual(original, ANDROID_EVENT)
        self.assertIsNone(original_id)

        restarted = CalendarSync(self.outlook, self.path)
        self.assertEqual(restarted.sync(self.request)["outlook_updated"], 0)
        edited = {**ANDROID_EVENT, "title": "安卓已改"}
        self.outlook.source_events = [{**OUTLOOK_EVENT, "title": "Windows 已改"}]
        result = restarted.sync({**self.request, "events": [edited]})
        self.assertEqual(result["events"], self.outlook.source_events)
        self.assertEqual(result["outlook_updated"], 1)
        self.assertEqual(self.outlook.writes[1], (edited, original_transaction, "outlook-mirror"))

    def test_timeout_reuses_create_transaction(self):
        self.outlook.fail_after_first_create = True
        with self.assertRaises(OutlookError):
            self.sync.sync(self.request)
        self.assertEqual(self.sync.sync(self.request)["outlook_updated"], 1)
        self.assertEqual(self.outlook.writes[0], self.outlook.writes[1])

    def test_invalid_snapshot_writes_nothing(self):
        for invalid in [ANDROID_EVENT, {**ANDROID_EVENT, "id": "8", "start": "2026-12-32"}]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.sync.sync({**self.request, "events": [ANDROID_EVENT, invalid]})
        self.assertEqual(self.outlook.writes, [])

    def test_http_requires_bridge_token(self):
        with running_server(self.sync) as port:
            for token, expected in [("wrong", 401), ("test-bridge-code", 200)]:
                connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                try:
                    connection.request("POST", "/sync", json.dumps(self.request), headers={
                        "Content-Type": "application/json", "Authorization": f"Bearer {token}",
                    })
                    response = connection.getresponse()
                    self.assertEqual(response.status, expected)
                    payload = json.loads(response.read())
                    if expected == 200:
                        self.assertEqual(payload["events"], [OUTLOOK_EVENT])
                    else:
                        self.assertEqual(self.outlook.writes, [])
                finally:
                    connection.close()

    def test_graph_payloads_through_sync_service(self):
        adapter = OutlookCalendar("client-id", "consumers", "windows-source", "windows-receiver")
        adapter._request = Mock(side_effect=[
            {"value": [{
                "id": "window1", "subject": "Windows 全天", "isAllDay": True,
                "type": "singleInstance", "originalStartTimeZone": "UTC",
                "start": {"dateTime": "2026-12-01T00:00:00", "timeZone": "UTC"},
                "end": {"dateTime": "2026-12-02T00:00:00", "timeZone": "UTC"},
            }]},
            {"id": "outlook-mirror"},
        ])
        result = CalendarSync(adapter, self.path).sync(self.request)
        self.assertEqual(result["events"], [{
            "id": "window1", "title": "Windows 全天", "all_day": True,
            "start": "2026-12-01", "end": "2026-12-02",
        }])
        method, path, payload = adapter._request.call_args.args
        self.assertEqual((method, path), ("POST", "/me/calendars/windows-receiver/events"))
        self.assertEqual(payload["subject"], ANDROID_EVENT["title"])
        self.assertEqual(payload["start"], {"dateTime": "2026-12-01T00:00:00", "timeZone": "China Standard Time"})
        self.assertEqual(payload["end"], {"dateTime": "2026-12-02T00:00:00", "timeZone": "China Standard Time"})


if __name__ == "__main__":
    unittest.main()
