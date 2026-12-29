"""Exercise the shared calendar, assistant tools and phone gateway over HTTP."""
import importlib.util
import json
import tempfile
import threading
import unittest
from urllib import error, request


READY = all(importlib.util.find_spec(m) for m in ("radicale", "icalendar"))


@unittest.skipUnless(READY, "需要 Radicale 和 icalendar")
class ToolsHTTPTest(unittest.TestCase):
    def setUp(self):
        from pace.mobile import make_server
        from pace.sync import host

        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.host = host(self.tmp.name, 0)
        self.calendar, self.password = self.host.__enter__()
        self.addCleanup(self.host.__exit__, None, None, None)
        self.server = make_server(self.calendar, "127.0.0.1", 0, "secret")
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.stop_server)
        self.base = "http://127.0.0.1:%d" % self.server.server_port
        self.opener = request.build_opener(request.ProxyHandler({}))

    def stop_server(self):
        self.server.shutdown()
        self.thread.join()
        self.server.server_close()

    def post(self, path, data, token="secret"):
        headers = {"Content-Type": "application/json"}
        if token is not None:
            headers["Authorization"] = "Bearer " + token
        req = request.Request(self.base + path, data=json.dumps(data).encode(), headers=headers)
        try:
            with self.opener.open(req, timeout=10) as response:
                return response.status, json.load(response)
        except error.HTTPError as exc:
            return exc.code, None

    def test_preview_confirm_replay_sync_and_delete(self):
        status, state = self.post("/tools/list_items", {})
        self.assertEqual(status, 200)
        self.assertEqual(state["events"], [])
        revision = state["revision"]
        change = {"action": "add", "title": "评审", "start": "2027-01-21T09:00:00Z",
                  "end": "2027-01-21T10:00:00Z", "source": "21 日评审"}
        status, preview = self.post("/tools/preview_changes",
                                    {"revision": revision, "changes": [change]})
        self.assertEqual(status, 200)
        self.assertEqual(len(preview["rows"]), 1)
        self.assertEqual(len(preview["editable"]), 1)
        self.assertEqual(self.calendar.get()["events"], [])
        commit = {"revision": revision, "ticket": preview["ticket"], "ids": preview["editable"]}
        status, receipt = self.post("/tools/commit_changes", commit)
        self.assertEqual(status, 200)
        self.assertFalse(receipt["replayed"])
        self.assertEqual(len(receipt["results"]), 1)
        status, replay = self.post("/tools/commit_changes", commit)
        self.assertEqual(status, 200)
        self.assertTrue(replay["replayed"])
        self.assertEqual(len(self.calendar.get()["events"]), 1)
        status, _ = self.post("/tools/preview_changes", {"revision": revision, "changes": [change]})
        self.assertEqual(status, 409)
        status, _ = self.post("/tools/list_items", {}, token=None)
        self.assertEqual(status, 401)
        status, sync = self.post("/sync", {"device": "phone", "events": [], "receive": True})
        self.assertEqual(status, 200)
        self.assertEqual(len(sync["incoming"]), 1)
        item = sync["incoming"][0]
        state = self.calendar.get()
        self.assertEqual(item["uid"], state["events"][0]["uid"])
        self.calendar.change(state["revision"], state["events"][0], "delete")
        item["id"] = "1:2"
        status, sync = self.post("/sync", {"device": "phone", "events": [item], "receive": True})
        self.assertEqual(status, 200)
        self.assertEqual(sync["deleted"], ["1:2"])

    def test_task_metadata_versioned_phone_delete(self):
        status, state = self.post("/tools/list_items", {})
        self.assertEqual(status, 200)
        change = {"action": "add", "type": "task", "title": "提交材料",
                  "start": "2027-01-21T09:00:00Z", "end": "2027-01-21T09:00:00Z",
                  "source": "21 日提交材料", "completed": False, "reminder_minutes": 60}
        status, preview = self.post("/tools/preview_changes",
                                    {"revision": state["revision"], "changes": [change]})
        self.assertEqual(status, 200)
        status, _ = self.post("/tools/commit_changes",
                              {"revision": state["revision"], "ticket": preview["ticket"],
                               "ids": preview["editable"]})
        self.assertEqual(status, 200)
        status, window = self.post("/tools/list_items",
                                   {"start": "2027-01-21T00:00:00Z",
                                    "end": "2027-01-22T00:00:00Z"})
        self.assertEqual(status, 200)
        self.assertEqual(len(window["events"]), 1)
        event = window["events"][0]
        self.assertEqual((event["type"], event["completed"], event["reminder_minutes"]),
                         ("task", False, 60))
        status, outside = self.post("/tools/list_items",
                                    {"start": "2027-01-22T00:00:00Z",
                                     "end": "2027-01-23T00:00:00Z"})
        self.assertEqual(status, 200)
        self.assertEqual(outside["events"], [])
        status, sync = self.post("/sync", {"device": "phone", "events": [], "receive": True})
        self.assertEqual(status, 200)
        (incoming,) = sync["incoming"]
        self.assertEqual(incoming["uid"], event["uid"])
        self.assertEqual((incoming["type"], incoming["completed"], incoming["reminder_minutes"]),
                         ("task", False, 60))
        self.assertTrue(incoming["delete_version"])
        phone_event = {k: incoming[k] for k in ("uid", "title", "start", "end", "base")}
        phone_event["id"] = "1:2"
        stale_deletion = {k: phone_event[k] for k in ("id", "uid", "base")}
        stale_deletion["delete_version"] = incoming["delete_version"]
        moved = dict(change, action="move", uid=event["uid"], completed=True,
                     reminder_minutes=None, source="已完成，无需提醒")
        status, preview = self.post("/tools/preview_changes",
                                    {"revision": window["revision"], "changes": [moved]})
        self.assertEqual(status, 200)
        status, _ = self.post("/tools/commit_changes",
                              {"revision": window["revision"], "ticket": preview["ticket"],
                               "ids": preview["editable"]})
        self.assertEqual(status, 200)
        status, conflict = self.post("/sync", {"device": "phone", "events": [],
                                               "deletions": [stale_deletion], "receive": True})
        self.assertEqual(status, 200)
        self.assertIn("1:2", conflict["conflicts"])
        self.assertEqual(conflict["restore_deletions"], ["1:2"])
        self.assertTrue(conflict["incoming"][0]["completed"])
        self.assertEqual(len(self.calendar.get()["events"]), 1)
        status, sync = self.post("/sync", {"device": "phone", "events": [phone_event],
                                           "receive": True})
        self.assertEqual(status, 200)
        (updated,) = sync["events"]
        self.assertEqual(updated["id"], "1:2")
        self.assertEqual((updated["type"], updated["completed"], updated["reminder_minutes"]),
                         ("task", True, None))
        self.assertNotEqual(updated["delete_version"], stale_deletion["delete_version"])
        deletion = {"id": "1:2", "uid": event["uid"], "base": updated["base"],
                    "delete_version": updated["delete_version"]}
        payload = {"device": "phone", "events": [], "deletions": [deletion], "receive": True}
        status, sync = self.post("/sync", payload)
        self.assertEqual(status, 200)
        self.assertIn("1:2", sync["acknowledged_deletions"])
        self.assertEqual(self.calendar.get()["events"], [])
        status, sync = self.post("/sync", payload)
        self.assertEqual(status, 200)
        self.assertIn("1:2", sync["acknowledged_deletions"])
        self.assertEqual(self.calendar.get()["events"], [])

    def test_app_delete_gateway_delivers_phone_removal(self):
        from pace.dav import SharedCalendar
        peer = SharedCalendar('127.0.0.1', self.calendar.port, self.password)
        event = dict(uid='manual@pace.local', title='演示', start='2027-01-21T09:00:00Z',
                     end='2027-01-21T10:00:00Z', all_day=False)
        before = peer.get()
        current = peer.change(before['revision'], event, 'add')
        _, sync = self.post('/sync', {'device': 'phone', 'events': [], 'receive': True})
        row = sync['incoming'][0]
        row['id'] = '1:2'
        status, _ = self.post('/items/delete', {'uid': event['uid'], 'revision': before['revision']})
        self.assertEqual(status, 409)
        self.assertEqual(len(peer.get()['events']), 1)
        status, _ = self.post('/items/delete', {'uid': event['uid'], 'revision': current['revision'], 'extra': 1})
        self.assertEqual(status, 400)
        status, _ = self.post('/items/delete', {'uid': 'other@pace.mobile', 'revision': current['revision']})
        self.assertEqual(status, 400)
        status, result = self.post('/items/delete', {'uid': event['uid'], 'revision': current['revision']})
        self.assertEqual(status, 200)
        self.assertTrue(result['deleted'])
        self.assertEqual(peer.get()['events'], [])
        status, sync = self.post('/sync', {'device': 'phone', 'events': [row], 'receive': True})
        self.assertEqual(status, 200)
        self.assertEqual(sync['deleted'], ['1:2'])


    def test_phone_completion_survives_retry_and_rejects_stale_or_foreign_version(self):
        task = dict(uid="quote@pace.local", type="task", completed=False, title="提交报价",
                    start="2027-01-25T06:00:00Z", end="2027-01-25T06:00:00Z",
                    all_day=False, reminder_minutes=0)
        state = self.calendar.change(self.calendar.get()["revision"], task, "add")
        _, sync = self.post("/sync", dict(device="alpha", events=[], receive=True))
        mirror = sync["incoming"][0]
        row = {k: mirror[k] for k in ("uid", "title", "start", "end", "base")}
        row.update(id="2:5", complete_version=mirror["delete_version"])
        _, foreign = self.post("/sync", dict(device="beta", events=[row], receive=True))
        self.assertEqual(foreign["conflicts"], ["2:5"])
        self.assertFalse(self.calendar.get()["events"][0]["completed"])
        self.calendar.change(state["revision"], dict(task, reminder_minutes=20), "move")
        payload = dict(device="alpha", events=[row], receive=True)
        _, stale = self.post("/sync", payload)
        self.assertEqual(stale["conflicts"], ["2:5"])
        self.assertFalse(stale["events"][0]["completed"])
        row["complete_version"] = stale["events"][0]["delete_version"]
        _, applied = self.post("/sync", payload)
        self.assertTrue(applied["events"][0]["completed"])
        current = self.calendar.get()
        self.assertEqual(current["events"], [dict(task, completed=True, reminder_minutes=20)])
        _, retry = self.post("/sync", payload)
        self.assertEqual(retry["conflicts"], [])
        self.assertEqual(self.calendar.get()["revision"], current["revision"])


if __name__ == "__main__":
    unittest.main()
