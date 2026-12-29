"""Exercise schedule authority cutover through the loopback HTTPS service."""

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

from tests import test_cloud_sync as sync_tests


@unittest.skipUnless(shutil.which("openssl"), "OpenSSL is needed to generate a test certificate")
class CloudScheduleHTTPTests(unittest.TestCase):
    setUp = sync_tests.CloudSyncHTTPTests.setUp
    start_server = sync_tests.CloudSyncHTTPTests.start_server
    stop_server = sync_tests.CloudSyncHTTPTests.stop_server
    request = sync_tests.CloudSyncHTTPTests.request
    login = sync_tests.CloudSyncHTTPTests.login
    page = sync_tests.CloudSyncHTTPTests.page
    write = sync_tests.CloudSyncHTTPTests.write

    def snapshot(self):
        return {"seq": 8, "projects": [{"idx": 1, "name": "工作", "groups": ["客户"]}],
                "countdowns": [{"id": 3, "day": 20, "title": "交付"}, {"day": 21, "title": "出发"}],
                "data": [
                    {"id": 2, "t": "全天", "d": 15, "endDay": 17, "all_day": True, "p": 1},
                    {"id": 4, "t": "任务", "task": True, "done": False, "d": None,
                     "s": 0, "e": 0, "due": 17, "p": 1, "group": 0},
                    {"id": 5, "t": "跨日", "d": 14, "s": 1380, "e": 60, "endDay": 15,
                     "series": 8, "seriesDay": 13, "until": 21, "rep": "weekly",
                     "device_uid": "a" * 32},
                ]}

    def put_snapshot(self, snapshot, token=None, *, prior=None, basic=None):
        if prior is None:
            code, prior = self.request("GET", "/v1/workspace", token=token, basic=basic)
            self.assertEqual(code, 200, prior)
        return self.request("PUT", "/v1/workspace", token=token, basic=basic,
                            value={**prior, "workspace": snapshot})

    def migration_request(self, token):
        code, existing = self.request("GET", "/v1/workspace", token=token)
        self.assertEqual(code, 200, existing)
        return {"epoch": self.page(token)[1]["epoch"], "revision": existing["revision"], "stamp": existing["stamp"]}

    def migrate(self, request, token):
        return self.request("POST", "/v1/schedule/migrate", token=token, value=request)

    def change(self, token, epoch, namespace, *mutations):
        return self.request("POST", "/v1/sync", token=token, value={
            "epoch": epoch, "receipt_floor": 0, "schedule_namespace": namespace, "mutations": list(mutations),
        })

    @staticmethod
    def mutation(kind, record_id, base, payload):
        return {"kind": kind, "id": record_id, "base_version": base, "payload": payload, "op_id": str(uuid.uuid4())}

    def test_cutover_preserves_snapshot_and_exposes_one_authority(self):
        original = self.snapshot()
        code, saved = self.put_snapshot(original, self.alice1)
        self.assertEqual(code, 200, saved)
        request = self.migration_request(self.alice1)
        epoch = request["epoch"]
        note = sync_tests.mutation()
        self.assertEqual(self.write(self.alice1, epoch, note)[0], 200)
        new_item = self.mutation("schedule_item", str(uuid.uuid4()), 0, {"fields": {"t": "early", "s": 1, "e": 2}})
        self.assertEqual(self.change(self.alice1, epoch, str(uuid.uuid4()), new_item),
                         (409, {"error": "schedule_not_enabled"}))
        code, result = self.migrate(request, self.alice1)
        self.assertEqual(code, 200, result)
        self.assertEqual(self.migrate(request, self.alice2), (code, result))
        namespace = uuid.UUID(result["schedule"]["namespace"])
        self.assertEqual(self.page(self.alice2)[1]["schedule"], result["schedule"])
        changes = self.page(self.alice2)[1]["changes"]
        self.assertEqual(len(changes), 7)
        by_id = {row["id"]: row for row in changes}
        project_id = str(uuid.uuid5(namespace, "schedule_project:1"))
        event_id = str(uuid.uuid5(namespace, "schedule_item:2"))
        self.assertEqual(by_id[event_id]["payload"], {
            "fields": {"t": "全天", "d": 15, "endDay": 17, "all_day": True}, "project_id": project_id,
        })
        self.assertEqual(by_id[event_id]["legacy_position"], 0)
        task = by_id[str(uuid.uuid5(namespace, "schedule_item:4"))]["payload"]
        self.assertEqual(task["project_id"], project_id)
        self.assertIsNone(task["fields"]["d"])
        self.assertEqual(task["fields"]["due"], 17)
        recurrence = by_id[str(uuid.uuid5(namespace, "schedule_item:5"))]["payload"]
        self.assertEqual(recurrence["series_id"], str(uuid.uuid5(namespace, "schedule_series:8")))
        self.assertEqual(recurrence["fields"]["e"], 60)
        self.assertEqual(recurrence["fields"]["endDay"], 15)
        self.assertEqual(recurrence["fields"]["seriesDay"], 13)
        self.assertEqual(recurrence["fields"]["device_uid"], "a" * 32)
        self.assertIn(str(uuid.uuid5(namespace, "schedule_countdown:position:1")), by_id)
        for auth in ({"token": self.alice1}, {"basic": "alice"}):
            self.assertEqual(self.request("GET", "/v1/workspace", **auth), (409, {"error": "workspace_migrated"}))
        self.assertEqual(self.put_snapshot(original, self.alice1, prior=saved), (409, {"error": "workspace_migrated"}))
        self.assertEqual(self.put_snapshot(original, basic="alice", prior={"revision": saved["revision"]}),
                         (409, {"error": "workspace_migrated"}))
        with closing(sqlite3.connect(self.db)) as db, db:
            with self.assertRaisesRegex(sqlite3.IntegrityError, "workspace migrated"):
                db.execute("UPDATE accounts SET revision = revision + 1 WHERE username = 'alice'")
        self.assertEqual(self.change(self.bob, epoch, str(namespace), new_item)[0], 409)
        self.assertEqual(self.page(self.bob)[1]["changes"], [])
        self.assertEqual(self.put_snapshot(original, self.bob)[0], 200)

    def test_failed_cutovers_leave_workspace_and_feed_unchanged(self):
        invalid = self.snapshot()
        invalid["data"][0]["p"] = 99
        self.assertEqual(self.put_snapshot(invalid, self.alice1)[0], 200)
        old = self.migration_request(self.alice1)
        self.assertEqual(self.migrate(old, self.alice1), (409, {"error": "invalid_schedule_snapshot"}))
        self.assertEqual(self.page(self.alice1)[1]["changes"], [])
        self.assertEqual(self.request("GET", "/v1/workspace", token=self.alice1)[1]["workspace"], invalid)
        self.assertEqual(self.put_snapshot(self.snapshot(), self.alice2)[0], 200)
        self.assertEqual(self.migrate(old, self.alice1), (409, {"error": "revision_conflict"}))
        self.assertEqual(self.page(self.alice1)[1]["changes"], [])

    def test_concurrent_legacy_write_or_cutover_wins(self):
        original = self.snapshot()
        self.assertEqual(self.put_snapshot(original, self.alice1)[0], 200)
        prior = self.request("GET", "/v1/workspace", token=self.alice2)[1]
        request = self.migration_request(self.alice1)
        with ThreadPoolExecutor(max_workers=2) as pool:
            cutover = pool.submit(self.migrate, request, self.alice1)
            writer = pool.submit(self.put_snapshot, original, self.alice2, prior=prior)
            cut, update = cutover.result(), writer.result()
        self.assertEqual(sorted([cut[0], update[0]]), [200, 409])
        if cut[0] == 200:
            self.assertEqual(update[1]["error"], "workspace_migrated")
            self.assertEqual(len(self.page(self.alice1)[1]["changes"]), 6)
        else:
            self.assertEqual(cut[1]["error"], "revision_conflict")
            self.assertEqual(self.page(self.alice1)[1]["changes"], [])

    def test_migration_rejects_invalid_group_including_default_zero(self):
        for groups, index in ((["甲"], 1), (["甲"], -1), ([], None)):
            with self.subTest(groups=groups, index=index):
                snapshot = self.snapshot()
                snapshot["projects"][0]["groups"] = groups
                task = snapshot["data"][1]
                if index is None:
                    task.pop("group")
                else:
                    task["group"] = index
                self.assertEqual(self.put_snapshot(snapshot, self.alice1)[0], 200)
                self.assertEqual(self.migrate(self.migration_request(self.alice1), self.alice1),
                                 (409, {"error": "invalid_schedule_snapshot"}))
                self.assertEqual(self.page(self.alice1)[1]["changes"], [])
                self.assertEqual(self.request("GET", "/v1/workspace", token=self.alice1)[1]["workspace"], snapshot)

        fixture = json.loads((sync_tests.ROOT / "native/test/fixtures/sample.json").read_text(encoding="utf-8"))
        snapshot = {key: fixture[key] for key in ("seq", "data", "projects")}
        snapshot["countdowns"] = []
        self.assertEqual(self.put_snapshot(snapshot, self.alice1)[0], 200)
        self.assertEqual(self.migrate(self.migration_request(self.alice1), self.alice1)[0], 200)
        self.assertEqual(len(self.page(self.alice1)[1]["changes"]), len(fixture["data"]) + len(fixture["projects"]))

    def test_group_edits_keep_indices_before_and_after_removing_references(self):
        snapshot = self.snapshot()
        snapshot["projects"][0]["groups"] = ["甲", "乙"]
        snapshot["data"][1]["group"] = 1
        self.assertEqual(self.put_snapshot(snapshot, self.alice1)[0], 200)
        request = self.migration_request(self.alice1)
        epoch = request["epoch"]
        namespace = self.migrate(request, self.alice1)[1]["schedule"]["namespace"]
        before = self.page(self.alice2)[1]["changes"]
        project = next(row for row in before if row["kind"] == "schedule_project")
        task = next(row for row in before if row["payload"]["fields"].get("task") is True)
        event = next(row for row in before if row["id"] != task["id"]
                     and row["payload"].get("project_id") == project["id"])

        def edit_groups(groups, version):
            return self.mutation(project["kind"], project["id"], version,
                                 {"fields": {"name": "更新项目标题", "groups": groups}})

        for groups in (["乙"], ["乙", "甲"], ["更名", "乙"]):
            self.assertEqual(self.change(self.alice1, epoch, namespace, edit_groups(groups, 1)),
                             (409, {"error": "schedule_groups_append_only"}))
        self.assertEqual(self.page(self.alice2)[1]["changes"], before)

        appended = edit_groups(["甲", "乙", "丙"], 1)
        invalid_task = self.mutation(task["kind"], task["id"], 1, {
            **task["payload"], "fields": {**task["payload"]["fields"], "group": 3},
        })
        self.assertEqual(self.change(self.alice1, epoch, namespace, appended, invalid_task),
                         (409, {"error": "schedule_group_missing"}))
        self.assertEqual(self.page(self.alice1)[1]["changes"], before)

        default_fields = dict(task["payload"]["fields"])
        default_fields.pop("group")
        default_group = self.mutation(task["kind"], task["id"], 1, {**task["payload"], "fields": default_fields})
        forbidden = edit_groups(["乙", "甲"], 1)
        with ThreadPoolExecutor(max_workers=2) as pool:
            moved = pool.submit(self.change, self.alice1, epoch, namespace, default_group)
            reordered = pool.submit(self.change, self.alice2, epoch, namespace, forbidden)
            self.assertEqual(moved.result()[1]["results"][0]["status"], "applied")
            self.assertEqual(reordered.result(), (409, {"error": "schedule_groups_append_only"}))
        self.assertEqual(self.change(self.alice2, epoch, namespace, appended)[1]["results"][0]["status"], "applied")

        detached = {**task["payload"], "project_id": None}
        fresh = self.mutation(task["kind"], task["id"], 2, detached)
        detach_event = self.mutation(event["kind"], event["id"], 1, {**event["payload"], "project_id": None})
        restructure = edit_groups(["乙"], 2)
        self.assertEqual(self.change(self.alice2, epoch, namespace, fresh, detach_event, restructure),
                         (409, {"error": "schedule_groups_append_only"}))
        changes = {row["id"]: row for row in self.page(self.alice1)[1]["changes"]}
        self.assertEqual(changes[task["id"]]["payload"]["project_id"], project["id"])
        code, body = self.change(self.alice2, epoch, namespace, fresh, detach_event)
        self.assertEqual(code, 200, body)
        self.assertEqual([row["status"] for row in body["results"]], ["applied", "applied"])
        self.assertEqual(self.change(self.alice2, epoch, namespace, restructure),
                         (409, {"error": "schedule_groups_append_only"}))
        deletion = self.mutation(project["kind"], project["id"], 2, None)
        result = self.change(self.alice2, epoch, namespace, deletion)[1]["results"][0]
        self.assertEqual(result["status"], "applied")
        self.assertTrue(result["record"]["deleted"])

    def test_unreferenced_project_keeps_group_indices_for_offline_creation(self):
        snapshot = self.snapshot()
        snapshot["projects"][0]["groups"] = ["甲", "乙"]
        for row in snapshot["data"]:
            row.pop("p", None)
        self.assertEqual(self.put_snapshot(snapshot, self.alice1)[0], 200)
        request = self.migration_request(self.alice1)
        epoch = request["epoch"]
        namespace = self.migrate(request, self.alice1)[1]["schedule"]["namespace"]
        before = self.page(self.alice2)[1]["changes"]
        project = next(row for row in before if row["kind"] == "schedule_project")
        self.assertFalse(any(row["payload"].get("project_id") == project["id"] for row in before))
        offline = self.mutation("schedule_item", str(uuid.uuid4()), 0, {
            "project_id": project["id"], "fields": {"t": "离线任务", "task": True, "group": 0, "s": 0, "e": 0},
        })
        reorder = self.mutation(project["kind"], project["id"], 1, {"fields": {"name": "工作", "groups": ["乙", "甲"]}})
        self.assertEqual(self.change(self.alice1, epoch, namespace, reorder),
                         (409, {"error": "schedule_groups_append_only"}))
        append = self.mutation(project["kind"], project["id"], 1, {"fields": {"name": "工作", "groups": ["甲", "乙", "丙"]}})
        self.assertEqual(self.change(self.alice1, epoch, namespace, append)[1]["results"][0]["status"], "applied")
        self.assertEqual(self.change(self.alice2, epoch, namespace, offline)[1]["results"][0]["status"], "applied")
        current = {row["id"]: row["payload"] for row in self.page(self.alice2)[1]["changes"]}
        group = current[offline["id"]]["fields"]["group"]
        self.assertEqual(current[project["id"]]["fields"]["groups"][group], "甲")

    def test_cas_project_references_tombstones_and_restore(self):
        subprocess_env = {**os.environ, "PACE_CLOUD_DB": str(self.db)}
        paths = sync_tests.SCRIPTS

        def backup():
            return subprocess.check_output([sys.executable, str(paths / "backup.py")], env=subprocess_env)

        def restore(snapshot):
            return subprocess.run([sys.executable, str(paths / "restore.py")], env=subprocess_env,
                                  input=snapshot, capture_output=True)

        self.assertEqual(self.put_snapshot(self.snapshot(), self.alice1)[0], 200)
        legacy_backup = backup()
        request = self.migration_request(self.alice1)
        epoch = request["epoch"]
        mode = self.migrate(request, self.alice1)[1]["schedule"]
        namespace = mode["namespace"]
        changes = self.page(self.alice1)[1]["changes"]
        project = next(row for row in changes if row["kind"] == "schedule_project")
        items = [row for row in changes if row["payload"].get("project_id") == project["id"]]
        editable = next(row for row in changes if row["kind"] == "schedule_countdown")
        first = self.mutation(editable["kind"], editable["id"], 1, {"fields": {"day": 22, "title": "甲"}})
        second = self.mutation(editable["kind"], editable["id"], 1, {"fields": {"day": 23, "title": "乙"}})
        with ThreadPoolExecutor(max_workers=2) as pool:
            left = pool.submit(self.change, self.alice1, epoch, namespace, first)
            right = pool.submit(self.change, self.alice2, epoch, namespace, second)
            outcomes = [left.result(), right.result()]
        self.assertEqual([code for code, _ in outcomes], [200, 200])
        self.assertEqual(sorted(body["results"][0]["status"] for _, body in outcomes), ["applied", "conflict"])
        changes = self.page(self.alice1)[1]["changes"]
        edited = next(row for row in changes if row["id"] == editable["id"])
        self.assertEqual(edited["legacy_position"], editable["legacy_position"])
        delete_project = self.mutation(project["kind"], project["id"], 1, None)
        self.assertEqual(self.change(self.alice1, epoch, namespace, delete_project),
                         (409, {"error": "schedule_project_missing"}))
        self.assertEqual(self.page(self.alice1)[1]["changes"], changes)
        deletes = [self.mutation(row["kind"], row["id"], 1, None) for row in items]
        code, results = self.change(self.alice1, epoch, namespace, delete_project, *deletes)
        self.assertEqual(code, 200, results)
        self.assertEqual([row["status"] for row in results["results"]], ["applied"] * 3)
        stale = self.mutation(items[0]["kind"], items[0]["id"], 1, items[0]["payload"])
        result = self.change(self.alice2, epoch, namespace, stale)[1]["results"][0]
        self.assertEqual(result["status"], "conflict")
        self.assertTrue(result["record"]["deleted"])
        migrated_backup = backup()
        self.stop_server()
        failure = restore(legacy_backup)
        self.assertNotEqual(failure.returncode, 0)
        self.assertIn(b"Backup would revert a schedule cutover", failure.stderr)
        restored = restore(migrated_backup)
        self.assertEqual(restored.returncode, 0, restored.stderr)
        self.start_server()
        self.assertEqual(self.page(self.alice1)[0], 401)
        fresh = self.login("alice")
        self.assertEqual(self.change(fresh, epoch, namespace, stale), (409, {"error": "reset_required"}))
        self.assertEqual(self.migrate(request, fresh), (409, {"error": "reset_required"}))
        page = self.page(fresh)[1]
        self.assertEqual(page["schedule"], mode)
        self.assertEqual(len([row for row in page["changes"] if row["deleted"]]), 3)
        self.assertEqual(self.request("GET", "/v1/workspace", token=fresh)[0], 409)
