"""Account lifecycle through the local HTTPS service and restore scripts."""

import json
import hashlib
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path

from pace.cloud import SCHEMA, initialize
from tests import test_cloud_sync as sync_tests


class LegacyAccountRestoreTests(unittest.TestCase):
    def backup(self, path):
        return subprocess.check_output([sys.executable, str(sync_tests.SCRIPTS / "backup.py")],
                                       env={**os.environ, "PACE_CLOUD_DB": str(path)})

    def restore(self, path, snapshot, *flags):
        return subprocess.run([sys.executable, str(sync_tests.SCRIPTS / "restore.py"), *flags],
                              input=snapshot, env={**os.environ, "PACE_CLOUD_DB": str(path)}, capture_output=True)

    def legacy_database(self, path, key_digest, marker):
        with closing(sqlite3.connect(path)) as db, db:
            db.execute(SCHEMA)
            workspace = {"seq": 0, "data": [], "projects": [], "countdowns": [{"title": marker, "day": 1}]}
            db.execute("INSERT INTO accounts VALUES ('alice', ?, 1, ?)", (key_digest, json.dumps(workspace)))

    def state(self, path):
        with closing(sqlite3.connect(path)) as db:
            return db.execute("""SELECT account_id, key_digest, workspace, retired
                FROM accounts JOIN account_lifecycle USING (username) WHERE username = 'alice'""").fetchone()

    def test_independent_legacy_accounts_cannot_overwrite_each_other(self):
        # Use identical credentials or identical disabled state in the independent databases.
        for key in (None, hashlib.sha256(b"A" * 43).digest()):
            with self.subTest(disabled=key is None), tempfile.TemporaryDirectory() as folder:
                first, other = Path(folder) / "first.sqlite3", Path(folder) / "other.sqlite3"
                self.legacy_database(first, key, "A")
                self.legacy_database(other, key, "B")
                old_backup = self.backup(first)
                untouched = first.read_bytes()
                denied = self.restore(first, old_backup)
                self.assertIn(b"Current database has accounts without identities", denied.stderr)
                self.assertNotEqual(denied.returncode, 0)
                self.assertEqual(first.read_bytes(), untouched)

                initialize(first)
                initialize(other)
                original = self.state(first)
                initialize(first)
                self.assertEqual(self.state(first), original)
                self.assertEqual(original[1], key)
                self.assertEqual(original[3], 0)
                self.assertNotEqual(original[0], self.state(other)[0])

                current = first.read_bytes()
                for incompatible, error in ((self.backup(other), b"identity"), (old_backup, b"without identities")):
                    denied = self.restore(first, incompatible)
                    self.assertNotEqual(denied.returncode, 0)
                    self.assertIn(error, denied.stderr)
                    self.assertEqual(first.read_bytes(), current)
                    self.assertEqual(self.state(first), original)
                self.assertFalse(first.with_name(first.name + ".before-restore").exists())

                same_identity = self.backup(first)
                with closing(sqlite3.connect(first)) as db, db:
                    db.execute("UPDATE accounts SET workspace = NULL WHERE username = 'alice'")
                restored = self.restore(first, same_identity)
                self.assertEqual(restored.returncode, 0, restored.stderr)
                self.assertEqual(self.state(first), original)

                fresh = Path(folder) / "migrated.sqlite3"
                migrated = self.restore(fresh, old_backup, "--new-database")
                self.assertEqual(migrated.returncode, 0, migrated.stderr)
                imported = self.state(fresh)
                self.assertNotEqual(imported[0], original[0])
                self.assertEqual(imported[1:], original[1:])
                initialize(fresh)
                self.assertEqual(self.state(fresh), imported)


@unittest.skipUnless(shutil.which("openssl"), "OpenSSL is needed to generate a test certificate")
class CloudAccountsHTTPTests(unittest.TestCase):
    setUp = sync_tests.CloudSyncHTTPTests.setUp
    start_server = sync_tests.CloudSyncHTTPTests.start_server
    stop_server = sync_tests.CloudSyncHTTPTests.stop_server
    request = sync_tests.CloudSyncHTTPTests.request
    login = sync_tests.CloudSyncHTTPTests.login
    page = sync_tests.CloudSyncHTTPTests.page

    def cli(self, *args, check=True):
        return subprocess.run([sys.executable, "-X", "utf8", "-m", "pace.cloud", *args], cwd=sync_tests.ROOT,
                              env={**os.environ, "PACE_CLOUD_DB": str(self.db)},
                              capture_output=True, text=True, encoding="utf-8", check=check)

    def invite(self):
        invitation = json.loads(self.cli("invite", "create", "--hours", "24").stdout)
        self.assertRegex(invitation["invitation"], r"^[A-Za-z0-9_-]{43}$")
        return invitation

    def register(self, username, invitation):
        return self.request("POST", "/v1/account/register", value={"username": username, "invitation": invitation})

    def backup(self):
        return subprocess.check_output([sys.executable, str(sync_tests.SCRIPTS / "backup.py")],
                                       env={**os.environ, "PACE_CLOUD_DB": str(self.db)})

    def restore(self, backup):
        return subprocess.run([sys.executable, str(sync_tests.SCRIPTS / "restore.py")], input=backup,
                              env={**os.environ, "PACE_CLOUD_DB": str(self.db)}, capture_output=True)

    def test_registration_old_clients_and_independent_sessions(self):
        self.assertEqual(self.request("GET", "/v1/workspace", basic="alice")[0], 200)
        token = self.invite()["invitation"]
        with closing(sqlite3.connect(self.db)) as db:
            digests = [row[0] for row in db.execute("SELECT token_digest FROM account_invitations")]
        self.assertIn(hashlib.sha256(token.encode("ascii")).digest(), digests)
        self.assertNotIn(token.encode("ascii"), digests)
        status, created = self.register("carol", token)
        self.assertEqual(status, 201, created)
        self.assertEqual(set(created), {"username", "key"})
        self.assertEqual(created["username"], "carol")
        self.assertRegex(created["key"], r"^[A-Za-z0-9_-]{43}$")
        self.assertEqual(self.register("daniel", token), (403, {"error": "invalid_invitation"}))
        self.keys["carol"] = created["key"]
        first, second = self.login("carol"), self.login("carol")
        self.assertNotEqual(first, second)
        self.assertEqual(self.page(first)[0], 200)
        self.assertEqual(self.request("DELETE", "/v1/session", token=first)[0], 200)
        self.assertEqual(self.page(first)[0], 401)
        self.assertEqual(self.page(second)[0], 200)
        self.assertEqual(self.page(self.alice1)[0], 200)

    def test_invite_competition_and_username_collision(self):
        invite = self.invite()["invitation"]
        with ThreadPoolExecutor(max_workers=2) as pool:
            first = pool.submit(self.register, "carol", invite)
            second = pool.submit(self.register, "david", invite)
            outcomes = [first.result(), second.result()]
        self.assertEqual(sorted(code for code, _ in outcomes), [201, 403])

        invitations = [self.invite()["invitation"], self.invite()["invitation"]]
        with ThreadPoolExecutor(max_workers=2) as pool:
            first = pool.submit(self.register, "edward", invitations[0])
            second = pool.submit(self.register, "edward", invitations[1])
            outcomes = [first.result(), second.result()]
        self.assertEqual(sorted(code for code, _ in outcomes), [201, 409])
        loser = next(i for i, result in enumerate(outcomes) if result[0] == 409)
        self.assertEqual(outcomes[loser][1], {"error": "username_unavailable"})
        self.assertEqual(self.register("frank", invitations[loser])[0], 201)

    def test_invalid_revoked_and_expired_invites(self):
        invite = self.invite()
        self.cli("invite", "revoke", invite["id"])
        self.assertEqual(self.register("carol", invite["invitation"]), (403, {"error": "invalid_invitation"}))
        self.assertEqual(self.register("carol", "A" * 43), (403, {"error": "invalid_invitation"}))
        for body in ({"username": "Invalid", "invitation": "A" * 43},
                     {"username": "carol", "invitation": "bad"},
                     {"username": "carol", "invitation": "A" * 43, "extra": "x"}):
            self.assertEqual(self.request("POST", "/v1/account/register", value=body),
                             (400, {"error": "invalid_registration"}))
        expired = self.invite()
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("UPDATE account_invitations SET expires = 0 WHERE id = ?", (expired["id"],))
        self.assertEqual(self.register("carol", expired["invitation"]), (403, {"error": "invalid_invitation"}))

    def test_retire_disables_all_sessions_and_reserves_username(self):
        self.assertNotEqual(self.cli("account", "retire", "alice", "--confirm", "bob", check=False).returncode, 0)
        self.assertEqual(self.page(self.alice1)[0], 200)
        self.cli("account", "retire", "alice", "--confirm", "alice")
        self.assertEqual(self.page(self.alice1)[0], 401)
        self.assertEqual(self.page(self.alice2)[0], 401)
        self.assertEqual(self.request("POST", "/v1/session", basic="alice")[0], 401)
        self.assertEqual(self.page(self.bob)[0], 200)
        self.assertNotEqual(self.cli("account", "rotate", "alice", check=False).returncode, 0)
        self.assertNotEqual(self.cli("account", "create", "alice", check=False).returncode, 0)
        invitation = self.invite()["invitation"]
        self.assertEqual(self.register("alice", invitation), (409, {"error": "username_unavailable"}))
        self.assertEqual(self.register("carol", invitation)[0], 201)

    def test_restore_rejects_retirement_and_identity_rollback_and_revokes_invites(self):
        old_backup = self.backup()
        invitation = self.invite()["invitation"]
        status, created = self.register("carol", invitation)
        self.assertEqual(status, 201)
        self.keys["carol"] = created["key"]
        carol = self.login("carol")
        newer_backup = self.backup()
        self.stop_server()
        # A backup predating a newly created username cannot remove its reservation.
        self.assertNotEqual(self.restore(old_backup).returncode, 0)
        self.start_server()
        self.assertEqual(self.page(carol)[0], 200)
        pending = self.invite()["invitation"]
        self.cli("account", "retire", "alice", "--confirm", "alice")
        self.stop_server()
        self.assertNotEqual(self.restore(newer_backup).returncode, 0)
        retired_backup = self.backup()
        self.assertEqual(self.restore(retired_backup).returncode, 0)
        self.start_server()
        self.assertEqual(self.page(carol)[0], 401)
        self.assertEqual(self.request("POST", "/v1/session", basic="alice")[0], 401)
        self.assertEqual(self.register("david", pending), (403, {"error": "invalid_invitation"}))
        self.assertEqual(self.page(self.login("carol"))[0], 200)

    def test_restore_rejects_pre_rotation_credentials(self):
        previous = self.backup()
        self.cli("account", "rotate", "alice")
        self.stop_server()
        self.assertNotEqual(self.restore(previous).returncode, 0)
        self.start_server()
        self.assertEqual(self.request("POST", "/v1/session", basic="alice")[0], 401)
        self.assertEqual(self.page(self.bob)[0], 200)
