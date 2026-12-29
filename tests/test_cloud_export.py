"""Offline single-account export against synthetic SQLite databases."""

import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
import uuid
import zipfile
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

from pace.cloud import account, connect, initialize
from pace import cloud_attachments, cloud_schedule, cloud_sync_store


ROOT = Path(__file__).resolve().parents[1]


class CloudExportTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.directory = Path(folder.name)
        self.db_path = self.directory / "cloud.sqlite3"
        initialize(self.db_path)
        self.alice_key = account(self.db_path, "create", "alice")
        self.bob_key = account(self.db_path, "create", "bob")
        self.workspace = {
            "seq": 3,
            "data": [{"id": 2, "t": "全天事项", "d": 5, "endDay": 7, "all_day": True, "p": 1}],
            "projects": [{"idx": 1, "name": "项目", "groups": ["甲"]}],
            "countdowns": [{"id": 3, "title": "完成", "day": 8}],
        }
        with closing(connect(self.db_path)) as db, db:
            db.execute("UPDATE accounts SET revision = 1, workspace = ? WHERE username = 'alice'",
                       (json.dumps(self.workspace, ensure_ascii=False),))
            db.execute("UPDATE accounts SET workspace = ? WHERE username = 'bob'",
                       (json.dumps({**self.workspace, "projects": [{"idx": 1, "name": "BOB_PRIVATE"}]}),))
        self.content = b"synthetic attachment bytes\0"
        self.digest = hashlib.sha256(self.content).hexdigest()
        self.orphan = b"orphaned bytes"
        self.orphan_digest = hashlib.sha256(self.orphan).hexdigest()
        with closing(connect(self.db_path)) as db, db:
            cloud_attachments.upload(db, "alice", self.digest, self.content)
            cloud_attachments.upload(db, "alice", self.orphan_digest, self.orphan)

    def cli(self, username, destination, *options):
        return subprocess.run(
            [sys.executable, "-X", "utf8", "-m", "pace.cloud_export", username, str(destination), *options],
            cwd=ROOT, env={**os.environ, "PACE_CLOUD_DB": str(self.db_path)}, capture_output=True,
        )

    def mutate(self, username, kind, payload, *, record_id=None, base=0):
        mutation = {"op_id": str(uuid.uuid4()), "kind": kind, "id": record_id or str(uuid.uuid4()),
                    "base_version": base, "payload": payload}
        with closing(connect(self.db_path)) as db, db:
            db.execute("BEGIN IMMEDIATE")
            epoch = db.execute("SELECT epoch FROM sync_meta").fetchone()[0]
            request = {"epoch": epoch, "receipt_floor": 0, "mutations": [mutation]}
            result = cloud_sync_store.mutate(db, username, request)
        self.assertEqual(result["results"][0]["status"], "applied")
        return mutation["id"]

    def write_sample_records(self):
        row = {"kind": "attachment", "sha256": self.digest, "filename": "图.png", "media": "image"}
        note = {"schema": 2, "title": "笔记", "folder": 1, "rows": [{"text": "内容"}, row, row]}
        note_id = self.mutate("alice", "note", note)
        self.mutate("alice", "memory", {"key": "偏好", "value": "合成数据"})
        deleted_id = self.mutate("alice", "note", {"title": "DELETED_PRIVATE", "folder": 0, "rows": []})
        self.mutate("alice", "note", None, record_id=deleted_id, base=1)
        self.mutate("bob", "memory", {"key": "private", "value": "BOB_PRIVATE"})
        return note_id, note

    def read_archive(self, destination):
        with zipfile.ZipFile(destination) as archive:
            self.assertIsNone(archive.testzip())
            files = {name: archive.read(name) for name in archive.namelist()}
        manifest = json.loads(files["manifest.json"])
        records = [json.loads(line) for line in files[manifest["records"]].splitlines()]
        return files, manifest, records

    def test_legacy_export_is_single_account_and_excludes_secrets(self):
        note_id, note = self.write_sample_records()
        destination = self.directory / "export.zip"
        run = self.cli("alice", destination)
        self.assertEqual(run.returncode, 0, run.stderr.decode("utf-8", errors="replace"))
        files, manifest, records = self.read_archive(destination)
        self.assertEqual((manifest["format"], manifest["version"], manifest["username"], manifest["retired"]),
                         ("pace-account-export", 1, "alice", False))
        self.assertEqual(manifest["schedule"]["authority"], "legacy")
        self.assertEqual(json.loads(files[manifest["schedule"]["snapshot"]]), self.workspace)
        self.assertEqual({record["kind"] for record in records}, {"note", "memory"})
        self.assertEqual(next(record["payload"] for record in records if record["id"] == note_id), note)
        self.assertEqual(manifest["attachments"], [{"sha256": self.digest, "size": len(self.content),
                                                    "path": "attachments/" + self.digest}])
        self.assertEqual(files["attachments/" + self.digest], self.content)
        combined = b"\n".join(files.values())
        for excluded in (b"BOB_PRIVATE", b"DELETED_PRIVATE", self.alice_key.encode(), self.bob_key.encode(),
                         self.orphan, b"token_digest", b"cursor_key", b"key_digest"):
            self.assertNotIn(excluded, combined)
        original = destination.read_bytes()
        self.assertNotEqual(self.cli("alice", destination).returncode, 0)
        self.assertEqual(destination.read_bytes(), original)

    def test_migrated_export_keeps_single_schedule_authority_and_ids(self):
        self.write_sample_records()
        with closing(connect(self.db_path)) as db, db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT * FROM accounts WHERE username='alice'").fetchone()
            epoch = db.execute("SELECT epoch FROM sync_meta").fetchone()[0]
            stamp = hashlib.sha256(row["workspace"].encode("utf-8")).hexdigest()
            result = cloud_schedule.migrate(db, row, {"epoch": epoch, "revision": 1, "stamp": stamp}, 16384)
        destination = self.directory / "migrated.zip"
        run = self.cli("alice", destination)
        self.assertEqual(run.returncode, 0, run.stderr.decode("utf-8", errors="replace"))
        files, manifest, records = self.read_archive(destination)
        self.assertEqual(manifest["schedule"]["authority"], "records")
        self.assertEqual(manifest["schedule"]["namespace"], result["schedule"]["namespace"])
        self.assertEqual(manifest["schedule"]["legacy_seq"], self.workspace["seq"])
        self.assertNotIn("workspace.json", files)
        by_kind = {record["kind"]: record for record in records}
        project, event = by_kind["schedule_project"], by_kind["schedule_item"]
        self.assertEqual(event["payload"]["project_id"], project["id"])
        self.assertEqual(event["payload"]["fields"]["endDay"], 7)
        self.assertEqual(event["legacy_position"], 0)
        self.assertEqual(by_kind["schedule_countdown"]["payload"]["fields"]["title"], "完成")

    def test_retired_account_requires_explicit_opt_in(self):
        account(self.db_path, "retire", "alice")
        destination = self.directory / "retired.zip"
        self.assertNotEqual(self.cli("alice", destination).returncode, 0)
        self.assertFalse(destination.exists())
        self.assertEqual(self.cli("alice", destination, "--include-retired").returncode, 0)
        self.assertTrue(self.read_archive(destination)[1]["retired"])

    def test_unknown_legacy_fields_are_rejected_without_exporting_secrets(self):
        unsafe = {**self.workspace, "projects": [{**self.workspace["projects"][0],
                                                   "apiKey": "CREDENTIAL_SENTINEL"}]}
        with closing(connect(self.db_path)) as db, db:
            db.execute("UPDATE accounts SET workspace = ? WHERE username = 'alice'", (json.dumps(unsafe),))
        destination = self.directory / "unsafe.zip"
        result = self.cli("alice", destination)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(destination.exists())
        self.assertNotIn(b"CREDENTIAL_SENTINEL", result.stderr + result.stdout)
        self.assertFalse(list(self.directory.glob(".pace-export-*.tmp")))

    def test_plain_text_is_preserved_and_unknown_account_is_rejected(self):
        record_id = self.mutate("alice", "memory", {"key": "备注", "value": "my user-written secret"})
        destination = self.directory / "text.zip"
        self.assertEqual(self.cli("alice", destination).returncode, 0)
        records = self.read_archive(destination)[2]
        self.assertEqual(next(record["payload"]["value"] for record in records if record["id"] == record_id),
                         "my user-written secret")
        other = self.directory / "unknown.zip"
        self.assertNotEqual(self.cli("carol", other).returncode, 0)
        self.assertFalse(other.exists())

    def test_missing_or_corrupt_attachment_leaves_no_archive(self):
        self.write_sample_records()
        for mode in ("corrupt", "missing"):
            with self.subTest(mode=mode):
                with closing(sqlite3.connect(self.db_path)) as db, db:
                    if mode == "corrupt":
                        db.execute("UPDATE attachment_blobs SET data = ? WHERE username = 'alice' AND sha256 = ?",
                                   (b"mismatched", self.digest))
                    else:
                        db.execute("DELETE FROM attachment_blobs WHERE username = 'alice' AND sha256 = ?", (self.digest,))
                destination = self.directory / f"{mode}.zip"
                self.assertNotEqual(self.cli("alice", destination).returncode, 0)
                self.assertFalse(destination.exists())
                self.assertFalse(list(self.directory.glob(".pace-export-*.tmp")))

    def test_concurrent_wal_change_cannot_mix_workspace_and_records(self):
        from pace import cloud_export

        note_id = self.mutate("alice", "note", {"title": "BEFORE", "folder": 0, "rows": []})
        with closing(sqlite3.connect(self.db_path)) as db:
            self.assertEqual(db.execute("PRAGMA journal_mode=WAL").fetchone()[0].lower(), "wal")
        original = cloud_export.write_archive

        def concurrent_change(db, archive, username, **options):
            # Establish the read snapshot before the separate writer commits.
            db.execute("SELECT username FROM accounts WHERE username = ?", (username,)).fetchone()
            self.mutate("alice", "note", {"title": "AFTER", "folder": 0, "rows": []}, record_id=note_id, base=1)
            with closing(connect(self.db_path)) as writer, writer:
                altered = {**self.workspace, "countdowns": [{"title": "AFTER", "day": 8}]}
                writer.execute("UPDATE accounts SET workspace = ? WHERE username = 'alice'", (json.dumps(altered),))
            return original(db, archive, username, **options)

        destination = self.directory / "concurrent.zip"
        with patch("pace.cloud_export.write_archive", side_effect=concurrent_change):
            cloud_export.export_account(self.db_path, "alice", destination)
        files, manifest, records = self.read_archive(destination)
        self.assertEqual(json.loads(files[manifest["schedule"]["snapshot"]]), self.workspace)
        self.assertEqual(next(record["payload"]["title"] for record in records if record["id"] == note_id), "BEFORE")


if __name__ == "__main__":
    unittest.main()
