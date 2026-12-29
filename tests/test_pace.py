"""python -m unittest -v；不依赖网络、模型或真实账号。"""

import io
import json
import tempfile
import unittest
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace
from pace.engine import preview, project, conflicts, describe
from pace.store import Store, Conflict
from pace.server import Handler


class TestPace(unittest.TestCase):
    def setUp(self):
        self.db = Store()
        self.addCleanup(self.db.close)
        self.a = self.db.get("A")
        self.msg = self.a["notice"]
        self.brief = (
            "第2组答辩由12月24日19:00改到12月23日19:00。第3组答辩调到12月24日20:00。"
            "各组请在12月22日21:00前提交答辩PPT。项目报告仍于12月25日22:00截止。"
        )

    def check(self, txt, role="第2组"):
        return preview(self.a, txt, role)

    def propose(self):
        return self.db.propose("A", self.msg, "第2组", self.a["revision"])

    def test_samples_and_replay(self):
        for c in ("A", "B"):
            a = self.db.get(c)
            p = self.db.propose(c, a["notice"], a["role"], a["revision"])
            self.assertEqual(a, self.db.get(c))
            self.assertCountEqual([r["kind"] for r in p["rows"]], ["move", "add", "ignore", "same"])
            self.assertEqual([x["minutes"] for x in p["conflicts"]], [30])
            r = self.db.apply(c, p["ticket"], p["editable"])
            self.assertEqual((r["added"], r["moved"], r["count"]), (1, 1, 4))
            b = self.db.get(c)
            self.assertEqual(len(b["events"]), 4)
            self.assertTrue(
                set(e["uid"] for e in a["events"]) <= set(e["uid"] for e in b["events"])
            )
            self.assertEqual(preview(b, a["notice"], a["role"])["editable"], [])
            self.assertEqual(len(b["conflicts"]), 1)

    def test_no_end_keeps_original_duration(self):
        p = self.check(self.brief)
        self.assertEqual(describe(p["rows"][0]["after"]), "12/23 19:00–19:30")
        self.assertIn("沿用", p["rows"][0]["reason"])
        self.assertEqual(p["editable"], [0, 2])

    def test_changed_to_boundary(self):
        text = self.msg.replace("23 日 19:00–19:30", "23 日 20:00–20:30")
        self.assertEqual(self.check(text)["conflicts"], [])

    def test_overlap_15(self):
        self.assertEqual(
            self.check(self.brief.replace("23日19:00", "23日19:45"))["conflicts"][0]["minutes"], 15
        )

    def test_invalid_ambiguous_or_old(self):
        for phrase in [
            "2月30日19:00",
            "12月23日25:00",
            "另行通知",
            "下周三晚七点",
            "12月23日19:00-18:30",
        ]:
            r = self.check("第2组答辩由12月24日19:00改到" + phrase)
            self.assertEqual(r["rows"][0]["kind"], "review", phrase)
        self.assertEqual(self.check("第2组答辩从12月24日19:20改到12月23日19:30")["editable"], [])
        self.assertEqual(self.check("第2组答辩调到12月23日19:30")["editable"], [])

    def test_new_course_and_order(self):
        next(e for e in self.a["events"] if "答辩" in e["title"])["title"] = "第六组彩排"
        p = self.check(
            "请在12月22日14:10前上传海报。第6组彩排从12月24日19:00调整至12月23日18:23—18:47。",
            "第6组",
        )
        self.assertEqual(p["editable"], [0, 1])
        self.assertEqual(p["conflicts"][0]["minutes"], 17)
        self.assertEqual(p["rows"][0]["title"], "海报截止")

    def test_identity_and_scope(self):
        self.assertEqual(self.check(self.brief, "第3组")["rows"][0]["kind"], "ignore")
        self.assertEqual(self.check(self.brief, "")["rows"][0]["kind"], "review")
        self.assertEqual(self.check(self.msg.replace("项目管理", "光学"))["editable"], [])
        self.assertEqual(self.check(self.brief.replace("第2组", "第二组"))["editable"], [0, 2])

    def test_no_guessing_duplicate_or_missing(self):
        event = next(e for e in self.a["events"] if "答辩" in e["title"])
        self.a["events"].append(dict(event, uid="copy"))
        self.assertEqual(self.check(self.msg)["rows"][0]["kind"], "review")
        self.assertEqual(
            self.check(self.msg.replace("组答辩", "组展示"))["rows"][0]["kind"], "review"
        )

    def test_contradiction_and_phrasing(self):
        one = "请在12月22日14:30前提交小结。"
        self.assertEqual(self.check(one + one)["editable"], [0])
        self.assertEqual(self.check(one + one.replace("14:30", "18:30"))["editable"], [])
        for txt in [
            one + "更正，时间另行通知。",
            "12月25日22:00截止",
            "无需在12月22日14:30前提交小结。",
        ]:
            self.assertEqual(self.check(txt)["editable"], [], txt)

    def test_partial_commit_and_tampering(self):
        p = self.propose()
        with self.assertRaises(ValueError):
            self.db.apply("A", p["ticket"], [0, 1])
        self.assertEqual(self.a, self.db.get("A"))
        p["rows"][0]["after"]["title"] = "tamper"
        self.db.apply("A", p["ticket"], [0])
        self.assertNotIn("tamper", json.dumps(self.db.get("A")))
        self.assertEqual(len(self.db.get("A")["events"]), 3)
        with self.assertRaises(Conflict):
            self.db.apply("A", p["ticket"], [2])

    def test_same_commit_many_requests(self):
        p = self.propose()
        with ThreadPoolExecutor(max_workers=4) as pool:
            result = list(
                pool.map(lambda _: self.db.apply("A", p["ticket"], p["editable"]), range(8))
            )
        self.assertEqual(sum(not r["replayed"] for r in result), 1)
        self.assertEqual(len(self.db.get("A")["events"]), 4)

    def test_old_preview_after_reset(self):
        p = self.propose()
        self.db.reset("A")
        with self.assertRaises(Conflict):
            self.db.apply("A", p["ticket"], p["editable"])

    def test_obsolete_and_restart(self):
        with tempfile.TemporaryDirectory() as td:
            db = Path(td) / "test.sqlite"
            a, b = Store(db), Store(db)
            try:
                v = a.get("A")["revision"]
                x, y = [k.propose("A", self.brief, "第2组", v) for k in (a, b)]
                a.apply("A", x["ticket"], [0, 2])
                with self.assertRaises(Conflict):
                    b.apply("A", y["ticket"], [0, 2])
                self.assertEqual(len(b.get("A")["events"]), 4)
            finally:
                a.close()
                b.close()
            reopened = Store(db)
            try:
                self.assertTrue(reopened.apply("A", x["ticket"], [0, 2])["replayed"])
            finally:
                reopened.close()

    def request(self, op="", obj=None, pin="local"):
        # 对处理器输入真实 HTTP 字节，不接触套接字。
        body = json.dumps(obj, ensure_ascii=False).encode() if obj is not None else b""
        req = (
            f"{'POST' if obj is not None else 'GET'} /v1/A{op} HTTP/1.1\r\n"
            f"Host: localhost\r\nAuthorization: Bearer {pin}\r\nContent-Length: {len(body)}\r\n"
            "Content-Type: application/json\r\nConnection: close\r\n\r\n"
        ).encode() + body
        out = io.BytesIO()
        sock = SimpleNamespace(makefile=lambda *args: io.BytesIO(req), sendall=out.write)
        Handler(sock, ("127.0.0.1", 1), SimpleNamespace(pin="local", store=self.db))
        h, b = out.getvalue().split(b"\r\n\r\n", 1)
        return int(h.split()[1]), json.loads(b)

    def test_http_contract_in_memory(self):
        self.assertEqual(self.request(pin="wrong")[0], 401)
        status, a = self.request()
        self.assertEqual(status, 200)
        inputs = {"revision": a["revision"], "notice": self.brief, "role": "第2组"}
        status, p = self.request("/preview", inputs)
        self.assertEqual(status, 200)
        commit = {"ticket": p["ticket"], "ids": p["editable"]}
        self.assertEqual(self.request("/commit", dict(commit, events=[]))[0], 400)
        self.assertEqual(self.request("/commit", commit)[1]["count"], 4)
        self.assertEqual(self.request("/preview", inputs)[0], 409)
        self.assertTrue(self.request("/commit", commit)[1]["replayed"])
        self.assertEqual(len(self.request()[1]["events"]), 4)


if __name__ == "__main__":
    unittest.main()
