"""Stable schedule group identities and transactional per-project upgrades."""

import json
import uuid

from . import cloud_sync_store as store


MAX_GROUPS = 512
MAX_ACCOUNT_GROUP_IDS = 50_000


def initialize(db):
    db.execute("""CREATE TABLE IF NOT EXISTS schedule_group_projects (
        username TEXT NOT NULL REFERENCES accounts(username),
        project_id TEXT NOT NULL,
        upgrade_version INTEGER,
        PRIMARY KEY (username, project_id)
    ) WITHOUT ROWID""")
    db.execute("""CREATE TABLE IF NOT EXISTS schedule_group_ids (
        username TEXT NOT NULL,
        project_id TEXT NOT NULL,
        group_id TEXT NOT NULL,
        PRIMARY KEY (username, project_id, group_id),
        FOREIGN KEY (username, project_id) REFERENCES schedule_group_projects (username, project_id)
    ) WITHOUT ROWID""")


def reserve_group_ids(db, username, project_id, additions, *, imported=False):
    if not additions:
        return
    history = {row[0] for row in db.execute(
        "SELECT group_id FROM schedule_group_ids WHERE username = ? AND project_id = ?",
        (username, project_id),
    )}
    if history.intersection(additions):
        raise store.SyncError(409, "group_id_reused")
    if not imported and any(group_id[14] != "4" for group_id in additions):
        raise store.SyncError(400, "invalid_record")
    account_count = db.execute(
        "SELECT COUNT(*) FROM schedule_group_ids WHERE username = ?", (username,)
    ).fetchone()[0]
    if len(history) + len(additions) > MAX_GROUPS or account_count + len(additions) > MAX_ACCOUNT_GROUP_IDS:
        raise store.SyncError(413, "group_history_quota_exceeded")
    db.executemany("INSERT INTO schedule_group_ids VALUES (?, ?, ?)",
                   ((username, project_id, group_id) for group_id in additions))


def apply_project_edit(db, username, project_id, previous_payload, new_payload):
    """Enforce schema authority and reserve IDs for a validated, non-delete edit."""
    has_ids = new_payload.get("group_schema") == 2
    if previous_payload is None:
        if has_ids:
            db.execute("INSERT INTO schedule_group_projects VALUES (?, ?, NULL)", (username, project_id))
            reserve_group_ids(db, username, project_id, [group["id"] for group in new_payload["groups"]])
        return

    had_ids = previous_payload.get("group_schema") == 2
    if had_ids and not has_ids:
        raise store.SyncError(409, "group_schema_conflict")
    if has_ids and not had_ids:
        raise store.SyncError(409, "group_upgrade_required")
    if not has_ids:
        # A device can still submit a task using any previously observed index.
        previous = previous_payload["fields"].get("groups", [])
        groups = new_payload["fields"].get("groups", [])
        if groups[:len(previous)] != previous:
            raise store.SyncError(409, "schedule_groups_append_only")
        return

    previous_ids = {group["id"] for group in previous_payload["groups"]}
    added = [group["id"] for group in new_payload["groups"] if group["id"] not in previous_ids]
    reserve_group_ids(db, username, project_id, added)


def rewrite_record(db, username, original, record, seq, max_payload_bytes):
    if store.byte_size(store.encode(record["payload"])) > max_payload_bytes:
        raise store.SyncError(413, "record_too_large")
    if seq > store.MAX_INTEGER or record["version"] >= store.MAX_INTEGER:
        raise store.SyncError(413, "sync_quota_exceeded")
    record.update(seq=seq, version=record["version"] + 1)
    encoded = store.encode(record)
    db.execute("""UPDATE sync_records SET seq = ?, record = ?
        WHERE username = ? AND kind = ? AND record_id = ?""",
        (seq, encoded, username, record["kind"], record["id"]),
    )
    return store.byte_size(encoded) - store.byte_size(original)


def upgrade(db, username, project_id, request, max_payload_bytes):
    """Upgrade from indexed groups under the caller's SQLite write transaction."""
    from .cloud_schedule import mode

    epoch = db.execute("SELECT epoch FROM sync_meta WHERE singleton = 1").fetchone()[0]
    if request["epoch"] != epoch:
        raise store.SyncError(409, "reset_required")
    schedule = mode(db, username)
    if schedule is None or request["schedule_namespace"] != schedule["namespace"]:
        raise store.SyncError(409, "schedule_not_enabled")
    row = db.execute("""SELECT record FROM sync_records
        WHERE username = ? AND kind = 'schedule_project' AND record_id = ?
          AND json_extract(record, '$.deleted') = 0""", (username, project_id)).fetchone()
    if row is None:
        raise store.SyncError(404, "schedule_project_missing")
    encoded_project = row[0]
    project = json.loads(encoded_project)
    base_version = request["base_version"]
    upgrade_version = base_version + 1
    result = {"epoch": epoch, "project_id": project_id, "version": upgrade_version}
    if project["payload"].get("group_schema") == 2:
        marker = db.execute("""SELECT upgrade_version FROM schedule_group_projects
            WHERE username = ? AND project_id = ?""", (username, project_id)).fetchone()
        if marker is not None and marker[0] == upgrade_version:
            return result
        raise store.SyncError(409, "group_upgrade_conflict")
    if project["version"] != base_version:
        raise store.SyncError(409, "group_upgrade_conflict")

    fields = project["payload"]["fields"]
    labels = fields.pop("groups", [])
    if len(labels) > MAX_GROUPS:
        raise store.SyncError(413, "group_history_quota_exceeded")
    namespace = uuid.UUID(project_id)
    groups = [{"id": str(uuid.uuid5(namespace, f"group:{index}")), "name": name}
              for index, name in enumerate(labels)]
    db.execute("INSERT INTO schedule_group_projects VALUES (?, ?, ?)",
               (username, project_id, upgrade_version))
    reserve_group_ids(db, username, project_id, [group["id"] for group in groups], imported=True)

    seq, size = db.execute("SELECT seq, storage_bytes FROM sync_accounts WHERE username = ?",
                           (username,)).fetchone()
    allowed_size = max(size, store.MAX_STORAGE_BYTES)
    seq += 1
    project["payload"] = {"group_schema": 2, "fields": fields, "groups": groups}
    size += rewrite_record(db, username, encoded_project, project, seq, max_payload_bytes)
    # Read the selection before updating its rows on the same connection.
    items = db.execute("""SELECT item.record FROM schedule_project_refs AS ref
        JOIN sync_records AS item ON item.username = ref.username AND item.kind = 'schedule_item'
          AND item.record_id = ref.item_id
        WHERE ref.username = ? AND ref.project_id = ?
          AND json_extract(item.record, '$.deleted') = 0
          AND (json_extract(item.record, '$.payload.fields.task') = 1
               OR json_extract(item.record, '$.payload.fields.d') IS NULL)
        ORDER BY item.seq""", (username, project_id)).fetchall()
    for (encoded_item,) in items:
        item = json.loads(encoded_item)
        payload = item["payload"]
        index = payload["fields"].pop("group", 0)
        if type(index) is not int or not 0 <= index < len(groups):
            raise store.SyncError(409, "schedule_group_missing")
        payload["group_id"] = groups[index]["id"]
        seq += 1
        size += rewrite_record(db, username, encoded_item, item, seq, max_payload_bytes)
    if size > allowed_size:
        raise store.SyncError(413, "sync_quota_exceeded")
    db.execute("UPDATE sync_accounts SET seq = ?, storage_bytes = ? WHERE username = ?",
               (seq, size, username))
    return result
