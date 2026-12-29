"""Run with the sync dependencies and python-caldav on a loopback-capable host."""

import importlib.util
import os
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

from pace.store import Conflict

READY = all(importlib.util.find_spec(m) for m in ("radicale", "icalendar", "caldav"))


@unittest.skipUnless(READY, "需要同步依赖和独立的 caldav 客户端")
class SyncIntegration(unittest.TestCase):
    def setUp(self):
        import caldav
        from pace.sync import host

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = tmp.name
        self.service = host(self.tmp, 0)
        self.calendar, self.password = self.service.__enter__()
        self.addCleanup(self.service.__exit__, None, None, None)
        self.url = f"http://127.0.0.1:{self.calendar.port}/"
        self.client = caldav.DAVClient(url=self.url, username="pace", password=self.password)
        self.addCleanup(self.client.close)
        (self.remote,) = self.client.principal().calendars()

    def test_calendar_scope_survives_reopen_but_not_replacement(self):
        from pace.agent_tools import AgentTools
        from pace.dav import SharedCalendar, PATH
        from pace.sync import host

        tools = AgentTools(self.calendar)
        before = tools.list_items()
        self.assertRegex(before['calendar_id'], '^[0-9a-f]{32}$')
        self.assertNotIn(self.password, str(before))
        peer = SharedCalendar('127.0.0.1', self.calendar.port, self.password)
        self.assertEqual(peer.get()['calendar_id'], before['calendar_id'])
        with tempfile.TemporaryDirectory() as folder:
            with host(folder, 0) as (other, _):
                original = other.get()
                self.assertNotEqual(original['calendar_id'], before['calendar_id'])
                self.assertNotEqual(original['revision'], before['revision'])
            with host(folder, 0) as (again, _):
                self.assertEqual(again.get()['calendar_id'], original['calendar_id'])
        change = dict(action='add', title='检查图纸', source='本机测试',
                      start='2027-03-01T01:00:00Z', end='2027-03-01T02:00:00Z')
        proposal = tools.preview_changes(before['revision'], [change])
        self.calendar.request('DELETE', PATH)
        self.calendar.provision()
        after = tools.list_items()
        self.assertNotEqual(after['calendar_id'], before['calendar_id'])
        self.assertNotEqual(after['revision'], before['revision'])
        with self.assertRaises(Conflict):
            tools.commit_changes(proposal['ticket'], before['revision'], [0])
        self.assertEqual(tools.list_items()['events'], [])

    def test_independent_client(self):
        from pace.dav import new_event

        start = datetime(2026, 12, 24, 11, tzinfo=timezone.utc)
        self.remote.save_event(
            dtstart=start, dtend=start + timedelta(hours=1), summary="实验讨论", location="六教"
        )
        state = self.calendar.get()
        (event,) = state["events"]
        self.assertEqual(event["title"], "实验讨论")
        edit = dict(event, title="项目讨论", start="2026-12-24T11:20:00Z")
        state = self.calendar.change(state["revision"], edit, "move")
        (back,) = self.remote.events()
        obj = back.icalendar_instance.walk("VEVENT")[0]
        self.assertEqual(str(obj["UID"]), event["uid"])
        self.assertEqual(str(obj["LOCATION"]), "六教")
        self.assertEqual(str(obj["SUMMARY"]), "项目讨论")
        self.assertEqual(obj.decoded("DTSTART"), start + timedelta(minutes=20))
        obj["SUMMARY"] = "改回后的讨论"
        obj["DTSTART"].dt = start + timedelta(minutes=40)
        back.save()
        changed = self.calendar.get()
        self.assertEqual(
            changed["events"], [dict(edit, title="改回后的讨论", start="2026-12-24T11:40:00Z")]
        )
        with self.assertRaises(Conflict):
            self.calendar.change(state["revision"], edit, "move")
        back.delete()
        self.assertEqual(self.calendar.get()["events"], [])
        with self.assertRaises(Conflict):
            self.calendar.change(state["revision"], edit, "move")
        fresh = new_event("新建测试", start, start + timedelta(minutes=30))
        state = self.calendar.change(self.calendar.get()["revision"], fresh, "add")
        (again,) = self.remote.events()
        self.assertEqual(str(again.icalendar_instance.walk("VEVENT")[0]["UID"]), fresh["uid"])
        self.calendar.change(state["revision"], fresh, "delete")
        self.assertEqual(len(self.remote.events()), 0)

    def test_two_desktops(self):
        from pace.dav import SharedCalendar, new_event

        peer = SharedCalendar("127.0.0.1", self.calendar.port, self.password)
        start = datetime(2026, 12, 23, 12, tzinfo=timezone.utc)
        event = new_event("联调", start, start + timedelta(hours=1))
        original = self.calendar.change(self.calendar.get()["revision"], event, "add")
        self.assertEqual(peer.get(), original)
        revised = peer.change(original["revision"], dict(event, title="小组联调"), "move")
        self.assertEqual(self.calendar.get(), revised)
        self.calendar.change(revised["revision"], revised["events"][0], "delete")
        self.assertEqual(peer.get()["events"], [])

    def test_notice_and_stale_writer(self):
        a = self.calendar.seed()
        _, stale = self.calendar.snapshot()
        p = self.calendar.propose("A", a["notice"], a["role"], a["revision"])
        result = self.calendar.apply("A", p["ticket"], p["editable"])
        self.assertEqual((result["added"], result["moved"], len(self.remote.events())), (1, 1, 4))
        with self.assertRaises(Conflict):
            self.calendar.write(stale, p["rows"][0]["before"], "move")
        with self.assertRaises(Conflict):
            self.calendar.write(stale, p["rows"][0]["before"], "delete")
        with self.assertRaises(Conflict):
            self.calendar.apply("A", p["ticket"], p["editable"])
        now = self.calendar.get()
        self.assertEqual(now["conflicts"][0]["minutes"], 30)
        self.assertFalse(
            self.calendar.propose("A", a["notice"], a["role"], now["revision"])["editable"]
        )
        with self.assertRaises(ValueError):
            self.calendar.seed()

    def test_restart_and_auth(self):
        from pace.sync import host
        from pace.dav import SharedCalendar, Unavailable

        with tempfile.TemporaryDirectory() as directory:
            with host(directory, 0) as (one, secret):
                original = one.seed()
            with host(directory, 0) as (two, secret2):
                self.assertEqual(secret, secret2)
                self.assertEqual(two.get()["events"], original["events"])
                with self.assertRaises(Unavailable):
                    SharedCalendar("127.0.0.1", two.port, "bad").get()

    @unittest.skipUnless(os.environ.get("PACE_WINDOW_TEST"), "需要可用的 Tk 显示环境")
    def test_desktop(self):
        from pace.syncdesk import SyncDesktop
        import tkinter as tk

        self.calendar.seed()
        root = tk.Tk()
        root.withdraw()
        self.addCleanup(root.destroy)
        ui = SyncDesktop(root, self.calendar, (["http://127.0.0.1/"], self.password))
        root.update()
        self.addCleanup(lambda: root.after_cancel(ui.tick))
        self.assertEqual(ui.selected(), [0, 2])
        ui.save()
        self.assertEqual(len(self.remote.events()), 4)
        self.remote.events()[0].delete()
        root.after_cancel(ui.tick)
        ui.poll()
        self.assertEqual(len(ui.state["events"]), 3)
        self.assertIsNone(ui.p)
        ui.editor()
        window = next(c for c in root.winfo_children() if isinstance(c, tk.Toplevel))
        (box,) = window.winfo_children()
        title = next(c for c in box.winfo_children() if isinstance(c, tk.Entry))
        title.insert(0, "窗口新建")
        save = next(c for c in box.winfo_children()[-1].winfo_children() if c["text"] == "保存")
        save.invoke()
        self.assertEqual(len(self.remote.events()), 4)
        self.assertIn("窗口新建", [e["title"] for e in ui.state["events"]])
