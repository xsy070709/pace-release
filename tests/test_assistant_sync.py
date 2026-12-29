"""Account-bound display history, independent of the model and calendar."""
import json
from pathlib import Path
import tempfile
import unittest
import uuid

from pace.embedded import Embedded

A = "acct_" + "a" * 32
B = "acct_" + "b" * 32
OP = "assistant_history_sync"


def change(item, kind="assistant_turn", **fields):
    return dict(id=item, base=dict(version=1, digest="d" * 64, kind=kind),
                row=dict(kind=kind, **fields))


class HistoryProjection(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)
        self.app = Embedded(self.path, scope=A)
        self.store = self.app.memory

    def read(self):
        return self.app.dispatch(OP, {})

    def apply(self, *changes):
        return self.app.dispatch(OP, {"stamp": self.read()["stamp"], "changes": list(changes)})

    def test_no_legacy_upload_or_cross_account_access(self):
        legacy = Embedded(self.path)
        legacy.memory.append("默认", "local", "old", calendar_edits=0)
        legacy.memory.remember("k", "private")
        with self.assertRaises(ValueError):
            legacy.dispatch(OP, {})
        self.app.dispatch("assistant_migrate_legacy", {})
        self.assertFalse(self.read()["rows"])
        self.assertEqual(self.read()["reserved"], ["k"])
        self.store.append("默认", "new", "reply", calendar_edits=0)
        self.assertEqual(len(self.read()["rows"]), 1)
        self.assertFalse(Embedded(self.path, B).dispatch(OP, {})["rows"])

    def test_unconfirmed_and_interrupted_saves_have_no_display_payload(self):
        turn = self.store.append("默认", "A", "B\n待确认的预览，未核实写入：private-marker", calendar_edits=2)
        key, = self.read()["pending"]
        self.assertFalse(self.read()["rows"])
        body = dict(turn=turn, thread="默认", count=1)
        self.store.calendar_receipt(dict(body, state="saving"))
        self.assertFalse(self.read()["rows"])
        self.store.calendar_receipt(dict(body, state="saved"))
        data = self.read()
        self.assertEqual(data["rows"][key]["calendar_write"], dict(state="saved", editable_count=2, count=1))
        self.assertNotIn(turn, json.dumps(data))
        self.assertNotIn("private-marker", json.dumps(data))
        self.assertFalse(self.read()["pending"])

    def test_foreign_turn_is_only_for_display_never_a_tool_or_model_input(self):
        turn = self.store.append("默认", "A", "B", calendar_edits=1)
        item = str(uuid.uuid4())
        saved = dict(state="saved", editable_count=2, count=1)
        data = change(item, thread_name="默认", user="other", assistant="elsewhere", calendar_write=saved)
        for _ in range(2):
            self.assertTrue(self.apply(data)["applied"])
        self.app = Embedded(self.path, A)
        messages = self.app.dispatch("assistant_state", {})["messages"]
        self.assertEqual(len(messages), 4)
        self.assertEqual(messages[-1], dict(role="assistant", text="elsewhere", synced=True, calendar_write=saved))
        self.assertEqual(self.store.history("默认"), [dict(user="A", assistant="B")])
        self.assertEqual(self.store.workspace_context("默认")[1], [])
        with self.assertRaises(ValueError):
            self.store.calendar_receipt(dict(turn=item, thread="默认", state="saving", count=1))
        self.store.calendar_receipt(dict(turn=turn, thread="默认", state="saving", count=1))
        self.assertTrue(self.apply(dict(id=item, base=None))["applied"])
        self.assertNotIn(item, self.read()["base"])
        self.assertEqual(len(self.app.dispatch("assistant_state", {})["messages"]), 2)

    def test_workspace_receipt_only_projects_entity_action_and_count(self):
        body = dict(thread="默认", version=0, entity="task", action="link", ids=[87654321, 87654322])
        saved = self.app.dispatch("workspace_receipt", body)
        self.assertIn("#87654321", saved["receipt"])
        exported = self.read()["rows"]
        self.assertNotIn("8765432", str(exported))
        proof = dict(entity="task", action="link", count=2)
        item, row = next(iter(exported.items()))
        self.assertEqual(row, dict(kind="assistant_turn", thread_name="默认", user="工作区操作",
                                   assistant="工作区回执", workspace_write=proof))
        self.app = Embedded(self.path, B)
        self.store = self.app.memory
        self.apply(change(item, **row))
        self.assertEqual(self.read()["rows"], exported)
        messages = self.app.dispatch("assistant_state", {})["messages"]
        self.assertTrue(messages[-1]["synced"] and messages[-1]["workspace"])
        self.assertEqual(messages[-1]["text"], "原设备已保存 · 关联项目 · 任务 2 项")
        self.assertEqual(self.store.history("默认"), [])
        self.assertEqual(self.store.workspace_context("默认"), (0, []))
        self.assertNotIn("8765432", str(messages))
        for bad in (dict(proof, ids=[3]), dict(proof, count=True), dict(proof, action="append"),
                    dict(proof, count=0), dict(proof, count=21)):
            with self.assertRaises(ValueError):
                self.apply(change(item, **dict(row, workspace_write=bad)))
        self.apply(dict(id=item, base=None))
        self.assertEqual(self.app.dispatch("assistant_state", {})["messages"], [])
        self.assertEqual(self.store.workspace_context("默认"), (0, []))

    def test_remote_turn_invalidates_old_local_reference_without_replaying_it(self):
        self.app.dispatch("workspace_receipt", dict(thread="默认", version=0, entity="note",
                                                     action="create", ids=[217]))
        version, references = self.store.workspace_context("默认")
        self.assertEqual(references[0]["ids"], [217])
        item = str(uuid.uuid4())
        self.apply(change(item, thread_name="其它", user="new", assistant="reply"))
        self.assertEqual(self.store.workspace_context("默认"), (version, references))
        same = str(uuid.uuid4())
        self.apply(change(same, thread_name="默认", user="new", assistant="reply"))
        self.assertEqual(self.store.workspace_context("默认"), (version, []))
        self.apply(dict(id=same, base=None))
        self.assertEqual(self.store.workspace_context("默认"), (version, []))

    def test_reorder_only_acknowledged_display_slots_before_paging(self):
        thread = str(uuid.uuid4())
        base = dict(kind="assistant_turn", version=1, digest="a"*64)
        self.store.append("默认", "local", "answer", calendar_edits=0)
        local, = self.read()["rows"]
        self.apply(dict(id=local, base=base))  # previous version, no position
        handle = self.store.append("默认", "pending", "preview", calendar_edits=1)

        def remote(key, user, position):
            row = change(key, thread_name="默认", user=user, assistant="reply-" + user)
            row["base"].update(thread_id=thread, position=position)
            return row

        a, b = "11111111-1111-4111-8111-111111111111", "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"
        self.apply(remote(b, "B", 1), remote(a, "A", 1))
        before = self.read()
        self.apply(dict(id=local, base=dict(base, thread_id=thread, position=2)))
        self.assertEqual(self.read()["rows"], before["rows"])
        restored = Embedded(self.path, scope=A)
        messages = restored.dispatch("assistant_state", {})["messages"]
        self.assertEqual([m["text"] for m in messages],
                         ["A", "reply-A", "pending", "preview", "B", "reply-B", "local", "answer"])
        self.assertNotIn("synced", messages[-1])
        self.assertNotIn(thread, str(messages))
        self.assertNotIn(handle, str(messages))
        self.assertEqual([h["user"] for h in restored.memory.history("默认")], ["local", "pending"])
        for state in ("saving", "saved"):
            restored.memory.calendar_receipt(dict(turn=handle, thread="默认", count=1, state=state))
        self.apply(*(remote(str(uuid.uuid4()), f"q{i}", i) for i in range(24, 2, -1)))
        page = restored.dispatch("assistant_state", {})["messages"]
        self.assertEqual([m["text"] for m in page[::2]], [f"q{i}" for i in range(5, 25)])
        self.assertEqual([m["text"] for m in page[1::2]], [f"reply-q{i}" for i in range(5, 25)])
        self.assertFalse(restored.memory.history("默认", 0, display=True))
        self.assertEqual([h["user"] for h in restored.memory.history("默认")], ["local", "pending"])

    def test_order_metadata_is_typed_and_transactional(self):
        item = str(uuid.uuid4())
        row = change(item, thread_name="默认", user="user", assistant="answer")
        memory = change(str(uuid.uuid4()), "memory", key="偏好", value="蓝色")
        before = self.read()
        order = dict(position=1, thread_id=str(uuid.uuid4()))
        for bad in [dict(order, position=n) for n in (0, -1, True, 1.0, 2**53)] + [
                dict(position=1), dict(thread_id=order["thread_id"]), dict(order, thread_id="wrong"),
                dict(order, version=0), dict(order, execute=True)]:
            with self.assertRaises(ValueError):
                self.apply(memory, dict(row, base={**row["base"], **bad}))
            self.assertEqual(self.read(), before)
        with self.assertRaises(ValueError):
            self.apply(dict(memory, base={**memory["base"], **order}))
        self.assertEqual(self.read(), before)

    def test_invalid_receipt_rolls_back_and_concurrent_local_edits_win(self):
        memory = change(str(uuid.uuid4()), "memory", key="偏好", value="蓝色")
        turn = change(str(uuid.uuid4()), thread_name="默认", user="x", assistant="y")
        old = self.read()
        for invalid in [dict(turn["row"], calendar_turn="private-marker"),
                        dict(turn["row"], calendar_write=dict(state="saved", editable_count=1, count=True)),
                        dict(turn["row"], calendar_write=dict(state="not_written", editable_count=1, count=0))]:
            with self.assertRaises(ValueError):
                self.apply(memory, dict(turn, row=invalid))
            self.assertEqual(self.read(), old)
        self.store.remember("偏好", "黄色")
        self.assertFalse(self.app.dispatch(OP, dict(stamp=old["stamp"], changes=[memory]))["applied"])
        self.assertEqual(self.store.facts(), {"偏好": "黄色"})

    def test_remote_correction_forget_and_local_clear_keep_deletion_evidence(self):
        item, other = str(uuid.uuid4()), str(uuid.uuid4())
        memory = change(item, "memory", key="偏好", value="蓝色")
        turn = change(other, thread_name="默认", user="喜欢蓝色", assistant="知道了")
        self.apply(memory, turn)
        self.assertNotIn("calendar_write", self.app.dispatch("assistant_state", {})["messages"][1])
        self.apply(change(item, "memory", key="偏好", value="红色"))
        self.assertNotIn("蓝色", str(self.read()))
        self.store.append("默认", "红色", "ok", calendar_edits=0)
        self.apply(dict(id=item, base=None))
        self.assertFalse(self.store.facts())
        self.assertNotIn("红色", str(self.read()))
        self.assertNotIn("蓝色", str(self.read()))
        self.store.clear()
        self.assertEqual(list(self.read()["base"]), [other])
        self.assertFalse(self.read()["rows"])
