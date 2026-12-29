import threading
import unittest
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from pace.mobile import make_server, reconcile


class Calendar:
    def __init__(self):
        self.events = []

    def get(self):
        return {"revision": "r", "events": [dict(e) for e in self.events]}

    def change(self, revision, event, action):
        if action == "add":
            self.events.append(dict(event))
        else:
            self.events = [dict(event) if e["uid"] == event["uid"] else e for e in self.events]
        return self.get()


class MobileTest(unittest.TestCase):
    def test_mirror_delete_requires_verified_matching_snapshot(self):
        cal = Calendar()
        original = dict(uid="desktop", title="例会", start="2027-01-01T08:00:00Z",
                        end="2027-01-01T09:00:00Z", all_day=False)
        cal.events.append(original)
        mirror = dict(reconcile(cal, "phone", [], True)["incoming"][0], id="1:2")
        cal.events.clear()
        self.assertEqual(reconcile(cal, "phone", [mirror])["deleted"], [])
        cal.deleted_events = {"desktop": original}
        self.assertEqual(reconcile(cal, "phone", [mirror])["deleted"], ["1:2"])
        for changed in [dict(mirror, title="手机修改"), dict(mirror, base="a" * 64)]:
            self.assertEqual(reconcile(cal, "phone", [changed])["deleted"], [])
        cal.deleted_events["desktop"] = dict(original, title="电脑修改后删除")
        self.assertEqual(reconcile(cal, "phone", [mirror])["deleted"], [])

    def test_incoming_and_reverse_update(self):
        cal = Calendar()
        cal.events.append(dict(uid="desktop-event", title="Desktop",
                               start="2026-12-18T11:00:00Z",
                               end="2026-12-18T12:00:00Z", all_day=False))
        self.assertEqual(reconcile(cal, "phone", [])["incoming"], [])
        incoming = reconcile(cal, "phone", [], True)["incoming"][0]
        event = dict(incoming, id="phone-row")
        event["title"] = "Edited on phone"
        result = reconcile(cal, "phone", [event], True)
        self.assertEqual(cal.events[0]["title"], "Edited on phone")
        self.assertEqual(result["incoming"], [])
        event.update(title="Edited on phone", base=result["events"][0]["base"])
        cal.events[0]["title"] = "Edited on desktop"
        self.assertEqual(reconcile(cal, "phone", [event])["events"][0]["title"], "Edited on desktop")
        cal.events.clear()
        self.assertEqual(reconcile(cal, "phone", [event])["missing"], ["phone-row"])

    def test_imported_identity_requires_base_and_cannot_target_phone_mapping(self):
        cal = Calendar()
        event = dict(id="1", uid="other@pace.mobile", title="A",
                     start="2026-12-18T11:00:00Z", end="2026-12-18T12:00:00Z", base="a" * 64)
        with self.assertRaises(ValueError):
            reconcile(cal, "phone", [event])
        event.update(uid="desktop", base="")
        with self.assertRaises(ValueError):
            reconcile(cal, "phone", [event])

    def test_reconcile(self):
        cal = Calendar()
        event = dict(id="1", title="A", start="2026-12-18T11:00:00Z",
                     end="2026-12-18T12:00:00Z", base="")
        first = reconcile(cal, "phone", [event])["events"][0]
        event["base"] = first["base"]
        reconcile(cal, "phone", [event])
        self.assertEqual(len(cal.events), 1)
        cal.events[0]["title"] = "B"
        remote = reconcile(cal, "phone", [event])["events"][0]
        self.assertEqual(remote["title"], "B")
        event.update(title="B", base=remote["base"])
        event["title"] = "C"
        updated = reconcile(cal, "phone", [event])["events"][0]
        self.assertEqual(cal.events[0]["title"], "C")
        event.update(base=updated["base"], title="D")
        cal.events[0]["title"] = "E"
        self.assertEqual(reconcile(cal, "phone", [event])["conflicts"], ["1"])
        cal.events.clear()
        self.assertEqual(reconcile(cal, "phone", [event])["missing"], ["1"])

    def test_http_authorization(self):
        server = make_server(Calendar(), "127.0.0.1", 0, "secret")
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            request = Request(f"http://127.0.0.1:{server.server_port}/sync",
                              data=b'{"device":"a","events":[]}', method="POST")
            with self.assertRaises(HTTPError) as error:
                urlopen(request)
            self.assertEqual(error.exception.code, 401)
            request.add_header("Authorization", "Bearer secret")
            with urlopen(request) as response:
                self.assertEqual(response.status, 200)
        finally:
            server.shutdown()
            server.server_close()
            thread.join()
