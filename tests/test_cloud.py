import base64
import io
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from unittest.mock import patch
from wsgiref.util import setup_testing_defaults
from wsgiref.validate import validator

from pace.cloud import MAX_BODY, account, create_app


class CloudTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.db = Path(folder.name) / "cloud.sqlite3"
        self.app = validator(create_app(self.db))
        self.alice = account(self.db, "create", "alice")
        self.bob = account(self.db, "create", "bob")
        sample = json.loads(
            (Path(__file__).resolve().parents[1] / "native/test/fixtures/sample.json").read_text(encoding="utf-8")
        )
        self.workspace = {key: sample[key] for key in ("data", "projects", "seq")}
        self.workspace["countdowns"] = [{"title": "出发", "day": 120}]

    def request(self, method="GET", *, user="alice", key=None, token=None,
                body=b"", length=None, path="/v1/workspace"):
        headers = {}

        def start_response(status, values, exc_info=None):
            headers.update(values)
            headers["status"] = int(status.split(" ", 1)[0])

        env = {"PATH_INFO": path, "REQUEST_METHOD": method, "QUERY_STRING": ""}
        setup_testing_defaults(env)
        env["SCRIPT_NAME"] = ""
        env.update({
            "wsgi.input": io.BytesIO(body),
            "CONTENT_TYPE": "application/json",
            "CONTENT_LENGTH": str(len(body) if length is None else length),
        })
        if token is not None:
            env["HTTP_AUTHORIZATION"] = f"Bearer {token}"
        elif user is not None:
            if key is None:
                key = self.alice if user == "alice" else self.bob
            encoded = base64.b64encode(f"{user}:{key}".encode("ascii")).decode("ascii")
            env["HTTP_AUTHORIZATION"] = f"Basic {encoded}"
        response = self.app(env, start_response)
        try:
            value = json.loads(b"".join(response))
        finally:
            response.close()
        self.assertEqual(headers["Cache-Control"], "no-store")
        return headers["status"], value

    def put(self, revision, workspace=None, **options):
        value = self.workspace if workspace is None else workspace
        body = json.dumps({"revision": revision, "workspace": value}).encode()
        return self.request("PUT", body=body, **options)

    def test_workspace_is_private_and_survives_service_restart(self):
        self.assertEqual(self.request(), (200, {"revision": 0, "workspace": None}))
        self.assertEqual(self.request(user=None)[0], 401)
        self.assertEqual(self.request(key=self.bob)[0], 401)
        self.assertEqual(self.put(0)[0], 200)
        self.app = validator(create_app(self.db))
        self.assertEqual(self.request(), (200, {"revision": 1, "workspace": self.workspace}))
        self.assertEqual(self.request(user="bob"), (200, {"revision": 0, "workspace": None}))
        self.assertEqual(self.put(1, user="bob")[0], 409)

    def test_concurrent_writes_cannot_overwrite_the_same_revision(self):
        versions = [{**self.workspace, "countdowns": [{"title": title, "day": 12}]}
                    for title in ("第一台设备", "第二台设备")]
        with ThreadPoolExecutor(2) as pool:
            results = list(pool.map(lambda version: self.put(0, version), versions))
        self.assertEqual(sorted(result[0] for result in results), [200, 409])
        written = next(value for code, value in results if code == 200)
        self.assertEqual(self.request(), (200, written))

    def test_rotation_and_disable_revoke_existing_credentials_and_keep_data(self):
        self.assertEqual(self.put(0)[0], 200)
        new_key = account(self.db, "rotate", "alice")
        self.assertEqual(self.request()[0], 401)
        self.assertEqual(self.request(key=new_key), (200, {"revision": 1, "workspace": self.workspace}))
        with closing(sqlite3.connect(self.db)) as db:
            value = db.execute("SELECT key_digest FROM accounts WHERE username = 'alice'").fetchone()[0]
        self.assertEqual(len(value), 32)
        self.assertNotEqual(value, new_key.encode())
        account(self.db, "disable", "alice")
        self.assertEqual(self.put(1, key=new_key)[0], 401)
        with self.assertRaises(ValueError):
            account(self.db, "create", "alice")
        reissued = account(self.db, "rotate", "alice")
        self.assertEqual(self.request(key=reissued)[1]["revision"], 1)

    def test_invalid_and_oversized_updates_leave_revision_unchanged(self):
        self.assertEqual(self.put(0, {**self.workspace, "notes": {}})[0], 400)
        self.assertEqual(self.put(True)[0], 400)
        self.assertEqual(self.put(0, {**self.workspace, "data": [{"id": 1}]})[0], 400)
        self.assertEqual(self.request("PUT", body=b"{")[0], 400)
        self.assertEqual(self.request("PUT", length=MAX_BODY + 1)[0], 413)
        self.assertEqual(self.request()[1]["revision"], 0)

    def test_independent_sessions_and_revocation(self):
        def login(user="alice"):
            code, body = self.request("POST", path="/v1/session", user=user)
            self.assertEqual(code, 200)
            return body["token"]

        a, b, bob = login(), login(), login("bob")
        self.assertNotEqual(a, b)
        self.assertEqual(self.request("POST", key=self.bob, path="/v1/session")[0], 401)
        initial = self.request(token=a)[1]
        body = json.dumps({**initial, "workspace": self.workspace}).encode()
        self.assertEqual(self.request("PUT", token=a, body=body)[0], 200)
        self.assertEqual(self.request("PUT", token=a, body=body)[0], 409)
        latest = self.request(token=b)[1]
        self.assertEqual(latest["workspace"], self.workspace)
        lower_seq = {**self.workspace, "seq": 0, "data": []}
        self.assertEqual(self.request("PUT", token=b, body=json.dumps(
            {**latest, "workspace": lower_seq}
        ).encode())[0], 409)
        self.assertIsNone(self.request(token=bob)[1]["workspace"])
        for _ in range(2):
            self.assertEqual(self.request("DELETE", token=a, path="/v1/session")[0], 200)
        self.assertEqual(self.request(token=a)[0], 401)
        self.assertEqual(self.request(token=b)[0], 200)
        account(self.db, "rotate", "alice")
        self.assertEqual(self.request(token=b)[0], 401)
        self.assertEqual(self.request(token=bob)[0], 200)

    def test_same_revision_cannot_overwrite_changed_snapshot(self):
        token = self.request("POST", path="/v1/session")[1]["token"]
        self.assertEqual(self.put(0)[0], 200)
        initial = self.request(token=token)[1]
        injected = {**self.workspace, "data": [
            {**self.workspace["data"][0], "apiKey": "unexpected field"},
        ]}
        self.assertEqual(self.request("PUT", token=token, body=json.dumps(
            {**initial, "workspace": injected}
        ).encode())[0], 400)
        with closing(sqlite3.connect(self.db)) as db, db:
            recovered = {**self.workspace, "countdowns": []}
            db.execute("UPDATE accounts SET workspace = ? WHERE username = 'alice'", (json.dumps(recovered),))
        self.assertEqual(self.request("PUT", token=token, body=json.dumps(initial).encode())[0], 409)
        self.assertEqual(self.request(token=token)[1]["workspace"], recovered)

    def test_all_day_workspace_roundtrip_without_clock_fields(self):
        token = self.request("POST", path="/v1/session")[1]["token"]
        base = self.request(token=token)[1]
        rows = [
            {"id": 1, "t": "全天", "d": 100, "endDay": 101, "all_day": True},
            {"id": 2, "t": "跨天全天", "d": 101, "endDay": 104, "all_day": True},
            {"id": 3, "t": "旧版全天", "d": 104, "endDay": 105,
             "all_day": True, "s": 0, "e": 1440},
            {"id": 4, "t": "定时跨天", "d": 105, "s": 1410, "e": 1470},
        ]
        workspace = {"data": rows, "projects": [], "countdowns": [], "seq": 4}
        def upload(snapshot):
            return self.request("PUT", token=token, body=json.dumps(
                {**base, "workspace": snapshot}
            ).encode())
        for invalid in (
            {"id": 5, "t": "坏时刻", "d": 100, "s": 60},
            {"id": 5, "t": "日期错误", "d": 100, "endDay": 100, "all_day": True},
            {"id": 5, "t": "半个时刻", "d": 100, "endDay": 101, "s": 0, "all_day": True},
            {"id": 5, "t": "无日期", "endDay": 101, "all_day": True},
        ):
            self.assertEqual(upload({**workspace, "seq": 5, "data": rows+[invalid]})[0], 400)
        self.assertEqual(self.request(token=token)[1], base)
        code, written = upload(workspace)
        self.assertEqual(code, 200)
        self.assertEqual(written["workspace"], workspace)
        self.assertEqual(self.request(token=token)[1], written)
        self.assertEqual(self.request()[1]["workspace"], workspace)

    def test_backup_migrates_accounts_and_data_and_requires_fresh_login(self):
        token = self.request("POST", path="/v1/session")[1]["token"]
        self.assertEqual(self.put(0)[0], 200)
        scripts = Path(__file__).resolve().parents[1] / "deploy/cloud"
        backup = subprocess.run(
            [sys.executable, str(scripts / "backup.py")],
            env={**os.environ, "PACE_CLOUD_DB": str(self.db)},
            capture_output=True, check=True,
        ).stdout
        self.db = self.db.with_name("migrated.sqlite3")
        denied = subprocess.run(
            [sys.executable, str(scripts / "restore.py")],
            env={**os.environ, "PACE_CLOUD_DB": str(self.db)},
            input=backup, capture_output=True,
        )
        self.assertNotEqual(denied.returncode, 0)
        self.assertIn(b"--new-database", denied.stderr)
        self.assertFalse(self.db.exists())
        subprocess.run(
            [sys.executable, str(scripts / "restore.py"), "--new-database"],
            env={**os.environ, "PACE_CLOUD_DB": str(self.db)},
            input=backup, capture_output=True, check=True,
        )
        self.app = validator(create_app(self.db))
        self.assertEqual(self.request(token=token)[0], 401)
        fresh = self.request("POST", path="/v1/session")[1]["token"]
        self.assertEqual(self.request(token=fresh)[1]["workspace"], self.workspace)
        self.assertIsNone(self.request(user="bob")[1]["workspace"])

    def test_sync_storage_quota_rolls_back_and_preserves_exact_replay(self):
        token = self.request("POST", path="/v1/session")[1]["token"]

        def page():
            return self.request(path="/v1/sync", token=token)[1]

        def note():
            return {"op_id": str(uuid.uuid4()), "kind": "note", "id": str(uuid.uuid4()),
                    "base_version": 0, "payload": {"title": "note", "folder": 0, "rows": []}}

        epoch = page()["epoch"]

        def post(*mutations):
            body = json.dumps({"epoch": epoch, "receipt_floor": 0, "mutations": mutations}).encode()
            return self.request("POST", path="/v1/sync", token=token, body=body)

        first, second = note(), note()
        with patch("pace.cloud_sync_store.MAX_RECORDS", 1):
            self.assertEqual(post(first, second), (413, {"error": "sync_quota_exceeded"}))
            self.assertEqual(page()["changes"], [])
            accepted = post(first)
            self.assertEqual(accepted[0], 200)
            self.assertEqual(accepted[1]["results"][0]["record"]["seq"], 1)
            self.assertEqual(post(second), (413, {"error": "sync_quota_exceeded"}))
            self.assertEqual(post(first), accepted)
            self.assertEqual([record["id"] for record in page()["changes"]], [first["id"]])

    def test_receipt_eviction_fences_old_operations_and_allows_deletion(self):
        token = self.request("POST", path="/v1/session")[1]["token"]
        initial = self.request(path="/v1/sync", token=token)[1]
        epoch = initial["epoch"]
        self.assertEqual(initial["receipt_floor"], 0)

        def post(floor, *mutations):
            body = json.dumps({"epoch": epoch, "receipt_floor": floor, "mutations": mutations}).encode()
            return self.request("POST", path="/v1/sync", token=token, body=body)

        first = {"op_id": str(uuid.uuid4()), "kind": "memory", "id": str(uuid.uuid4()),
                 "base_version": 0, "payload": {"key": "a", "value": "private"}}
        deleted = {**first, "op_id": str(uuid.uuid4()), "base_version": 1, "payload": None}
        with patch("pace.cloud_sync_store.MAX_RECEIPTS", 1):
            self.assertEqual(post(0, first)[0], 200)
            code, result = post(0, deleted)
            self.assertEqual(code, 200, result)
            self.assertEqual(result["results"][0]["status"], "applied")
            self.assertEqual(result["receipt_floor"], 1)
            self.assertEqual(post(0, deleted)[1]["results"], result["results"])
            self.assertEqual(post(0, first), (409, {"error": "receipt_window_expired"}))
            unknown = {**first, "id": str(uuid.uuid4()), "op_id": str(uuid.uuid4())}
            self.assertEqual(post(0, deleted, unknown), (409, {"error": "receipt_window_expired"}))
            page = self.request(path="/v1/sync", token=token)[1]
            self.assertTrue(page["changes"][0]["deleted"])
            self.assertEqual(len(page["changes"]), 1)
            self.assertEqual(page["receipt_floor"], 1)
            stale = {**first, "op_id": str(uuid.uuid4())}
            self.assertEqual(post(1, stale)[1]["results"][0]["status"], "conflict")

    def test_live_byte_quota_allows_delete_and_batch_replacement(self):
        token = self.request("POST", path="/v1/session")[1]["token"]
        epoch = self.request(path="/v1/sync", token=token)[1]["epoch"]
        def post(*mutations):
            body = json.dumps({"epoch": epoch, "receipt_floor": 0, "mutations": mutations}).encode()
            return self.request("POST", path="/v1/sync", token=token, body=body)
        first = {"op_id": str(uuid.uuid4()), "kind": "memory", "id": str(uuid.uuid4()),
                 "base_version": 0, "payload": {"key": "a", "value": "x" * 200}}
        self.assertEqual(post(first)[0], 200)
        with closing(sqlite3.connect(self.db)) as db:
            used = db.execute("SELECT storage_bytes FROM sync_accounts WHERE username='alice'").fetchone()[0]
        replacement = {**first, "id": str(uuid.uuid4()), "op_id": str(uuid.uuid4())}
        deleted = {**first, "op_id": str(uuid.uuid4()), "base_version": 1, "payload": None}
        with patch("pace.cloud_sync_store.MAX_STORAGE_BYTES", used):
            self.assertEqual(post(replacement)[0], 413)
            code, result = post(replacement, deleted)
            self.assertEqual(code, 200, result)
            self.assertEqual([r["status"] for r in result["results"]], ["applied", "applied"])

    def test_concurrent_deletions_at_receipt_limit_and_expired_conflict(self):
        token = self.request("POST", path="/v1/session")[1]["token"]
        epoch = self.request(path="/v1/sync", token=token)[1]["epoch"]
        def post(floor, *mutations):
            body = json.dumps({"epoch": epoch, "receipt_floor": floor, "mutations": mutations}).encode()
            return self.request("POST", path="/v1/sync", token=token, body=body)
        def memory():
            return {"op_id": str(uuid.uuid4()), "kind": "memory", "id": str(uuid.uuid4()),
                    "base_version": 0, "payload": {"key": "a", "value": "b"}}
        first, second = memory(), memory()
        with patch("pace.cloud_sync_store.MAX_RECEIPTS", 1):
            code, created = post(0, first, second)
            self.assertEqual(code, 200, created)
            floor = created["receipt_floor"]
            deletions = [{**item, "op_id": str(uuid.uuid4()), "base_version": 1, "payload": None}
                         for item in (first, second)]
            with ThreadPoolExecutor(max_workers=2) as pool:
                results = list(pool.map(lambda item: post(floor, item), deletions))
            self.assertEqual(sorted(code for code, _ in results), [200, 409])
            failed = next(i for i, (code, _) in enumerate(results) if code == 409)
            self.assertEqual(results[failed][1], {"error": "receipt_window_expired"})
            fresh_floor = self.request(path="/v1/sync", token=token)[1]["receipt_floor"]
            self.assertEqual(post(fresh_floor, deletions[failed])[1]["results"][0]["status"], "applied")

            candidate = memory()
            premature = {**candidate, "op_id": str(uuid.uuid4()), "base_version": 1}
            floor = self.request(path="/v1/sync", token=token)[1]["receipt_floor"]
            code, conflict = post(floor, premature)
            self.assertEqual((code, conflict["results"][0]["status"]), (200, "conflict"))
            floor = conflict["receipt_floor"]
            code, created = post(floor, candidate)
            self.assertEqual((code, created["results"][0]["status"]), (200, "applied"))
            self.assertEqual(post(floor, premature), (409, {"error": "receipt_window_expired"}))
            records = self.request(path="/v1/sync", token=token)[1]["changes"]
            self.assertEqual(next(row for row in records if row["id"] == candidate["id"])["version"], 1)

    def test_legacy_sync_receipts_are_discarded_on_upgrade(self):
        token = self.request("POST", path="/v1/session")[1]["token"]
        old_epoch = str(uuid.uuid4())
        record_id = str(uuid.uuid4())
        old_record = {"seq": 1, "kind": "memory", "id": record_id, "version": 1,
                      "deleted": False, "payload": {"key": "topic", "value": "current"}}
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("DROP TABLE sync_receipts")
            db.execute("DROP TABLE sync_records")
            db.execute("DROP TABLE sync_accounts")
            db.execute("DROP TABLE sync_meta")
            db.execute("CREATE TABLE sync_meta (singleton INTEGER PRIMARY KEY, epoch TEXT NOT NULL, cursor_key BLOB NOT NULL)")
            db.execute("CREATE TABLE sync_accounts (username TEXT PRIMARY KEY, seq INTEGER NOT NULL DEFAULT 0, "
                       "record_count INTEGER NOT NULL DEFAULT 0, receipt_count INTEGER NOT NULL DEFAULT 0, "
                       "storage_bytes INTEGER NOT NULL DEFAULT 0)")
            db.execute("CREATE TABLE sync_records (username TEXT NOT NULL, kind TEXT NOT NULL, record_id TEXT NOT NULL, "
                       "seq INTEGER NOT NULL, record TEXT NOT NULL, PRIMARY KEY (username,kind,record_id), UNIQUE(username,seq))")
            db.execute("CREATE TABLE sync_receipts (username TEXT NOT NULL, op_id TEXT NOT NULL, request_digest BLOB NOT NULL, "
                       "result TEXT NOT NULL, storage_bytes INTEGER NOT NULL, PRIMARY KEY(username,op_id))")
            db.execute("INSERT INTO sync_meta VALUES (1,?,?)", (old_epoch, bytes(32)))
            db.execute("INSERT INTO sync_accounts VALUES ('alice',1,1,1,9999)")
            db.execute("INSERT INTO sync_records VALUES ('alice','memory',?,1,?)", (record_id, json.dumps(old_record)))
            db.execute("INSERT INTO sync_receipts VALUES ('alice',?,?,?,?)",
                       (str(uuid.uuid4()), bytes(32), '{"secret":"obsolete-content"}', 999))
        self.app = validator(create_app(self.db))
        status, page = self.request(path="/v1/sync", token=token)
        self.assertEqual(status, 200)
        self.assertNotEqual(page["epoch"], old_epoch)
        self.assertEqual(page["changes"], [old_record])
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM sync_receipts").fetchone()[0], 0)


if __name__ == "__main__":
    unittest.main()
