"""Project descriptions through the local HTTPS entry point."""

import json
import os
import shutil
import sqlite3
import subprocess
import sys
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from urllib.parse import urlencode

from tests import test_cloud_project_groups as group_tests
from tests import test_cloud_schedule as schedule_tests
from tests import test_cloud_sync as sync_tests


@unittest.skipUnless(shutil.which("openssl"), "OpenSSL is needed to generate a test certificate")
class CloudProjectDescriptionHTTPTests(unittest.TestCase):
    setUp = sync_tests.CloudSyncHTTPTests.setUp
    start_server = sync_tests.CloudSyncHTTPTests.start_server
    stop_server = sync_tests.CloudSyncHTTPTests.stop_server
    request = sync_tests.CloudSyncHTTPTests.request
    login = sync_tests.CloudSyncHTTPTests.login
    snapshot = schedule_tests.CloudScheduleHTTPTests.snapshot
    put_snapshot = schedule_tests.CloudScheduleHTTPTests.put_snapshot
    migration_request = schedule_tests.CloudScheduleHTTPTests.migration_request
    migrate = schedule_tests.CloudScheduleHTTPTests.migrate
    change = schedule_tests.CloudScheduleHTTPTests.change
    mutation = staticmethod(schedule_tests.CloudScheduleHTTPTests.mutation)
    cutover = group_tests.CloudProjectGroupsHTTPTests.cutover
    upgrade = group_tests.CloudProjectGroupsHTTPTests.upgrade
    records = group_tests.CloudProjectGroupsHTTPTests.records

    def page(self, token, cursor=None, limit=None):
        query = {"project_description": 1}
        if cursor is not None:
            query["cursor"] = cursor
        if limit is not None:
            query["limit"] = limit
        return self.request("GET", "/v1/sync?" + urlencode(query), token=token)

    def edit(self, project, *, description=None, name="修改", include=True):
        payload = {**project["payload"], "fields": {**project["payload"]["fields"], "name": name}}
        if include:
            payload["fields"]["description"] = description
        else:
            payload["fields"].pop("description", None)
        return self.mutation(project["kind"], project["id"], project["version"], payload)

    def test_old_client_omission_preserves_description_and_clear_is_explicit(self):
        epoch, namespace, project, _ = self.cutover()
        add = self.edit(project, description="项目说明")
        code, result = self.change(self.alice1, epoch, namespace, add)
        self.assertEqual(code, 200, result)
        self.assertEqual(result["results"][0]["status"], "applied")
        saved = self.records(self.alice2)[project["id"]]
        self.assertEqual(saved["payload"]["fields"]["description"], "项目说明")

        legacy_page = sync_tests.CloudSyncHTTPTests.page
        before = next(row for row in legacy_page(self, self.alice2)[1]["changes"] if row["id"] == project["id"])
        self.assertNotIn("description", before["payload"]["fields"])
        old_update = self.edit(before, include=False, name="旧端改标题")
        self.assertEqual(self.change(self.alice2, epoch, namespace, old_update)[1]["results"][0]["status"], "applied")
        after = next(row for row in legacy_page(self, self.alice2)[1]["changes"] if row["id"] == project["id"])
        self.assertEqual(after["payload"], old_update["payload"])
        current = self.records(self.alice1)[project["id"]]
        self.assertEqual(current["payload"]["fields"]["description"], "项目说明")
        self.assertEqual(current["payload"]["fields"]["name"], "旧端改标题")

        stale = self.edit(saved, description="并发说明")
        status, conflict = self.change(self.alice1, epoch, namespace, stale)
        self.assertEqual(status, 200, conflict)
        self.assertEqual(conflict["results"][0]["status"], "conflict")
        self.assertEqual(self.change(self.alice1, epoch, namespace, stale), (status, conflict))
        cleared = self.edit(current, description="")
        status, result = self.change(self.alice1, epoch, namespace, cleared)
        self.assertEqual(status, 200, result)
        self.assertEqual(self.change(self.alice1, epoch, namespace, cleared), (status, result))
        self.assertEqual(self.records(self.alice2)[project["id"]]["payload"]["fields"]["description"], "")
        self.assertEqual(self.page(self.bob)[1]["changes"], [])

    def test_stable_group_upgrade_keeps_description_and_legacy_omission(self):
        epoch, namespace, project, _ = self.cutover()
        add = self.edit(project, description="分组说明")
        self.assertEqual(self.change(self.alice1, epoch, namespace, add)[1]["results"][0]["status"], "applied")
        self.assertEqual(self.upgrade(self.alice1, epoch, namespace, project["id"], 2)[0], 200)
        current = self.records(self.alice2)[project["id"]]
        self.assertEqual(current["payload"]["group_schema"], 2)
        self.assertEqual(current["payload"]["fields"]["description"], "分组说明")
        omitted = self.edit(current, include=False)
        self.assertEqual(self.change(self.alice2, epoch, namespace, omitted)[1]["results"][0]["status"], "applied")
        current = self.records(self.alice1)[project["id"]]
        self.assertEqual(current["payload"]["fields"]["description"], "分组说明")
        clear = self.edit(current, description="")
        self.assertEqual(self.change(self.alice1, epoch, namespace, clear)[1]["results"][0]["status"], "applied")
        self.assertEqual(self.records(self.alice2)[project["id"]]["payload"]["fields"]["description"], "")

    def test_concurrent_old_and_new_edits_cannot_silently_overwrite(self):
        epoch, namespace, project, _ = self.cutover()
        edit = self.edit(project, description="新说明", name="新端")
        old_edit = self.edit(project, include=False, name="旧端")
        with ThreadPoolExecutor(max_workers=2) as pool:
            pending = [pool.submit(self.change, token, epoch, namespace, mutation)
                       for token, mutation in ((self.alice1, edit), (self.alice2, old_edit))]
            results = [future.result() for future in pending]
        self.assertEqual([status for status, _ in results], [200, 200])
        self.assertEqual(sorted(body["results"][0]["status"] for _, body in results), ["applied", "conflict"])
        current = self.records(self.alice1)[project["id"]]
        if current["payload"]["fields"]["name"] == "新端":
            self.assertEqual(current["payload"]["fields"]["description"], "新说明")
        else:
            self.assertEqual(current["payload"]["fields"]["name"], "旧端")
            self.assertNotIn("description", current["payload"]["fields"])
            retry = self.edit(current, description="新说明", name="新端")
            self.assertEqual(self.change(self.alice1, epoch, namespace, retry)[1]["results"][0]["status"], "applied")
        self.assertEqual(self.records(self.alice2)[project["id"]]["payload"]["fields"]["description"], "新说明")

    def test_description_validation_and_new_identity(self):
        epoch, namespace, project, _ = self.cutover()
        for value in (None, 5, "x" * 4001):
            with self.subTest(value=type(value).__name__):
                self.assertEqual(self.change(self.alice1, epoch, namespace, self.edit(project, description=value))[0], 400)
        for extra in ({"desc": "legacy"}, {"apiKey": "secret"}):
            payload = {"fields": {**project["payload"]["fields"], **extra}}
            self.assertEqual(self.change(self.alice1, epoch, namespace,
                                         self.mutation(project["kind"], project["id"], 1, payload))[0], 400)
        accepted = self.edit(project, description="x" * 4000)
        self.assertEqual(self.change(self.alice1, epoch, namespace, accepted)[1]["results"][0]["status"], "applied")
        current = self.records(self.alice1)
        item_refs = [row for row in current.values() if row["payload"].get("project_id") == project["id"]]
        unlinks = [self.mutation(row["kind"], row["id"], row["version"], {**row["payload"], "project_id": None})
                   for row in item_refs]
        deleted = self.mutation(project["kind"], project["id"], 2, None)
        result = self.change(self.alice1, epoch, namespace, deleted, *unlinks)
        self.assertEqual(result[0], 200, result)
        replacement = self.mutation("schedule_project", str(uuid.uuid4()), 0,
                                    {"fields": {"name": project["payload"]["fields"]["name"], "groups": []}})
        self.assertEqual(self.change(self.alice1, epoch, namespace, replacement)[1]["results"][0]["status"], "applied")
        self.assertNotIn("description", self.records(self.alice2)[replacement["id"]]["payload"]["fields"])

    def test_preserved_description_counts_toward_full_payload_limit(self):
        epoch, namespace, project, _ = self.cutover()
        add = self.edit(project, description="字" * 4000)
        self.assertEqual(self.change(self.alice1, epoch, namespace, add)[1]["results"][0]["status"], "applied")
        before = self.records(self.alice1)[project["id"]]
        old = self.edit(before, include=False)
        old["payload"]["fields"]["groups"] = ["甲" * 1800]
        self.assertEqual(self.change(self.alice2, epoch, namespace, old), (413, {"error": "record_too_large"}))
        self.assertEqual(self.records(self.alice2)[project["id"]], before)

    def test_old_snapshot_rejects_description_writes_and_migrates_legacy_alias(self):
        clean = self.snapshot()
        self.assertEqual(self.put_snapshot(clean, self.alice1)[0], 200)
        for field in ("description", "desc"):
            with self.subTest(field=field):
                contaminated = self.snapshot()
                contaminated["projects"][0][field] = "旧说明"
                for auth in ({"token": self.alice1}, {"basic": "alice"}):
                    result = self.put_snapshot(contaminated, **auth)
                    self.assertEqual(result, (409, {"error": "project_description_requires_cutover"}))
        legacy = self.snapshot()
        legacy["projects"][0]["desc"] = "旧说明"
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("UPDATE accounts SET workspace=? WHERE username='alice'", (json.dumps(legacy),))
        self.assertEqual(self.put_snapshot(clean, self.alice1), (409, {"error": "project_description_requires_cutover"}))
        request = self.migration_request(self.alice1)
        self.assertEqual(self.migrate(request, self.alice1)[0], 200)
        project = next(row for row in self.page(self.alice1)[1]["changes"] if row["kind"] == "schedule_project")
        self.assertEqual(project["payload"]["fields"]["description"], "旧说明")
        self.assertNotIn("desc", project["payload"]["fields"])

    def test_snapshot_alias_conflicts_and_empty_values(self):
        for description, desc, success in (("相同", "相同", True), ("", "", True), ("甲", "乙", False)):
            with self.subTest(description=description, desc=desc):
                name = "alice" if description == "相同" else ("bob" if success else "carol")
                if name == "carol":
                    from pace.cloud import account
                    self.keys[name] = account(self.db, "create", name)
                token = self.login(name)
                legacy = self.snapshot()
                legacy["projects"][0].update(description=description, desc=desc)
                with closing(sqlite3.connect(self.db)) as db, db:
                    db.execute("UPDATE accounts SET workspace=? WHERE username=?", (json.dumps(legacy), name))
                request = self.migration_request(token)
                status, result = self.migrate(request, token)
                if success:
                    self.assertEqual(status, 200, result)
                    project = next(row for row in self.page(token)[1]["changes"] if row["kind"] == "schedule_project")
                    self.assertEqual(project["payload"]["fields"]["description"], description)
                else:
                    self.assertEqual((status, result), (409, {"error": "invalid_schedule_snapshot"}))
                    self.assertEqual(self.page(token)[1]["changes"], [])
                    self.assertEqual(self.request("GET", "/v1/workspace", token=token)[1]["workspace"], legacy)

    def test_backup_restore_rejects_old_epoch_after_description_clear(self):
        epoch, namespace, project, _ = self.cutover()
        edit = self.edit(project, description="保留")
        self.assertEqual(self.change(self.alice1, epoch, namespace, edit)[0], 200)
        updated = self.records(self.alice1)[project["id"]]
        clear = self.edit(updated, description="")
        self.assertEqual(self.change(self.alice1, epoch, namespace, clear)[0], 200)
        env = {**os.environ, "PACE_CLOUD_DB": str(self.db)}
        backup = subprocess.check_output([sys.executable, str(sync_tests.SCRIPTS / "backup.py")], env=env)
        stale = self.edit(updated, description="旧值")
        self.stop_server()
        subprocess.run([sys.executable, str(sync_tests.SCRIPTS / "restore.py")], env=env, input=backup,
                       capture_output=True, check=True)
        self.start_server()
        fresh = self.login("alice")
        self.assertEqual(self.change(fresh, epoch, namespace, stale), (409, {"error": "reset_required"}))
        self.assertEqual(self.records(fresh)[project["id"]]["payload"]["fields"]["description"], "")
