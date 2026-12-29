"""Cloud backup CLI safety, including a WAL snapshot restored over HTTPS."""

import hashlib
import os
from pathlib import Path
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing

from pace.cloud import initialize
from tests import test_cloud_attachments as attachment_tests, test_cloud_sync as sync_tests


def run_script(name, db, *args, input=None):
    return subprocess.run([sys.executable, str(sync_tests.SCRIPTS / name), *args],
                          env={**os.environ, "PACE_CLOUD_DB": str(db)}, input=input,
                          capture_output=True, timeout=20)


class CloudBackupCLITests(unittest.TestCase):
    def test_invalid_sources_emit_nothing_and_do_not_create_files(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            missing = root / "missing.sqlite3"
            unrelated = root / "unrelated.sqlite3"
            with closing(sqlite3.connect(unrelated)) as db, db:
                db.execute("CREATE TABLE accounts (name TEXT)")
            corrupt = root / "corrupt.sqlite3"
            initialize(corrupt)
            with closing(sqlite3.connect(corrupt)) as db:
                page = db.execute("SELECT rootpage FROM sqlite_master WHERE name = 'accounts'").fetchone()[0]
                page_size = db.execute("PRAGMA page_size").fetchone()[0]
            with corrupt.open("r+b") as file:
                file.seek((page - 1) * page_size)
                file.write(b"\x00")

            target = root / "output.sqlite3"
            for source in (missing, unrelated, corrupt):
                with self.subTest(source=source.name):
                    for args in ((), ("--output", str(target))):
                        result = run_script("backup.py", source, *args)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertEqual(result.stdout, b"")
                        self.assertIn(b"Backup failed", result.stderr)
                        self.assertNotIn(os.fsencode(source.name), result.stderr)
                        self.assertFalse(target.exists())
                        self.assertEqual(list(root.glob(".pace-backup-*")), [])
            self.assertFalse(missing.exists())

    def test_named_output_refuses_overwrite_and_stdout_is_binary(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            db_path = root / "source.sqlite3"
            initialize(db_path)
            target = root / "备份.sqlite3"
            target.write_bytes(b"previous backup")
            refused = run_script("backup.py", db_path, "--output", str(target))
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn(b"output already exists", refused.stderr)
            self.assertEqual(target.read_bytes(), b"previous backup")

            fresh = root / "新备份.sqlite3"
            written = run_script("backup.py", db_path, "--output", str(fresh))
            self.assertEqual(written.returncode, 0, written.stderr)
            self.assertEqual(written.stdout, b"")
            self.assertTrue(fresh.read_bytes().startswith(b"SQLite format 3\x00"))
            if os.name != "nt":
                self.assertEqual(stat.S_IMODE(fresh.stat().st_mode), 0o600)
            self.assertEqual(list(root.glob(".pace-backup-*")), [])

            streamed = run_script("backup.py", db_path)
            self.assertEqual(streamed.returncode, 0, streamed.stderr)
            restored = run_script("restore.py", root / "fresh.sqlite3", "--new-database", input=streamed.stdout)
            self.assertEqual(restored.returncode, 0, restored.stderr)


@unittest.skipUnless(shutil.which("openssl"), "OpenSSL is needed to generate a test certificate")
class CloudBackupHTTPTests(unittest.TestCase):
    setUp = sync_tests.CloudSyncHTTPTests.setUp
    start_server = sync_tests.CloudSyncHTTPTests.start_server
    stop_server = sync_tests.CloudSyncHTTPTests.stop_server
    request = sync_tests.CloudSyncHTTPTests.request
    login = sync_tests.CloudSyncHTTPTests.login
    page = sync_tests.CloudSyncHTTPTests.page
    write = sync_tests.CloudSyncHTTPTests.write
    binary = attachment_tests.CloudAttachmentHTTPTests.binary
    note = staticmethod(attachment_tests.CloudAttachmentHTTPTests.note)

    def test_wal_backup_restores_committed_attachment_and_fences_sessions(self):
        blob = b"synthetic attachment\x00\xff\r\n"
        digest = hashlib.sha256(blob).hexdigest()
        epoch = self.page(self.alice1)[1]["epoch"]
        note = self.note(digest)
        archive = self.db.with_name("snapshot.sqlite3")

        with closing(sqlite3.connect(self.db)) as writer, closing(sqlite3.connect(self.db)) as reader:
            self.assertEqual(writer.execute("PRAGMA journal_mode = WAL").fetchone(), ("wal",))
            reader.execute("BEGIN")
            reader.execute("SELECT revision FROM accounts WHERE username = 'alice'").fetchone()
            self.assertEqual(self.binary("PUT", digest, self.alice1, blob)[0], 201)
            self.assertEqual(self.write(self.alice2, epoch, note)[0], 200)
            self.assertGreater(Path(str(self.db) + "-wal").stat().st_size, 0)
            writer.execute("BEGIN IMMEDIATE")
            writer.execute("UPDATE accounts SET revision = 99 WHERE username = 'alice'")
            result = run_script("backup.py", self.db, "--output", str(archive))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, b"")
            writer.rollback()

        self.stop_server()
        self.db = self.db.with_name("restored.sqlite3")
        result = run_script("restore.py", self.db, "--new-database", input=archive.read_bytes())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.start_server()
        self.assertEqual(self.page(self.alice1)[0], 401)
        fresh = self.login("alice")
        self.assertNotEqual(self.page(fresh)[1]["epoch"], epoch)
        self.assertEqual(self.write(fresh, epoch, note), (409, {"error": "reset_required"}))
        self.assertEqual(self.request("GET", "/v1/workspace", token=fresh)[1]["revision"], 0)
        self.assertEqual(self.page(fresh)[1]["changes"][0]["payload"], note["payload"])
        self.assertEqual(self.binary("GET", digest, fresh)[2], blob)
        self.assertEqual(self.binary("DELETE", digest, fresh)[0], 409)
        self.assertEqual(self.binary("GET", digest, self.login("bob"))[0], 404)
