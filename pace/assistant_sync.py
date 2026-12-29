"""Account-local display projection. No provider calls, tool objects or bearer material."""

import hashlib
import json
import re
import uuid

from .memory_store import MemoryStore, _text
from .workspace_agent import ENTITIES, WRITES, _valid_action

_TURN = "assistant_turn"
_MEMORY = "memory"
_INVALID = "助手历史版本或内容无效，请重新同步。"
_MARKER = "\n待确认的预览，未核实写入："


def _check(valid):
    if not valid:
        raise ValueError(_INVALID)


def _uuid(value):
    _check(isinstance(value, str) and str(uuid.UUID(value, version=4)) == value)
    return value


def _receipt(value):
    _check(isinstance(value, dict) and value.keys() == {"state", "editable_count", "count"})
    state, total, count = value["state"], value["editable_count"], value["count"]
    _check(type(count) is int and type(total) is int and 0 <= count <= total < 2**31)
    _check((state == "not_written" and count == total == 0) or (state in ("saved", "failed") and count > 0))
    return state, total, count


def _read(db):
    base = {key: json.loads(data) for key, data in db.execute("SELECT id,metadata FROM display_versions")}
    rows = {}
    pending = []
    old = db.execute("SELECT value,through_id FROM obsolete ORDER BY length(value) DESC").fetchall()
    for key, turn, thread, user, answer, state, edits, n, entity, action, count in db.execute("""
        SELECT l.id,t.id,t.thread,t.user,t.assistant,c.state,c.editable,c.count,d.entity,d.action,d.count
        FROM display_links l JOIN turns t ON t.id=l.turn_id
        LEFT JOIN display_workspace d ON d.turn_id=t.id
        LEFT JOIN calendar_receipts c ON c.turn_id=t.id ORDER BY t.id"""):
        if entity is not None:
            # Do not copy the local label containing device-specific IDs.
            rows[key] = dict(kind=_TURN, thread_name=thread, user="工作区操作", assistant="工作区回执",
                             workspace_write=dict(entity=entity, action=action, count=count))
            continue
        if state in ("saving", "unknown") or (state == "not_written" and edits):
            # A skipped preview is not a deletion, even while retrying a failed save.
            pending.append(key)
            continue
        answer = answer.split(_MARKER, 1)[0]
        for value, through in old:
            if turn <= through:
                user, answer = user.replace(value, "[已更正]"), answer.replace(value, "[已更正]")
        row = dict(kind=_TURN, thread_name=thread, user=user, assistant=answer)
        if state is not None:
            row["calendar_write"] = dict(state=state, editable_count=edits, count=n)
        rows[key] = row
    reserved = []
    for key, name, value in db.execute("""SELECT l.id,f.key,f.value FROM facts f
                                         LEFT JOIN display_links l ON l.fact_key=f.key ORDER BY f.key"""):
        if key is None:
            reserved.append(name)
        else:
            rows[key] = dict(kind=_MEMORY, key=name, value=value)
    data = dict(rows=rows, base=base, pending=pending, reserved=reserved)
    data["stamp"] = hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()
    return data


def _write_turn(db, key, existing, row):
    fields = {"kind", "thread_name", "user", "assistant"}
    _check(row.keys() in (fields, fields | {"calendar_write"}, fields | {"workspace_write"}))
    thread, user, answer = (_text(row[name], limit) for name, limit in
                            (("thread_name", 200), ("user", 20000), ("assistant", 20000)))
    _check(_MARKER.strip() not in answer)
    if "workspace_write" in row:
        proof = row["workspace_write"]
        _check(isinstance(proof, dict) and proof.keys() == {"entity", "action", "count"})
        entity, action, count = proof["entity"], proof["action"], proof["count"]
        _check(user == "工作区操作" and answer == "工作区回执")
        _check(isinstance(entity, str) and entity in ENTITIES and isinstance(action, str)
               and action in WRITES and _valid_action(entity, action) and type(count) is int
               and 1 <= count <= 20 and (count == 1 or action in ("delete", "link", "unlink")))
        user = f"原设备操作 · {ENTITIES[entity]}"
        answer = f"原设备已保存 · {WRITES[action]} · {ENTITIES[entity]} {count} 项"
    if existing:
        turn = existing[0]
        _check(not db.execute("SELECT 1 FROM workspace_receipts WHERE turn_id=?", (turn,)).fetchone())
        _check(db.execute("SELECT thread FROM turns WHERE id=?", (turn,)).fetchone() == (thread,))
        db.execute("UPDATE turns SET user=?,assistant=? WHERE id=?", (user, answer, turn))
        db.execute("UPDATE display_links SET remote=1 WHERE id=?", (key,))
        db.execute("DELETE FROM calendar_receipts WHERE turn_id=?", (turn,))
        db.execute("DELETE FROM display_workspace WHERE turn_id=?", (turn,))
    else:
        turn = db.execute("INSERT INTO turns(thread,user,assistant) VALUES (?,?,?)",
                          (thread, user, answer)).lastrowid
        db.execute("INSERT INTO display_links(id,remote,turn_id) VALUES (?,1,?)", (key, turn))
    if "calendar_write" in row:
        state, edits, count = _receipt(row["calendar_write"])
        # Imported history has no capability to acknowledge a calendar write.
        db.execute("INSERT INTO calendar_receipts VALUES (?,NULL,?,?,?)", (turn, edits, state, count))
    if "workspace_write" in row:
        # This table can render an outcome but never participates in recent
        # workspace references or supplies IDs to a model.
        db.execute("INSERT INTO display_workspace VALUES (?,?,?,?)", (turn, entity, action, count))
    # An intervening message breaks "the previous item" on this device.
    # Deleting the imported display later must not revive that reference.
    db.execute("""INSERT OR IGNORE INTO workspace_used(turn_id)
                  SELECT w.turn_id FROM workspace_receipts w JOIN turns t ON t.id=w.turn_id
                  WHERE t.thread=?""", (thread,))


def _write_memory(db, key, existing, row):
    _check(row.keys() == {"kind", "key", "value"})
    name, value = _text(row["key"], 200), _text(row["value"], 4000)
    seq = db.execute("INSERT INTO sequence DEFAULT VALUES").lastrowid
    if existing:
        _check(existing[1] == name)
        previous = db.execute("SELECT value FROM facts WHERE key=?", (name,)).fetchone()[0]
        if value != previous:
            db.execute("INSERT OR REPLACE INTO obsolete SELECT ?,?,coalesce(max(id),0) FROM turns",
                       (name, previous))
        db.execute("UPDATE facts SET value=?,updated=? WHERE key=?", (value, seq, name))
    else:
        db.execute("INSERT INTO facts VALUES (?,?,?)", (name, value, seq))
        db.execute("INSERT INTO display_links(id,remote,fact_key) VALUES (?,1,?)", (key, name))


def _apply(db, change, snapshot):
    _check(isinstance(change, dict) and change.keys() in ({"id", "base"}, {"id", "base", "row"}))
    key = _uuid(change["id"])
    _check(key not in snapshot["pending"])
    existing = db.execute("SELECT turn_id,fact_key FROM display_links WHERE id=?", (key,)).fetchone()
    meta = change["base"]
    if meta is None:
        if existing and existing[0] is not None:
            db.execute("DELETE FROM turns WHERE id=?", (existing[0],))
        elif existing:
            MemoryStore._redact_old_value(db, existing[1])
            db.execute("DELETE FROM facts WHERE key=?", (existing[1],))
        db.execute("DELETE FROM display_versions WHERE id=?", (key,))
        return
    fields = {"kind", "version", "digest"}
    _check(isinstance(meta, dict) and meta.keys() in (fields, fields | {"thread_id", "position"}))
    _check(type(meta["version"]) is int and 0 <= meta["version"] <= 2**53 - 1)
    _check(isinstance(meta["digest"], str) and re.fullmatch("[0-9a-f]{64}", meta["digest"]))
    kind = meta["kind"]
    _check(kind in (_TURN, _MEMORY))
    if "position" in meta:
        _check(kind == _TURN and meta["version"] > 0)
        _uuid(meta["thread_id"])
        _check(type(meta["position"]) is int and 1 <= meta["position"] <= 2**53 - 1)
    _check(not existing or (existing[0] is not None) == (kind == _TURN))
    if "row" in change:
        row = change["row"]
        _check(isinstance(row, dict) and row.get("kind") == kind)
        (_write_turn if kind == _TURN else _write_memory)(db, key, existing, row)
    else:
        _check(existing)
    db.execute("INSERT OR REPLACE INTO display_versions VALUES (?,?)", (key, json.dumps(meta)))


def exchange_history(store, body):
    """Apply only if the scope's projection still matches the export before network I/O."""
    _check(store.account)
    with store._connect() as db:
        db.execute("BEGIN IMMEDIATE" if body else "BEGIN")
        snapshot = _read(db)
        if not body:
            return snapshot
        _check(body.keys() == {"stamp", "changes"} and isinstance(body["changes"], list))
        if snapshot["stamp"] != body["stamp"]:
            return {"applied": False}
        seen = set()
        for change in body["changes"]:
            _apply(db, change, snapshot)
            _check(change["id"] not in seen)
            seen.add(change["id"])
        return {"applied": True}
