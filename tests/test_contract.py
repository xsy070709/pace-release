"""在不监听网络端口的情况下验证客户端序列化、HTTP 处理器与真实 SQLite 状态。"""

import io
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from urllib.error import HTTPError
from urllib.parse import urlsplit

from calendar_sync.ics import parse_ics, IcsError
from pace.phone import Client
from pace.server import Handler
from pace.smoke import exercise
from pace.store import ROOT, Store, load_sample, Conflict


class MemoryTransport:
    def __init__(self, db):
        self.server = SimpleNamespace(pin="pair", store=db)

    def open(self, request, timeout):
        path = urlsplit(request.full_url).path
        body = request.data or b""
        headers = "".join(f"{k}: {v}\r\n" for k, v in request.header_items())
        buf = (
            f"{request.get_method()} {path} HTTP/1.1\r\nHost: localhost\r\n{headers}"
            f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n"
        ).encode() + body
        out = io.BytesIO()
        sock = SimpleNamespace(makefile=lambda *args: io.BytesIO(buf), sendall=out.write)
        Handler(sock, ("127.0.0.1", 1), self.server)
        h, content = out.getvalue().split(b"\r\n\r\n", 1)
        status = int(h.split()[1])
        if status >= 400:
            raise HTTPError(request.full_url, status, "error", {}, io.BytesIO(content))
        return io.BytesIO(content)


class ApiTest(unittest.TestCase):
    def setUp(self):
        self.db = Store()
        self.addCleanup(self.db.close)

    def api(self, c):
        client = Client("127.0.0.1", "pair", c)
        client.session = MemoryTransport(self.db)
        return client

    def test_two_clients_both_cases(self):
        for c in ("A", "B"):
            self.assertEqual(exercise(self.api(c), self.api(c)), self.db.samples[c]["name"])

    def test_selection_is_read_only(self):
        api = self.api("A")
        state = api.state()
        proposal = api.preview(state, state["notice"])
        for ids, count, clashes in [([], 3, 0), ([0], 3, 1), ([2], 4, 0), ([0, 2], 4, 1)]:
            reply = api.selection(proposal, ids)
            self.assertEqual((reply["result_count"], len(reply["conflicts"])), (count, clashes))
            self.assertEqual(api.state(), state)
        for ids in ([1], [3], [0, 0], [True], ["0"], [-1]):
            with self.assertRaisesRegex(ValueError, "400"):
                api.selection(proposal, ids)
        with self.assertRaisesRegex(ValueError, "400"):
            api.commit(proposal, [])
        with self.assertRaisesRegex(ValueError, "409"):
            self.api("B").selection(proposal, [0])
        api.commit(proposal, [2])
        with self.assertRaisesRegex(ValueError, "409"):
            api.selection(proposal, [0])

    def test_calendar_isolation(self):
        a = self.api("A")
        b = self.api("B")
        snap = b.state()
        state = a.state()
        p = a.preview(state, state["notice"])
        a.commit(p, p["editable"])
        self.assertEqual(snap, b.state())
        with self.assertRaisesRegex(ValueError, "409"):
            b.commit(p, p["editable"])

    def test_expired_ticket(self):
        state = self.db.get("A")

        def propose():
            return self.db.propose("A", state["notice"], state["role"], state["revision"])

        oldest = propose()
        for _ in range(100):
            propose()
        with self.assertRaises(Conflict):
            self.db.apply("A", oldest["ticket"], oldest["editable"])
        self.assertEqual(state, self.db.get("A"))


class CalendarImportTest(unittest.TestCase):
    def test_initial_calendar_source(self):
        for tag in ("a", "b"):
            name = ROOT / "fixtures" / f"notice-{tag}.json"
            self.assertNotIn("events", json.loads(name.read_text(encoding="utf8")))
            self.assertEqual(
                load_sample(name)["events"], parse_ics(name.with_suffix(".ics").read_bytes())
            )

    def test_import_timezone_and_date(self):
        events = parse_ics((ROOT / "fixtures/basic-multiple-events.ics").read_bytes())
        self.assertEqual(len(events), 2)
        self.assertEqual(events[0]["start"], "2026-11-23T01:00:00Z")
        self.assertTrue(events[1]["all_day"])
        self.assertEqual(events[1]["end"], "2026-11-25")
        timed = parse_ics((ROOT / "fixtures/chinese-timezone.ics").read_bytes())
        self.assertEqual(timed[0]["start"], "2026-11-23T01:00:00Z")

    def test_reject_bad_import(self):
        for fixture in ("duplicate-uid", "invalid-calendar-date", "mixed-valid-invalid"):
            with self.subTest(fixture=fixture), self.assertRaises(IcsError):
                parse_ics((ROOT / "fixtures" / (fixture + ".ics")).read_bytes())

    def test_custom_calendar(self):
        with tempfile.TemporaryDirectory() as td:
            config = Path(td) / "session.json"
            config.write_bytes((ROOT / "fixtures/notice-a.json").read_bytes())
            config.with_suffix(".ics").write_bytes(
                (ROOT / "fixtures/basic-multiple-events.ics").read_bytes()
            )
            store = Store(extra=config)
            try:
                self.assertEqual(len(store.get("C")["events"]), 2)
                self.assertEqual(len(store.get("A")["events"]), 3)
            finally:
                store.close()
