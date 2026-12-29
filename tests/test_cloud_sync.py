"""End-to-end sync protocol tests against the local HTTPS entry point."""

import base64
import json
import os
import shutil
import sqlite3
import ssl
import subprocess
import sys
import tempfile
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import HTTPSHandler, Request, build_opener

from pace.cloud import account, initialize


ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "deploy" / "cloud"


def mutation(record_id=None, *, base=0, title="note", text="body", op_id=None, deleted=False):
    return {
        "op_id": op_id or str(uuid.uuid4()),
        "kind": "note",
        "id": record_id or str(uuid.uuid4()),
        "base_version": base,
        "payload": None if deleted else {"title": title, "folder": 0, "rows": [{"text": text}]},
    }


@unittest.skipUnless(shutil.which("openssl"), "OpenSSL is needed to generate a test certificate")
class CloudSyncHTTPTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.db = Path(self.folder.name) / "cloud.sqlite3"
        self.cert = Path(self.folder.name) / "test.crt"
        self.key = Path(self.folder.name) / "test.key"
        config = Path(self.folder.name) / "openssl.cnf"
        config.write_text("[req]\ndistinguished_name = dn\n[dn]\n", encoding="ascii")
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-config", str(config),
            "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
            "-keyout", str(self.key), "-out", str(self.cert),
        ], check=True, capture_output=True)
        initialize(self.db)
        self.keys = {name: account(self.db, "create", name) for name in ("alice", "bob")}
        self.opener = build_opener(HTTPSHandler(context=ssl.create_default_context(cafile=str(self.cert))))
        self.server = None
        self.addCleanup(self.stop_server)
        self.start_server()
        self.alice1 = self.login("alice")
        self.alice2 = self.login("alice")
        self.bob = self.login("bob")

    def start_server(self):
        self.server = subprocess.Popen(
            [sys.executable, "-m", "deploy.cloud.local_https", "--port", "0",
             "--cert", str(self.cert), "--key", str(self.key)],
            cwd=ROOT, env={**os.environ, "PACE_CLOUD_DB": str(self.db)},
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        )
        line = self.server.stdout.readline().strip()
        self.assertTrue(line.startswith("PACE Cloud test server: https://"), line)
        self.url = line.split(": ", 1)[1]

    def stop_server(self):
        if self.server is not None:
            self.server.terminate()
            self.server.wait(timeout=10)
            self.server.stdout.close()
            self.server = None

    def request(self, method, path, *, token=None, basic=None, value=None):
        headers = {}
        if token is not None:
            headers["Authorization"] = f"Bearer {token}"
        if basic is not None:
            raw = f"{basic}:{self.keys[basic]}".encode("ascii")
            headers["Authorization"] = "Basic " + base64.b64encode(raw).decode("ascii")
        data = None
        if value is not None:
            data = json.dumps(value).encode("utf-8")
            headers["Content-Type"] = "application/json"
        request = Request(self.url + path, data=data, headers=headers, method=method)
        try:
            response = self.opener.open(request, timeout=10)
        except HTTPError as error:
            response = error
        with response:
            return response.status, json.load(response)

    def login(self, name):
        code, body = self.request("POST", "/v1/session", basic=name)
        self.assertEqual(code, 200, body)
        return body["token"]

    def page(self, token, cursor=None, limit=None):
        query = {}
        if cursor is not None:
            query["cursor"] = cursor
        if limit is not None:
            query["limit"] = limit
        path = "/v1/sync" + ("?" + urlencode(query) if query else "")
        return self.request("GET", path, token=token)

    def write(self, token, epoch, *mutations, floor=0):
        return self.request("POST", "/v1/sync", token=token,
                            value={"epoch": epoch, "receipt_floor": floor, "mutations": list(mutations)})

    def test_accounts_concurrent_writes_conflicts_and_tombstones(self):
        self.assertEqual(self.request("GET", "/v1/sync", basic="alice")[0], 401)
        epoch = self.page(self.alice1)[1]["epoch"]
        first = mutation(title="first")
        other = mutation(title="other")
        with ThreadPoolExecutor(max_workers=2) as pool:
            outcomes = list(pool.map(lambda args: self.write(*args),
                                     [(self.alice1, epoch, first), (self.alice2, epoch, other)]))
        self.assertEqual([code for code, _ in outcomes], [200, 200])
        self.assertTrue(all(result["results"][0]["status"] == "applied" for _, result in outcomes))
        self.assertEqual(self.page(self.bob)[1]["changes"], [])
        self.assertEqual(self.page(self.bob, self.page(self.alice1)[1]["cursor"])[0], 409)

        code, page = self.page(self.alice1, limit=1)
        self.assertEqual(code, 200, page)
        cursor = page["cursor"]
        fields = json.loads(base64.urlsafe_b64decode(cursor + "=" * (-len(cursor) % 4)))
        fields[2] = fields[3]
        modified = base64.urlsafe_b64encode(json.dumps(fields, separators=(",", ":")).encode()).decode().rstrip("=")
        self.assertEqual(self.page(self.alice1, modified), (409, {"error": "reset_required"}))

        left = mutation(first["id"], base=1, title="left")
        right = mutation(first["id"], base=1, title="right")
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda args: self.write(*args),
                                    [(self.alice1, epoch, left), (self.alice2, epoch, right)]))
        entries = [body["results"][0] for code, body in results if code == 200]
        self.assertEqual(sorted(item["status"] for item in entries), ["applied", "conflict"])
        conflict = next(item for item in entries if item["status"] == "conflict")
        self.assertEqual(conflict["record"]["version"], 2)
        self.assertNotIn("submitted", conflict)
        self.assertNotIn("payload", conflict["record"])
        independent = mutation(title="independent batch item")
        stale_batch_item = mutation(first["id"], base=1, title="stale batch item")
        code, batch = self.write(self.alice1, epoch, stale_batch_item, independent)
        self.assertEqual(code, 200, batch)
        self.assertEqual([item["status"] for item in batch["results"]], ["conflict", "applied"])
        deleted = mutation(first["id"], base=2, deleted=True)
        self.assertEqual(self.write(self.alice1, epoch, deleted)[1]["results"][0]["status"], "applied")
        stale = mutation(first["id"], base=2, title="stale")
        exact = mutation(first["id"], base=3, title="resurrect")
        for candidate in (stale, exact):
            entry = self.write(self.alice2, epoch, candidate)[1]["results"][0]
            self.assertEqual(entry["status"], "conflict")
            self.assertTrue(entry["record"]["deleted"])

    def test_replay_and_changed_operation_rolls_back_batch(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        original = mutation()
        code, response = self.write(self.alice1, epoch, original)
        self.assertEqual(code, 200, response)
        self.assertEqual(self.write(self.alice2, epoch, original), (code, response))
        unrelated = mutation(title="must roll back")
        changed = {**original, "payload": {"title": "changed", "folder": 0, "rows": [{"text": "body"}]}}
        code, response = self.write(self.alice2, epoch, unrelated, changed)
        self.assertEqual((code, response["error"]), (409, "operation_id_reused"))
        changes = self.page(self.alice1)[1]["changes"]
        self.assertNotIn(unrelated["id"], [item["id"] for item in changes])

        stale = mutation(original["id"], title="draft")
        code, conflict = self.write(self.alice2, epoch, stale)
        self.assertEqual(code, 200, conflict)
        self.assertEqual(conflict["results"][0]["status"], "conflict")
        latest = mutation(original["id"], base=1, title="edit")
        self.assertEqual(self.write(self.alice1, epoch, latest)[1]["results"][0]["status"], "applied")
        self.assertEqual(self.write(self.alice2, epoch, stale), (code, conflict))

    def test_replays_and_conflicts_do_not_disclose_superseded_content(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        original = {**mutation(), "kind": "memory", "payload": {"key": "topic", "value": "old-private-value"}}
        created = self.write(self.alice1, epoch, original)
        self.assertEqual(created[0], 200)
        self.assertNotIn("old-private-value", json.dumps(created[1]))
        conflict = {**original, "op_id": str(uuid.uuid4()), "payload": {"key": "topic", "value": "draft-private-value"}}
        conflict_result = self.write(self.alice2, epoch, conflict)
        self.assertEqual(conflict_result[1]["results"][0]["status"], "conflict")
        self.assertNotIn("private-value", json.dumps(conflict_result[1]))
        correction = {**original, "op_id": str(uuid.uuid4()), "base_version": 1,
                      "payload": {"key": "topic", "value": "corrected-private-value"}}
        self.assertEqual(self.write(self.alice1, epoch, correction)[0], 200)
        self.assertEqual(self.write(self.alice2, epoch, original), created)
        self.assertEqual(self.write(self.alice2, epoch, conflict), conflict_result)
        deletion = {**original, "op_id": str(uuid.uuid4()), "base_version": 2, "payload": None}
        self.assertEqual(self.write(self.alice1, epoch, deletion)[1]["results"][0]["status"], "applied")
        for old in (original, correction, conflict):
            code, response = self.write(self.alice2, epoch, old)
            self.assertEqual(code, 200)
            self.assertNotIn("private-value", json.dumps(response))
        record = self.page(self.alice2)[1]["changes"][0]
        self.assertTrue(record["deleted"])
        self.assertIsNone(record["payload"])

    def test_pagination_with_concurrent_write_and_legacy_snapshot(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        records = [mutation(title=str(i)) for i in range(3)]
        self.assertEqual(self.write(self.alice1, epoch, *records)[0], 200)
        code, page1 = self.page(self.alice2, limit=1)
        self.assertEqual(code, 200)
        self.assertTrue(page1["has_more"])
        later = mutation(title="later")
        self.assertEqual(self.write(self.alice1, epoch, later)[0], 200)
        collected = page1["changes"][:]
        page = page1
        while page["has_more"]:
            code, page = self.page(self.alice2, page["cursor"], limit=1)
            self.assertEqual(code, 200, page)
            collected.extend(page["changes"])
        self.assertEqual({item["id"] for item in collected}, {record["id"] for record in records})
        next_page = self.page(self.alice2, page["cursor"], limit=1)[1]
        self.assertEqual([item["id"] for item in next_page["changes"]], [later["id"]])
        code, previous = self.request("GET", "/v1/workspace", basic="alice")
        self.assertEqual(code, 200)
        snapshot = {"data": [], "projects": [], "countdowns": [], "seq": 0}
        self.assertEqual(self.request("PUT", "/v1/workspace", basic="alice",
                                      value={"revision": previous["revision"], "workspace": snapshot})[0], 200)
        self.assertEqual({item["id"] for item in self.page(self.alice1)[1]["changes"]},
                         {record["id"] for record in records + [later]})

    def test_optional_assistant_display_receipts_never_accept_tool_or_pending_state(self):
        _, page = self.page(self.alice1)
        self.assertEqual(page["assistant_history"], 1)
        info = dict(thread_id=str(uuid.uuid4()), thread_name="thread", position=1,
                    user="question", assistant="I have saved this.")

        def row(outcome):
            return {**mutation(), "kind": "assistant_turn", "payload": dict(info, calendar_write=outcome)}

        saved = dict(state="saved", editable_count=2, count=1)
        good = [row(saved), row(dict(saved, state="failed")),
                row(dict(state="not_written", editable_count=0, count=0))]
        self.assertEqual(self.write(self.alice1, page["epoch"], *good)[0], 200)
        self.assertEqual([record["payload"] for record in self.page(self.alice2)[1]["changes"]],
                         [record["payload"] for record in good])
        for bad in (None, "saved", dict(saved, count=True), dict(saved, count=0), dict(saved, count=3),
                    dict(saved, state="saving"), dict(saved, state="not_written", count=0),
                    dict(saved, token="private"), dict(saved, rows=[]), dict(saved, state=["saved"])):
            with self.subTest(value=bad):
                self.assertEqual(self.write(self.alice1, page["epoch"], row(bad))[0], 400)

    def test_display_workspace_receipt_excludes_device_ids_and_unrelated_text(self):
        epoch = self.page(self.alice1)[1]["epoch"]

        def row(proof, **extra):
            payload = dict(thread_id=str(uuid.uuid4()), thread_name="thread", position=1,
                           user="工作区操作", assistant="工作区回执", workspace_write=proof)
            return {**mutation(), "kind": "assistant_turn", "payload": {**payload, **extra}}

        proof = dict(entity="task", action="link", count=2)
        goods = [row(proof), row(dict(entity="note", action="append", count=1)),
                 row(dict(entity="countdown", action="delete", count=20)),
                 row(dict(entity="project", action="edit", count=1))]
        self.assertEqual(self.write(self.alice1, epoch, *goods)[0], 200)
        self.assertEqual([r["payload"] for r in self.page(self.alice2)[1]["changes"]],
                         [r["payload"] for r in goods])
        for invalid in (None, dict(proof, count=True), dict(proof, count=21), dict(proof, count=0),
                        dict(proof, ids=[1, 2]), dict(proof, action="read"), dict(proof, action="delete"),
                        dict(proof, entity="note", action="create"), dict(proof, action=[])):
            self.assertEqual(self.write(self.alice1, epoch, row(invalid))[0], 400)
        for extra in [dict(user="note #123"), dict(assistant="done"), dict(confirmed=True),
                      dict(calendar_write=dict(state="saved", count=1, editable_count=1))]:
            self.assertEqual(self.write(self.alice1, epoch, row(proof, **extra))[0], 400)

    def test_allowed_data_and_invalid_payloads(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        candidates = [
            {**mutation(), "kind": "assistant_turn", "payload": {
                "thread_id": str(uuid.uuid4()), "thread_name": "thread", "position": 1,
                "user": "question", "assistant": "answer"}},
            {**mutation(), "kind": "memory", "payload": {"key": "preference", "value": "value"}},
            {**mutation(), "kind": "focus_entry", "payload": {"day": "2026-12-25", "minutes": 25}},
        ]
        code, body = self.write(self.alice1, epoch, *candidates)
        self.assertEqual(code, 200, body)
        self.assertTrue(all(item["status"] == "applied" for item in body["results"]))
        actual = {item["id"]: item["payload"] for item in self.page(self.alice2)[1]["changes"]}
        for candidate in candidates:
            self.assertEqual(actual[candidate["id"]], candidate["payload"])

        note_with_attachments = mutation()
        note_with_attachments["payload"]["rows"].append({"text": "", "tag": "img", "src": "local.png"})
        invalid = [
            {**mutation(), "kind": "calendar"},
            {**mutation(), "kind": "note", "payload": {"title": "x", "folder": 0,
                                                          "rows": [{"text": "x"}], "apiKey": "secret"}},
            {**mutation(), "kind": "assistant_turn", "payload": {
                "thread_id": str(uuid.uuid4()), "thread_name": "thread", "position": 1,
                "user": "question", "assistant": "answer", "tool_action": {"execute": True}}},
            {**mutation(), "id": "not-a-uuid"},
            {**mutation(), "kind": "focus_entry", "payload": {"day": "2026-02-29", "minutes": 25}},
            note_with_attachments,
        ]
        for candidate in invalid:
            with self.subTest(candidate=candidate):
                self.assertEqual(self.write(self.alice1, epoch, candidate)[0], 400)
        oversized = mutation()
        oversized["payload"]["rows"] = [{"text": "a" * 9000}, {"text": "b" * 9000}]
        self.assertEqual(self.write(self.alice1, epoch, oversized)[0], 413)

    def test_backup_restore_rotates_epoch_and_rejects_old_cursor_and_writes(self):
        initial = self.page(self.alice1)[1]
        first = mutation()
        self.assertEqual(self.write(self.alice1, initial["epoch"], first)[0], 200)
        backup = subprocess.run([sys.executable, str(SCRIPTS / "backup.py")],
                                env={**os.environ, "PACE_CLOUD_DB": str(self.db)},
                                capture_output=True, check=True).stdout
        cursor = self.page(self.alice1)[1]["cursor"]
        late = mutation(title="after backup")
        self.assertEqual(self.write(self.alice1, initial["epoch"], late)[0], 200)
        self.stop_server()
        subprocess.run([sys.executable, str(SCRIPTS / "restore.py")],
                       env={**os.environ, "PACE_CLOUD_DB": str(self.db)},
                       input=backup, capture_output=True, check=True)
        self.start_server()
        self.assertEqual(self.page(self.alice1)[0], 401)
        fresh = self.login("alice")
        self.assertEqual(self.page(fresh, cursor)[0], 409)
        self.assertEqual(self.write(fresh, initial["epoch"], late)[0], 409)
        restored = self.page(fresh)[1]
        self.assertNotEqual(restored["epoch"], initial["epoch"])
        self.assertEqual([item["id"] for item in restored["changes"]], [first["id"]])

    def test_older_snapshot_without_sync_tables_is_migrated(self):
        old_database = Path(self.folder.name) / "old.sqlite3"
        snapshot = {"data": [], "projects": [], "countdowns": [], "seq": 0}
        with closing(sqlite3.connect(self.db)) as source:
            key_digest = source.execute("SELECT key_digest FROM accounts WHERE username = 'alice'").fetchone()[0]
        with closing(sqlite3.connect(old_database)) as old, old:
            old.execute("CREATE TABLE accounts (username TEXT PRIMARY KEY, key_digest BLOB, "
                        "revision INTEGER NOT NULL DEFAULT 0, workspace TEXT)")
            old.execute("INSERT INTO accounts VALUES (?, ?, ?, ?)",
                        ("alice", key_digest, 7, json.dumps(snapshot)))
        self.stop_server()
        self.db = Path(self.folder.name) / "migrated.sqlite3"
        subprocess.run([sys.executable, str(SCRIPTS / "restore.py"), "--new-database"],
                       env={**os.environ, "PACE_CLOUD_DB": str(self.db)},
                       input=old_database.read_bytes(), capture_output=True, check=True)
        self.start_server()
        fresh = self.login("alice")
        status, legacy = self.request("GET", "/v1/workspace", basic="alice")
        self.assertEqual((status, legacy), (200, {"revision": 7, "workspace": snapshot}))
        status, sync = self.page(fresh)
        self.assertEqual(status, 200, sync)
        self.assertEqual(sync["changes"], [])

    def test_updated_unread_record_is_seen_in_next_pagination_window(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        records = [mutation(title=f"old {i}") for i in range(3)]
        self.assertEqual(self.write(self.alice1, epoch, *records)[0], 200)
        status, page = self.page(self.alice2, limit=1)
        self.assertEqual(status, 200, page)
        self.assertTrue(page["has_more"])
        unread = next(record for record in records if record["id"] != page["changes"][0]["id"])
        update = mutation(unread["id"], base=1, title="new")
        self.assertEqual(self.write(self.alice1, epoch, update)[0], 200)
        seen = page["changes"][:]
        while page["has_more"]:
            status, page = self.page(self.alice2, page["cursor"], limit=1)
            self.assertEqual(status, 200, page)
            seen.extend(page["changes"])
        self.assertNotIn(unread["id"], [record["id"] for record in seen])
        status, next_page = self.page(self.alice2, page["cursor"], limit=1)
        self.assertEqual(status, 200, next_page)
        self.assertEqual(len(next_page["changes"]), 1)
        self.assertEqual(next_page["changes"][0]["id"], unread["id"])
        self.assertEqual(next_page["changes"][0]["payload"]["title"], "new")


if __name__ == "__main__":
    unittest.main()
