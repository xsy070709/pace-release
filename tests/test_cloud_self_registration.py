"""Bounded self-service registration, legacy keys, and app session isolation."""
import json
import os
import sqlite3
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from unittest.mock import patch
from wsgiref.validate import validator

from pace.cloud import account, create_app
from tests import test_cloud


class SelfRegistrationTests(unittest.TestCase):
    request = test_cloud.CloudTests.request

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.db = Path(folder.name) / "cloud.sqlite3"
        self.init("self_service", 5)
        self.alice = account(self.db, "create", "alice")
        self.bob = account(self.db, "create", "bob")

    def init(self, mode, limit=5):
        with patch.dict(os.environ, {"PACE_CLOUD_REGISTRATION_MODE": mode,
                                     "PACE_CLOUD_ACCOUNT_LIMIT": str(limit)}):
            self.app = validator(create_app(self.db))

    def register(self, user, password="Synthetic-Test!2026"):
        return self.request("POST", path="/v1/account/register", user=None,
                            body=json.dumps({"username": user, "password": password}).encode())

    def login(self, user, password):
        return self.request("POST", path="/v1/session", user=user, key=password)

    def test_explicit_mode_and_legacy_keys(self):
        self.init("invitation")
        self.assertEqual(self.request(path="/v1/account/register", user=None), (200, {"mode": "invitation"}))
        self.assertEqual(self.register("new_user")[0], 403)
        self.assertEqual(self.login("alice", self.alice)[0], 200)
        self.init("closed")
        self.assertEqual(self.register("new_user")[0], 403)
        self.init("self_service")
        self.assertEqual(self.request(path="/v1/account/register", user=None), (200, {"mode": "self_service"}))
        self.assertEqual(self.register("new_user", "short")[0], 400)
        self.assertEqual(self.register("new_user")[0], 201)
        self.assertEqual(self.register("new_user")[0], 409)
        self.assertEqual(self.login("new_user", "wrong-password!")[0], 401)
        self.assertEqual(self.login("new_user", "Synthetic-Test!2026")[0], 200)
        self.assertEqual(self.login("alice", self.alice)[0], 200)
        self.assertEqual(self.request(user="new_user", key="Synthetic-Test!2026")[0], 401)

    def test_password_isolation_and_two_sessions(self):
        password = "Synthetic-Test!2026"
        self.assertEqual(self.register("new_a", password)[0], 201)
        self.assertEqual(self.register("new_b", password)[0], 201)
        with closing(sqlite3.connect(self.db)) as db:
            rows = db.execute("SELECT key_digest FROM accounts WHERE username LIKE 'new_%' ORDER BY username").fetchall()
        self.assertEqual(len(rows), 2)
        self.assertNotEqual(rows[0], rows[1])
        self.assertNotIn(password.encode(), rows[0][0])
        a1 = self.login("new_a", password)[1]["token"]
        a2 = self.login("new_a", password)[1]["token"]
        b = self.login("new_b", password)[1]["token"]
        base = self.request(token=a1)[1]
        workspace = {"seq": 1, "data": [], "projects": [], "countdowns": [{"title":"synthetic", "day": 1}]}
        put = json.dumps({"revision":base["revision"], "stamp":base["stamp"], "workspace":workspace}).encode()
        self.assertEqual(self.request("PUT", token=a1, body=put)[0], 200)
        self.assertEqual(self.request(token=a2)[1]["workspace"], workspace)
        self.assertIsNone(self.request(token=b)[1]["workspace"])
        self.assertEqual(self.request("DELETE", token=a1, path="/v1/session")[0], 200)
        self.assertEqual(self.request(token=a1)[0], 401)
        self.assertEqual(self.request(token=a2)[0], 200)

    def test_concurrent_capacity_and_duplicate(self):
        self.init("self_service", 3)
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(self.register, ["same", "same", "other", "third"]))
        self.assertEqual([r[0] for r in results].count(201), 1)
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM accounts").fetchone()[0], 3)

    def test_rate_limit(self):
        for _ in range(30):
            self.assertEqual(self.register("invalid", "short")[0], 400)
        self.assertEqual(self.register("valid")[0], 429)
