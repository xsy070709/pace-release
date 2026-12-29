"""Stable project groups exercised through the local HTTPS service."""

import os
import shutil
import subprocess
import sys
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor

from tests import test_cloud_schedule as schedule_tests
from tests import test_cloud_sync as sync_tests


@unittest.skipUnless(shutil.which("openssl"), "OpenSSL is needed to generate a test certificate")
class CloudProjectGroupsHTTPTests(unittest.TestCase):
    setUp = sync_tests.CloudSyncHTTPTests.setUp
    start_server = sync_tests.CloudSyncHTTPTests.start_server
    stop_server = sync_tests.CloudSyncHTTPTests.stop_server
    request = sync_tests.CloudSyncHTTPTests.request
    login = sync_tests.CloudSyncHTTPTests.login
    page = sync_tests.CloudSyncHTTPTests.page
    snapshot = schedule_tests.CloudScheduleHTTPTests.snapshot
    put_snapshot = schedule_tests.CloudScheduleHTTPTests.put_snapshot
    migration_request = schedule_tests.CloudScheduleHTTPTests.migration_request
    migrate = schedule_tests.CloudScheduleHTTPTests.migrate
    change = schedule_tests.CloudScheduleHTTPTests.change
    mutation = staticmethod(schedule_tests.CloudScheduleHTTPTests.mutation)

    def cutover(self):
        snapshot = self.snapshot()
        snapshot["projects"][0]["groups"] = ["同名", "同名"]
        snapshot["data"][1]["group"] = 1
        self.assertEqual(self.put_snapshot(snapshot, self.alice1)[0], 200)
        request = self.migration_request(self.alice1)
        status, result = self.migrate(request, self.alice1)
        self.assertEqual(status, 200, result)
        epoch, namespace = request["epoch"], result["schedule"]["namespace"]
        changes = self.page(self.alice1)[1]["changes"]
        project = next(record for record in changes if record["kind"] == "schedule_project")
        task = next(record for record in changes if record["payload"]["fields"].get("task") is True)
        return epoch, namespace, project, task

    def upgrade(self, token, epoch, namespace, project_id, base_version):
        return self.request("POST", f"/v1/schedule/projects/{project_id}/groups/upgrade", token=token, value={
            "epoch": epoch, "schedule_namespace": namespace, "base_version": base_version,
        })

    def records(self, token):
        return {record["id"]: record for record in self.page(token)[1]["changes"]}

    def test_explicit_upgrade_preserves_duplicate_names_and_fences_old_clients(self):
        epoch, namespace, project, task = self.cutover()
        old_task = self.mutation(task["kind"], task["id"], task["version"], task["payload"])
        old_project = self.mutation(project["kind"], project["id"], project["version"], project["payload"])
        # Old projects accept a tail append until explicitly upgraded.
        previous = project["payload"]
        appended = {"fields": {**previous["fields"], "groups": ["同名", "同名", "末尾"]}}
        append_op = self.mutation(project["kind"], project["id"], project["version"], appended)
        self.assertEqual(self.change(self.alice1, epoch, namespace, append_op)[1]["results"][0]["status"], "applied")
        # CAS protects the cutover against stale project snapshots.
        self.assertEqual(self.upgrade(self.alice1, epoch, namespace, project["id"], 1)[0], 409)
        result = self.upgrade(self.alice1, epoch, namespace, project["id"], 2)
        self.assertEqual(result, (200, {"epoch": epoch, "project_id": project["id"], "version": 3}))
        self.assertEqual(self.upgrade(self.alice2, epoch, namespace, project["id"], 2), result)
        self.assertEqual(self.upgrade(self.bob, epoch, namespace, project["id"], 2)[0], 409)
        changes = self.records(self.alice2)
        migrated_project, migrated_task = changes[project["id"]], changes[task["id"]]
        group_ids = [str(uuid.uuid5(uuid.UUID(project["id"]), f"group:{index}")) for index in range(3)]
        self.assertEqual(migrated_project["payload"]["groups"], [
            {"id": group_ids[0], "name": "同名"}, {"id": group_ids[1], "name": "同名"},
            {"id": group_ids[2], "name": "末尾"},
        ])
        self.assertEqual(migrated_project["payload"]["group_schema"], 2)
        self.assertEqual(migrated_task["payload"]["group_id"], group_ids[1])
        self.assertNotIn("group", migrated_task["payload"]["fields"])
        self.assertEqual(migrated_task["version"], task["version"] + 1)
        stale = self.change(self.alice2, epoch, namespace, old_task, old_project)
        self.assertEqual(stale[0], 200, stale)
        self.assertEqual([item["status"] for item in stale[1]["results"]], ["conflict", "conflict"])
        offline_new = self.mutation("schedule_item", str(uuid.uuid4()), 0, {
            "project_id": project["id"], "fields": {"t": "离线", "task": True, "s": 0, "e": 0, "group": 0},
        })
        self.assertEqual(self.change(self.alice2, epoch, namespace, offline_new),
                         (409, {"error": "group_schema_conflict"}))
        offline_new["payload"]["fields"].pop("group")
        offline_new["op_id"] = str(uuid.uuid4())
        self.assertEqual(self.change(self.alice2, epoch, namespace, offline_new),
                         (409, {"error": "group_schema_conflict"}))
        self.assertNotIn(offline_new["id"], self.records(self.alice2))

    def test_reorder_rename_and_delete_require_valid_atomic_references(self):
        epoch, namespace, project, task = self.cutover()
        self.assertEqual(self.upgrade(self.alice1, epoch, namespace, project["id"], 1)[0], 200)
        current = self.records(self.alice1)
        project, task = current[project["id"]], current[task["id"]]
        left, right = project["payload"]["groups"]
        extra = {"id": str(uuid.uuid4()), "name": "同名"}
        payload = {**project["payload"], "groups": [right, {**left, "name": "改名"}, extra]}
        edit = self.mutation(project["kind"], project["id"], project["version"], payload)
        self.assertEqual(self.change(self.alice1, epoch, namespace, edit)[1]["results"][0]["status"], "applied")
        current = self.records(self.alice2)
        self.assertEqual(current[task["id"]]["payload"]["group_id"], right["id"])
        # Both clients saw version 2. Removing a referenced ID cannot leave a dangling task.
        drop = self.mutation(project["kind"], project["id"], project["version"] + 1,
                             {**payload, "groups": [payload["groups"][1], extra]})
        self.assertEqual(self.change(self.alice1, epoch, namespace, drop),
                         (409, {"error": "schedule_group_missing"}))
        rebind = self.mutation(task["kind"], task["id"], task["version"], {**task["payload"], "group_id": left["id"]})
        status, response = self.change(self.alice2, epoch, namespace, drop, rebind)
        self.assertEqual(status, 200, response)
        self.assertEqual([item["status"] for item in response["results"]], ["applied", "applied"])
        current = self.records(self.alice1)
        self.assertEqual(current[task["id"]]["payload"]["group_id"], left["id"])
        stale_add = self.mutation("schedule_item", str(uuid.uuid4()), 0, {
            "project_id": project["id"], "group_id": right["id"], "fields": {"t": "旧分组", "task": True, "s": 0, "e": 0},
        })
        self.assertEqual(self.change(self.alice1, epoch, namespace, stale_add),
                         (409, {"error": "schedule_group_missing"}))
        reused = self.mutation(project["kind"], project["id"], project["version"] + 2, payload)
        self.assertEqual(self.change(self.alice1, epoch, namespace, reused), (409, {"error": "group_id_reused"}))

    def test_restore_rejects_older_authority_and_fences_old_epoch(self):
        epoch, namespace, project, task = self.cutover()
        env = {**os.environ, "PACE_CLOUD_DB": str(self.db)}
        backup = lambda: subprocess.check_output([sys.executable, str(sync_tests.SCRIPTS / "backup.py")], env=env)
        old = backup()
        self.assertEqual(self.upgrade(self.alice1, epoch, namespace, project["id"], 1)[0], 200)
        before_history = backup()
        current = self.records(self.alice1)[project["id"]]
        extra = {"id": str(uuid.uuid4()), "name": "新增"}
        payload = {**current["payload"], "groups": current["payload"]["groups"] + [extra]}
        edit = self.mutation(project["kind"], project["id"], current["version"], payload)
        self.assertEqual(self.change(self.alice1, epoch, namespace, edit)[1]["results"][0]["status"], "applied")
        upgraded = backup()
        late_payload = {**payload, "groups": [*payload["groups"][:-1], {**extra, "name": "更名"}]}
        late = self.mutation(project["kind"], project["id"], current["version"] + 1, late_payload)
        self.assertEqual(self.change(self.alice1, epoch, namespace, late)[1]["results"][0]["status"], "applied")
        cursor = self.page(self.alice1)[1]["cursor"]
        self.stop_server()
        restore = lambda value: subprocess.run([sys.executable, str(sync_tests.SCRIPTS / "restore.py")],
                                               env=env, input=value, capture_output=True)
        self.assertNotEqual(restore(old).returncode, 0)
        missing_history = restore(before_history)
        self.assertNotEqual(missing_history.returncode, 0)
        self.assertIn(b"Backup would revert project group history", missing_history.stderr)
        accepted = restore(upgraded)
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        self.start_server()
        fresh = self.login("alice")
        self.assertEqual(self.page(fresh, cursor)[0], 409)
        self.assertEqual(self.upgrade(fresh, epoch, namespace, project["id"], 1),
                         (409, {"error": "reset_required"}))
        self.assertEqual(self.change(fresh, epoch, namespace, late), (409, {"error": "reset_required"}))
        current = self.records(fresh)
        self.assertEqual(current[project["id"]]["payload"]["group_schema"], 2)
        self.assertEqual(current[project["id"]]["version"], late["base_version"])
        self.assertIn(extra, current[project["id"]]["payload"]["groups"])
        self.assertIn("group_id", current[task["id"]]["payload"])

    def test_concurrent_upgrade_and_legacy_creation_never_misbinds(self):
        epoch, namespace, project, task = self.cutover()
        pending = self.mutation("schedule_item", str(uuid.uuid4()), 0, {
            "project_id": project["id"],
            "fields": {"t": "离线任务", "task": True, "s": 0, "e": 0, "group": 0},
        })
        with ThreadPoolExecutor(max_workers=2) as pool:
            upgrade = pool.submit(self.upgrade, self.alice1, epoch, namespace, project["id"], 1)
            write = pool.submit(self.change, self.alice2, epoch, namespace, pending)
            upgraded, written = upgrade.result(), write.result()
        self.assertEqual(upgraded[0], 200, upgraded)
        current = self.records(self.alice1)
        if written[0] == 200:
            self.assertEqual(written[1]["results"][0]["status"], "applied")
            self.assertEqual(current[pending["id"]]["payload"]["group_id"],
                             str(uuid.uuid5(uuid.UUID(project["id"]), "group:0")))
        else:
            self.assertEqual(written, (409, {"error": "group_schema_conflict"}))
            self.assertNotIn(pending["id"], current)
        self.assertEqual(current[task["id"]]["payload"]["group_id"],
                         str(uuid.uuid5(uuid.UUID(project["id"]), "group:1")))

    def test_native_v2_creation_and_schema_boundaries(self):
        epoch, namespace, project, _ = self.cutover()
        group_id = str(uuid.uuid4())
        v2_payload = {"group_schema": 2, "fields": {"name": "新项目"},
                      "groups": [{"id": group_id, "name": "分组"}]}
        bypass = self.mutation(project["kind"], project["id"], 1, v2_payload)
        self.assertEqual(self.change(self.alice1, epoch, namespace, bypass),
                         (409, {"error": "group_upgrade_required"}))
        native = self.mutation("schedule_project", str(uuid.uuid4()), 0, v2_payload)
        self.assertEqual(self.change(self.alice1, epoch, namespace, native)[1]["results"][0]["status"], "applied")
        downgrade = self.mutation(native["kind"], native["id"], 1, {"fields": {"name": "新项目", "groups": ["分组"]}})
        self.assertEqual(self.change(self.alice2, epoch, namespace, downgrade),
                         (409, {"error": "group_schema_conflict"}))
        wrong_schema = self.mutation("schedule_item", str(uuid.uuid4()), 0, {
            "project_id": project["id"], "group_id": group_id,
            "fields": {"t": "分组任务", "task": True, "s": 0, "e": 0},
        })
        self.assertEqual(self.change(self.alice1, epoch, namespace, wrong_schema),
                         (409, {"error": "group_schema_conflict"}))
        task = self.mutation("schedule_item", str(uuid.uuid4()), 0, {
            "project_id": native["id"], "group_id": group_id,
            "fields": {"t": "新任务", "task": True, "s": 0, "e": 0},
        })
        self.assertEqual(self.change(self.alice2, epoch, namespace, task)[1]["results"][0]["status"], "applied")
        delete_task = self.mutation(task["kind"], task["id"], 1, None)
        delete_group = self.mutation(native["kind"], native["id"], 1, {**v2_payload, "groups": []})
        removed = self.change(self.alice1, epoch, namespace, delete_group, delete_task)
        self.assertEqual(removed[0], 200, removed)
        self.assertEqual([row["status"] for row in removed[1]["results"]], ["applied", "applied"])
        reuse = self.mutation(native["kind"], native["id"], 2, v2_payload)
        self.assertEqual(self.change(self.alice2, epoch, namespace, reuse), (409, {"error": "group_id_reused"}))

    def test_upgrade_more_than_one_sync_batch_of_tasks(self):
        snapshot = self.snapshot()
        snapshot["data"].extend({"id": index, "t": f"任务 {index}", "task": True,
                                 "s": 0, "e": 0, "p": 1, "group": 0}
                                for index in range(9, 60))
        snapshot["seq"] = 59
        self.assertEqual(self.put_snapshot(snapshot, self.alice1)[0], 200)
        request = self.migration_request(self.alice1)
        epoch = request["epoch"]
        namespace = self.migrate(request, self.alice1)[1]["schedule"]["namespace"]
        page = self.page(self.alice1, limit=100)[1]
        project = next(row for row in page["changes"] if row["kind"] == "schedule_project")
        result = self.upgrade(self.alice1, epoch, namespace, project["id"], 1)
        self.assertEqual(result[0], 200, result)
        changed = self.page(self.alice1, page["cursor"], limit=100)[1]["changes"]
        self.assertEqual(len(changed), 53)  # 52 tasks and their project.
        tasks = [row for row in changed if row["kind"] == "schedule_item"]
        self.assertEqual(len(tasks), 52)
        expected = str(uuid.uuid5(uuid.UUID(project["id"]), "group:0"))
        self.assertTrue(all(row["version"] == 2 and row["payload"]["group_id"] == expected for row in tasks))
