"""Synthetic tests for #59 Windows embedded assistant scope isolation and explicit legacy migration."""
import hashlib
import json
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from pace.embedded import Embedded
from pace.provider import Provider


def _scope(origin, username):
    raw = json.dumps([origin, username], separators=(",", ":"), ensure_ascii=False)
    return "acct_" + hashlib.sha256(raw.encode("utf-8")).hexdigest()[:32]


class AssistantIsolationTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.root = Path(self.folder.name)

    def _chat(self, app, text):
        return app.dispatch("assistant_preview", {
            "text": text, "group": "", "events": [], "previous": None, "range": None})

    def test_anonymous_and_accounts_are_isolated_across_restarts(self):
        scope_a = _scope("https://server-one.example", "alice")
        scope_b = _scope("https://server-one.example", "bob")
        scope_a2 = _scope("https://server-two.example", "alice")

        local = Embedded(self.root, scope="local")
        self._chat(local, "记住 匿名习惯=早上散步")
        self._chat(local, "新对话 匿名线程")

        # Account A must NOT inherit anonymous legacy history automatically.
        app_a = Embedded(self.root, scope=scope_a)
        state_a0 = app_a.dispatch("assistant_state", {})
        self.assertEqual(state_a0["memories"], [])
        self.assertEqual(state_a0["messages"], [])
        self.assertEqual(state_a0["current"], "默认")
        self.assertTrue(state_a0["legacyAvailable"])

        self._chat(app_a, "记住 A偏好=周二上午开会")
        self._chat(app_a, "新对话 A项目")

        # Account B and same-name account on another server must not see A or local.
        app_b = Embedded(self.root, scope=scope_b)
        state_b = app_b.dispatch("assistant_state", {})
        self.assertEqual(state_b["memories"], [])
        self.assertEqual(state_b["current"], "默认")
        self._chat(app_b, "记住 B偏好=周五下午评审")

        app_a2 = Embedded(self.root, scope=scope_a2)
        self.assertEqual(app_a2.dispatch("assistant_state", {})["memories"], [])

        # Reopening A sees only A's data; local still holds local's data.
        reopened_a = Embedded(self.root, scope=scope_a).dispatch("assistant_state", {})
        self.assertEqual(reopened_a["current"], "A项目")
        self.assertEqual(reopened_a["memories"], [{"key": "A偏好", "value": "周二上午开会"}])
        self.assertFalse(reopened_a["legacyAvailable"])

        reopened_local = Embedded(self.root, scope="local").dispatch("assistant_state", {})
        self.assertEqual(reopened_local["current"], "匿名线程")
        self.assertEqual(reopened_local["memories"], [{"key": "匿名习惯", "value": "早上散步"}])
        self.assertFalse(reopened_local["legacyAvailable"])

        # Raw account/origin names must never appear in filesystem paths.
        paths = [str(p) for p in self.root.rglob("*")]
        for sensitive in ("alice", "bob", "server-one", "server-two"):
            self.assertFalse(any(sensitive in p for p in paths), paths)

    def test_invalid_scope_is_rejected(self):
        for bad in ("", "..", "../escape", "acct_short", "alice", "acct_" + "G" * 32):
            with self.assertRaises(ValueError, msg=bad):
                Embedded(self.root, scope=bad)

    def test_explicit_legacy_migration_copies_safely_and_preserves_local(self):
        scope_a = _scope("https://server-one.example", "alice")
        scope_b = _scope("https://server-one.example", "bob")

        local = Embedded(self.root, scope="local")
        self._chat(local, "记住 旧偏好=番茄钟")
        self._chat(local, "新对话 旧项目")

        # Cannot migrate into local itself.
        with self.assertRaises(ValueError):
            local.dispatch("assistant_migrate_legacy", {})

        # Account A explicitly migrates local legacy store.
        app_a = Embedded(self.root, scope=scope_a)
        migrated = app_a.dispatch("assistant_migrate_legacy", {})
        self.assertEqual(migrated["current"], "旧项目")
        self.assertEqual(migrated["memories"], [{"key": "旧偏好", "value": "番茄钟"}])
        self.assertFalse(migrated["legacyAvailable"])

        # Original anonymous database remains intact and independent.
        self._chat(app_a, "记住 A新增=独立保存")
        local_after = Embedded(self.root, scope="local").dispatch("assistant_state", {})
        self.assertEqual(local_after["current"], "旧项目")
        self.assertEqual(local_after["memories"], [{"key": "旧偏好", "value": "番茄钟"}])

        # Account B already has data -> refuse overwrite.
        app_b = Embedded(self.root, scope=scope_b)
        self._chat(app_b, "记住 B已有=不覆盖")
        with self.assertRaises(ValueError):
            app_b.dispatch("assistant_migrate_legacy", {})
        self.assertEqual(
            app_b.dispatch("assistant_state", {})["memories"],
            [{"key": "B已有", "value": "不覆盖"}],
        )

    def test_legacy_without_used_table_cannot_replay_tools_or_copy_unrelated_settings(self):
        old = Embedded(self.root)
        old.memory.record_workspace("默认", 0, "note", "create", [7], "笔记", "保存成功")
        db = sqlite3.connect(old.memory.path)
        try:
            db.execute("DROP TABLE workspace_used")
            db.execute("INSERT INTO settings VALUES('synthetic-device-only', 'not-history')")
            db.commit()
        finally:
            db.close()
        account = Embedded(self.root, _scope("https://example.org", "alice"))
        account.dispatch("assistant_migrate_legacy", {})
        self.assertEqual(account.memory.workspace_context("默认"), (1, []))
        self.assertEqual(account.memory.history("默认")[0]["assistant"], "保存成功")
        with account.memory._connect() as db:
            self.assertIsNone(db.execute("SELECT 1 FROM settings WHERE key='synthetic-device-only'").fetchone())
        self.assertEqual(len(Embedded(self.root).memory.workspace_context("默认")[1]), 1)

    def test_migration_rollback_on_concurrent_target_change_and_sql_failure(self):
        old = Embedded(self.root)
        self._chat(old, "记住 旧偏好=合成内容")
        key = _scope("https://example.org", "alice")
        first, second = Embedded(self.root, key), Embedded(self.root, key)
        self.assertTrue(first._legacy_available())
        with second.memory._connect() as db:
            db.execute("CREATE TRIGGER stop_import BEFORE INSERT ON facts "
                       "BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")
        with self.assertRaises(sqlite3.DatabaseError):
            first.dispatch("assistant_migrate_legacy", {})
        self.assertEqual(second.memory.history("默认"), [])
        self.assertEqual(second.memory.facts(), {})
        with second.memory._connect() as db:
            db.execute("DROP TRIGGER stop_import")
        self._chat(second, "记住 账号记录=保留")
        with self.assertRaises(ValueError):
            first.dispatch("assistant_migrate_legacy", {})
        self.assertEqual(first.memory.facts(), {"账号记录": "保留"})
        self.assertEqual(old.memory.facts(), {"旧偏好": "合成内容"})

    def test_subprocess_isolation_and_shared_device_provider(self):
        scope_a = _scope("https://server-one.example", "alice")
        scope_b = _scope("https://server-one.example", "bob")

        with patch("pace.provider._dpapi", side_effect=lambda data, decrypt=False: data[::-1]), \
             patch("pace.codex_provider.status", return_value="ready"):
            Provider(self.root).set(
                provider="custom",
                baseUrl="https://example.com/v1",
                model="synth-model",
                apiKey="synthetic-secret-token",
            )

        def run_cli(scope, requests):
            proc = subprocess.run(
                [sys.executable, "-m", "pace.embedded", "--folder", str(self.root), "--scope", scope],
                input="\n".join(json.dumps(r, ensure_ascii=False) for r in requests) + "\n",
                capture_output=True,
                encoding="utf-8",
                timeout=20,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            return [json.loads(line) for line in proc.stdout.splitlines()]

        out_a = run_cli(scope_a, [
            {"op": "assistant_preview", "body": {"text": "记住 颜色=蓝", "group": "", "events": [], "previous": None, "range": None}},
            {"op": "assistant_state", "body": {}},
            {"op": "provider_get", "body": {}},
        ])
        out_b = run_cli(scope_b, [
            {"op": "assistant_state", "body": {}},
            {"op": "provider_get", "body": {}},
        ])
        self.assertEqual(out_a[1]["memories"], [{"key": "颜色", "value": "蓝"}])
        self.assertEqual(out_b[0]["memories"], [])
        self.assertEqual(out_a[2]["model"], "synth-model")
        self.assertEqual(out_b[1]["model"], "synth-model")
        self.assertNotIn("synthetic-secret-token", json.dumps(out_a) + json.dumps(out_b))

        # Verify scope sqlite file has no provider credential.
        db_a = self.root / "scopes" / scope_a / "assistant.sqlite3"
        self.assertTrue(db_a.exists())
        conn = sqlite3.connect(db_a)
        try:
            dump = "\n".join(conn.iterdump())
        finally:
            conn.close()
        self.assertNotIn("synthetic-secret-token", dump)


if __name__ == "__main__":
    unittest.main()
