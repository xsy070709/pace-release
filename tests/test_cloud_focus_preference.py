"""Exercise focus preference sync through the local HTTPS entry point."""

import os
import shutil
import subprocess
import sys
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlencode

from tests import test_cloud_sync as sync_tests


PREFERENCE_ID = "6b594cde-28ec-4f49-85eb-18a53db3e77c"
PREFERENCE_KIND = "focus_duration_preference"


def preference(minutes, *, base=0, record_id=PREFERENCE_ID):
    return {"op_id": str(uuid.uuid4()), "kind": PREFERENCE_KIND, "id": record_id,
            "base_version": base, "payload": {"minutes": minutes}}


@unittest.skipUnless(shutil.which("openssl"), "OpenSSL is needed to generate a test certificate")
class FocusPreferenceHTTPTests(unittest.TestCase):
    setUp = sync_tests.CloudSyncHTTPTests.setUp
    start_server = sync_tests.CloudSyncHTTPTests.start_server
    stop_server = sync_tests.CloudSyncHTTPTests.stop_server
    request = sync_tests.CloudSyncHTTPTests.request
    login = sync_tests.CloudSyncHTTPTests.login
    write = sync_tests.CloudSyncHTTPTests.write

    def page(self, token, cursor=None, limit=None, *, preferences=False, description=False):
        query = {}
        if cursor is not None:
            query["cursor"] = cursor
        if limit is not None:
            query["limit"] = limit
        if preferences:
            query["focus_preferences"] = 1
        if description:
            query["project_description"] = 1
        return self.request("GET", "/v1/sync" + ("?" + urlencode(query) if query else ""), token=token)

    def test_two_sessions_compete_and_accounts_remain_isolated(self):
        epoch = self.page(self.alice1, preferences=True)[1]["epoch"]
        self.assertEqual(self.page(self.alice1, preferences=True)[1]["changes"], [])
        first = preference(25)
        applied = self.write(self.alice1, epoch, first)
        self.assertEqual(applied[0], 200, applied)
        self.assertEqual(applied[1]["results"][0]["status"], "applied")
        self.assertEqual(self.write(self.alice2, epoch, first), applied)
        left, right = preference(15, base=1), preference(45, base=1)
        with ThreadPoolExecutor(max_workers=2) as pool:
            outcomes = list(pool.map(lambda pair: self.write(pair[0], epoch, pair[1]),
                                     [(self.alice1, left), (self.alice2, right)]))
        self.assertEqual([code for code, _ in outcomes], [200, 200])
        self.assertEqual(sorted(body["results"][0]["status"] for _, body in outcomes),
                         ["applied", "conflict"])
        conflict_index = next(i for i, (_, body) in enumerate(outcomes)
                              if body["results"][0]["status"] == "conflict")
        conflicting = (left, right)[conflict_index]
        self.assertEqual(self.write(self.alice1, epoch, conflicting), outcomes[conflict_index])
        altered = {**first, "payload": {"minutes": 60}}
        self.assertEqual(self.write(self.alice1, epoch, altered), (409, {"error": "operation_id_reused"}))
        current = self.page(self.alice2, preferences=True)[1]["changes"]
        self.assertEqual(len(current), 1)
        self.assertEqual(current[0]["version"], 2)
        self.assertIn(current[0]["payload"]["minutes"], (15, 45))
        self.assertEqual(self.page(self.bob, preferences=True)[1]["changes"], [])
        self.assertEqual(self.write(self.bob, epoch, preference(60))[1]["results"][0]["status"], "applied")
        self.assertEqual(self.page(self.bob, preferences=True)[1]["changes"][0]["payload"], {"minutes": 60})
        self.assertEqual(self.page(self.alice2)[1]["changes"], [])

    def test_explicit_reset_validation_and_legacy_snapshot(self):
        epoch = self.page(self.alice1, preferences=True)[1]["epoch"]
        base = preference(60)
        self.assertEqual(self.write(self.alice1, epoch, base)[1]["results"][0]["status"], "applied")
        reset = preference(None, base=1)
        code, result = self.write(self.alice1, epoch, reset)
        self.assertEqual(code, 200, result)
        self.assertEqual(self.write(self.alice2, epoch, reset), (code, result))
        current = self.page(self.alice2, preferences=True)[1]["changes"][0]
        self.assertFalse(current["deleted"])
        self.assertEqual(current["payload"], {"minutes": None})
        invalid = [
            preference(30, base=2), preference(True, base=2), preference("25", base=2),
            preference(25, base=2, record_id=str(uuid.uuid4())),
            {**preference(25, base=2), "payload": None},
            {**preference(25, base=2), "payload": {"minutes": 25, "remaining": 60}},
            {**preference(25, base=2), "payload": {"minutes": 25, "end": 123}},
            {**preference(25, base=2), "payload": {"minutes": 25, "token": "secret"}},
        ]
        for entry in invalid:
            with self.subTest(entry=entry):
                self.assertEqual(self.write(self.alice1, epoch, entry), (400, {"error": "invalid_record"}))
        self.assertEqual(self.request("GET", "/v1/sync?focus_preferences=1", basic="alice")[0], 401)
        for query in ("focus_preferences=0", "focus_preferences=true", "focus_preferences=1&focus_preferences=1"):
            self.assertEqual(self.request("GET", "/v1/sync?" + query, token=self.alice1)[0], 400)
        snapshot = {"data": [], "projects": [], "countdowns": [], "seq": 0}
        self.assertEqual(self.request("PUT", "/v1/workspace", basic="alice",
                                      value={"revision": 0, "workspace": snapshot})[0], 200)
        self.assertEqual(self.page(self.alice2, preferences=True)[1]["changes"][0], current)

    def test_legacy_and_opt_in_paging_keep_distinct_watermarks(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        old_before = self.page(self.alice2)[1]["cursor"]
        one, two, three = (sync_tests.mutation(title=name) for name in ("one", "two", "three"))
        pref = preference(15)
        self.assertEqual(self.write(self.alice1, epoch, one, pref, two)[0], 200)
        status, legacy = self.page(self.alice2, old_before, limit=1)
        self.assertEqual(status, 200, legacy)
        self.assertTrue(legacy["has_more"])
        self.assertEqual([row["id"] for row in legacy["changes"]], [one["id"]])
        self.assertEqual(self.page(self.alice2, legacy["cursor"], limit=1, preferences=True),
                         (409, {"error": "reset_required"}))
        status, opted = self.page(self.alice1, limit=1, preferences=True, description=True)
        self.assertEqual(status, 200, opted)
        self.assertEqual(self.page(self.alice1, opted["cursor"], limit=1), (409, {"error": "reset_required"}))
        self.assertEqual(self.write(self.alice1, epoch, three, preference(45, base=1))[0], 200)

        legacy_seen = legacy["changes"][:]
        while legacy["has_more"]:
            status, legacy = self.page(self.alice2, legacy["cursor"], limit=1)
            self.assertEqual(status, 200, legacy)
            legacy_seen.extend(legacy["changes"])
        self.assertEqual([row["id"] for row in legacy_seen], [one["id"], two["id"]])
        self.assertEqual([row["id"] for row in self.page(self.alice2, legacy["cursor"], limit=1)[1]["changes"]],
                         [three["id"]])
        opted_seen = opted["changes"][:]
        while opted["has_more"]:
            status, opted = self.page(self.alice1, opted["cursor"], limit=1, preferences=True, description=True)
            self.assertEqual(status, 200, opted)
            opted_seen.extend(opted["changes"])
        self.assertEqual({row["id"] for row in opted_seen}, {one["id"], two["id"]})
        status, following = self.page(self.alice1, opted["cursor"], limit=10, preferences=True, description=True)
        self.assertEqual(status, 200, following)
        self.assertEqual({row["id"] for row in following["changes"]}, {three["id"], PREFERENCE_ID})
        self.assertEqual(next(row["payload"]["minutes"] for row in following["changes"]
                              if row["id"] == PREFERENCE_ID), 45)

    def test_unrelated_changes_merge_and_old_requests_remain_idempotent(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        history = {**sync_tests.mutation(), "kind": "focus_entry",
                   "payload": {"day": "2026-12-26", "minutes": 25}}
        first = preference(15)
        with ThreadPoolExecutor(max_workers=2) as pool:
            responses = list(pool.map(lambda pair: self.write(pair[0], epoch, pair[1]),
                                      [(self.alice1, first), (self.alice2, history)]))
        self.assertTrue(all(code == 200 and body["results"][0]["status"] == "applied"
                            for code, body in responses))
        next_value = preference(60, base=1)
        self.assertEqual(self.write(self.alice2, epoch, next_value)[1]["results"][0]["status"], "applied")
        self.assertEqual(self.write(self.alice2, epoch, first), responses[0])
        legacy = self.page(self.alice1)[1]["changes"]
        self.assertEqual([row["id"] for row in legacy], [history["id"]])
        opted = self.page(self.alice1, preferences=True)[1]["changes"]
        self.assertEqual({row["id"] for row in opted}, {history["id"], PREFERENCE_ID})

    def test_restore_fences_old_epoch_and_preserves_reset(self):
        epoch = self.page(self.alice1, preferences=True)[1]["epoch"]
        self.assertEqual(self.write(self.alice1, epoch, preference(25))[0], 200)
        reset = preference(None, base=1)
        self.assertEqual(self.write(self.alice1, epoch, reset)[0], 200)
        cursor = self.page(self.alice1, preferences=True)[1]["cursor"]
        env = {**os.environ, "PACE_CLOUD_DB": str(self.db)}
        backup = subprocess.check_output([sys.executable, str(sync_tests.SCRIPTS / "backup.py")], env=env)
        late = preference(45, base=2)
        self.assertEqual(self.write(self.alice1, epoch, late)[0], 200)
        self.stop_server()
        subprocess.run([sys.executable, str(sync_tests.SCRIPTS / "restore.py")],
                       env=env, input=backup, capture_output=True, check=True)
        self.start_server()
        self.assertEqual(self.page(self.alice1, preferences=True)[0], 401)
        fresh = self.login("alice")
        self.assertEqual(self.page(fresh, cursor, preferences=True), (409, {"error": "reset_required"}))
        self.assertEqual(self.write(fresh, epoch, late), (409, {"error": "reset_required"}))
        self.assertEqual(self.page(fresh, preferences=True)[1]["changes"][0]["payload"], {"minutes": None})


if __name__ == "__main__":
    unittest.main()
