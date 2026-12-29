"""Legacy schedule validation and record cutover."""

import hashlib
import json
import re
import uuid

from . import cloud_sync_store as store
from .cloud_project_groups import MAX_GROUPS


MAX_INTEGER = store.MAX_INTEGER
KINDS = ("schedule_item", "schedule_project", "schedule_countdown")
COLLECTIONS = dict(zip(KINDS, ("data", "projects", "countdowns")))
PROJECT_DESCRIPTION_FIELDS = ("description", "desc")
MAX_PROJECT_DESCRIPTION = 4_000


def valid_integer(value):
    return type(value) is int and -MAX_INTEGER <= value <= MAX_INTEGER


def valid_rows(rows, required, optional, strict=False):
    return isinstance(rows, list) and all(
        isinstance(row, dict)
        and (not strict or row.keys() <= required.keys() | optional.keys())
        and all(check(row.get(key)) for key, check in required.items())
        and all(key not in row or check(row[key]) for key, check in optional.items())
        for row in rows
    )


def is_text(value):
    return isinstance(value, str)


def is_boolean(value):
    return type(value) is bool


def is_project_description(value):
    return isinstance(value, str) and len(value) <= MAX_PROJECT_DESCRIPTION


def has_legacy_project_description(workspace):
    return workspace is not None and any(
        project.keys() & PROJECT_DESCRIPTION_FIELDS for project in workspace["projects"]
    )


def valid_workspace(value, strict=False):
    if not isinstance(value, dict) or value.keys() != {"data", "projects", "countdowns", "seq"}:
        return False
    seq = value["seq"]
    if not valid_integer(seq) or seq < 0:
        return False
    data, projects, countdowns = value["data"], value["projects"], value["countdowns"]
    if not valid_rows(data, {"id": valid_integer, "t": is_text}, {
        **dict.fromkeys(("s", "e", "p", "group", "priority", "rem", "due", "until", "seriesDay", "endDay"), valid_integer),
        **dict.fromkeys(("d", "series"), lambda n: n is None or valid_integer(n)),
        **dict.fromkeys(("short", "loc", "remark"), is_text),
        **dict.fromkeys(("task", "done", "all_day"), is_boolean),
        "rep": lambda s: s is None or is_text(s),
        "device_uid": lambda s: is_text(s) and re.fullmatch(r"[0-9a-f]{32}", s) is not None,
    }, strict):
        return False
    ids = {row["id"] for row in data}
    if len(ids) != len(data) or any(not 0 < row_id <= seq for row_id in ids):
        return False
    # All-day rows use an exclusive end day and need no clock fields.
    # Earlier clients may have stored both clock fields; preserve them on
    # round-trip. A timed row must still have both valid clocks.
    for row in data:
        if row.get("all_day") is True:
            if (not valid_integer(row.get("d")) or not valid_integer(row.get("endDay"))
                    or row["endDay"] <= row["d"] or ("s" in row) != ("e" in row)):
                return False
        elif "s" not in row or "e" not in row:
            return False
    if not valid_rows(projects, {"idx": valid_integer, "name": is_text}, {
        "c": is_text,
        "start": valid_integer,
        "end": valid_integer,
        "groups": lambda items: isinstance(items, list) and all(map(is_text, items)),
        "visible": is_boolean,
        "fold": is_boolean,
        **dict.fromkeys(PROJECT_DESCRIPTION_FIELDS, is_project_description),
    }, strict):
        return False
    if not valid_rows(countdowns, {"day": valid_integer, "title": is_text}, {"id": valid_integer}, strict):
        return False
    countdown_ids = [row["id"] for row in countdowns if "id" in row]
    return len(set(countdown_ids)) == len(countdown_ids) and all(0 < n <= seq for n in countdown_ids)


def initialize(db):
    db.execute("""CREATE TABLE IF NOT EXISTS schedule_cutovers (
        username TEXT PRIMARY KEY REFERENCES accounts(username), namespace TEXT NOT NULL,
        revision INTEGER NOT NULL, stamp TEXT NOT NULL, legacy_seq INTEGER NOT NULL
    )""")
    db.execute("""CREATE TRIGGER IF NOT EXISTS freeze_migrated_workspace
        BEFORE UPDATE OF workspace, revision ON accounts
        WHEN EXISTS (SELECT 1 FROM schedule_cutovers WHERE username = OLD.username)
        BEGIN SELECT RAISE(ABORT, 'workspace migrated'); END""")
    db.execute("""CREATE TABLE IF NOT EXISTS schedule_project_refs (
        username TEXT NOT NULL REFERENCES accounts(username), item_id TEXT NOT NULL,
        project_id TEXT NOT NULL, PRIMARY KEY (username, item_id)
    ) WITHOUT ROWID""")


def mode(db, username):
    row = db.execute("""SELECT namespace, revision, stamp, legacy_seq
                        FROM schedule_cutovers WHERE username = ?""", (username,)).fetchone()
    return dict(zip(("namespace", "revision", "stamp", "legacy_seq"), row)) if row is not None else None


def schedule_uuid(value):
    return isinstance(value, str) and re.fullmatch(
        r"[0-9a-f]{8}-[0-9a-f]{4}-[45][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}", value
    ) is not None


def valid_payload(kind, payload):
    if not isinstance(payload, dict) or not isinstance(payload.get("fields"), dict):
        return False
    row = payload["fields"]
    if kind == "schedule_item":
        if (payload.keys() - {"fields", "project_id", "series_id", "group_id"}
                or row.keys() & {"id", "p", "series"}
                or any(payload.get(field) is not None and not schedule_uuid(payload[field])
                       for field in ("project_id", "series_id"))
                or ("group_id" in payload and (
                    not schedule_uuid(payload["group_id"]) or payload.get("project_id") is None
                    or "group" in row or not (row.get("task") is True or row.get("d") is None)))):
            return False
        row = {**row, "id": 1}
    else:
        legacy_id = "idx" if kind == "schedule_project" else "id"
        if kind == "schedule_project" and payload.get("group_schema") == 2 and type(payload.get("group_schema")) is int:
            groups = payload.get("groups")
            if (payload.keys() != {"fields", "group_schema", "groups"} or "groups" in row
                    or not isinstance(groups, list) or len(groups) > MAX_GROUPS
                    or any(not isinstance(g, dict) or g.keys() != {"id", "name"}
                           or not schedule_uuid(g["id"]) or not is_text(g["name"]) for g in groups)
                    or len({g["id"] for g in groups}) != len(groups)):
                return False
            row = {**row, "groups": [g["name"] for g in groups]}
        elif payload.keys() != {"fields"}:
            return False
        if legacy_id in row or (kind == "schedule_project" and "desc" in row):
            return False
        row = {**row, legacy_id: 1}
    workspace = {"data": [], "projects": [], "countdowns": [], "seq": 1}
    workspace[COLLECTIONS[kind]] = [row]
    return valid_workspace(workspace, strict=True)


def imported_id(namespace, kind, key):
    return str(uuid.uuid5(uuid.UUID(namespace), f"{kind}:{key}"))


def records_from_snapshot(workspace, namespace):
    project_ids = {}
    for row in workspace["projects"]:
        key = row["idx"]
        if not 0 < key <= workspace["seq"] or key in project_ids:
            raise store.SyncError(409, "invalid_schedule_snapshot")
        project_ids[key] = imported_id(namespace, "schedule_project", key)

    for kind, collection in COLLECTIONS.items():
        for index, row in enumerate(workspace[collection]):
            fields = dict(row)
            if kind == "schedule_project":
                record_id = project_ids[fields.pop("idx")]
                if "desc" in fields:
                    alias = fields.pop("desc")
                    if "description" in fields and fields["description"] != alias:
                        raise store.SyncError(409, "invalid_schedule_snapshot")
                    fields.setdefault("description", alias)
            else:
                key = fields.pop("id", f"position:{index}")
                record_id = imported_id(namespace, kind, key)
            payload = {"fields": fields}
            if kind == "schedule_item":
                if "p" in fields:
                    project = fields.pop("p")
                    if project != 0 and project not in project_ids:
                        raise store.SyncError(409, "invalid_schedule_snapshot")
                    payload["project_id"] = project_ids.get(project)
                if "series" in fields:
                    series = fields.pop("series")
                    if series is not None and not 0 < series <= workspace["seq"]:
                        raise store.SyncError(409, "invalid_schedule_snapshot")
                    payload["series_id"] = imported_id(namespace, "schedule_series", series) if series else None
            yield kind, record_id, index, payload


def set_project_ref(db, username, item_id, payload):
    project_id = payload.get("project_id") if payload is not None else None
    if project_id is None:
        db.execute("DELETE FROM schedule_project_refs WHERE username = ? AND item_id = ?", (username, item_id))
    else:
        db.execute("""INSERT INTO schedule_project_refs VALUES (?, ?, ?)
                   ON CONFLICT (username, item_id) DO UPDATE SET project_id = excluded.project_id""",
                   (username, item_id, project_id))


def check_project_refs(db, username):
    missing = db.execute("""SELECT 1 FROM schedule_project_refs AS ref
        WHERE ref.username = ? AND NOT EXISTS (
            SELECT 1 FROM sync_records AS project
            WHERE project.username = ref.username AND project.kind = 'schedule_project'
              AND project.record_id = ref.project_id AND json_extract(project.record, '$.deleted') = 0
        ) LIMIT 1""", (username,)).fetchone()
    if missing:
        raise store.SyncError(409, "schedule_project_missing")


def check_group_refs(db, username, projects=None):
    # This matches the Flutter project's task filter and default group index.
    if projects is not None and not projects:
        return
    selected = "" if projects is None else f"AND ref.project_id IN ({','.join('?' for _ in projects)})"
    rows = db.execute(f"""SELECT ref.project_id, json_extract(item.record, '$.payload.group_id'),
               COALESCE(json_extract(item.record, '$.payload.fields.group'), 0)
        FROM schedule_project_refs AS ref JOIN sync_records AS item
          ON item.username = ref.username AND item.kind = 'schedule_item' AND item.record_id = ref.item_id
        WHERE ref.username = ? AND json_extract(item.record, '$.deleted') = 0
          AND (json_extract(item.record, '$.payload.fields.task') = 1
               OR json_extract(item.record, '$.payload.fields.d') IS NULL) {selected}
        """, (username, *(projects or ())))
    group_specs = {}
    for project_id, group_id, index in rows:
        if project_id not in group_specs:
            record = db.execute("""SELECT record FROM sync_records WHERE username = ?
                AND kind = 'schedule_project' AND record_id = ?""", (username, project_id)).fetchone()[0]
            project = json.loads(record)["payload"]
            stable = project.get("group_schema") == 2
            groups = ({group["id"] for group in project["groups"]} if stable
                      else range(len(project["fields"].get("groups", []))))
            group_specs[project_id] = stable, groups
        stable, groups = group_specs[project_id]
        if stable != (group_id is not None):
            raise store.SyncError(409, "group_schema_conflict")
        if (group_id if group_id is not None else index) not in groups:
            error = "invalid_schedule_snapshot" if projects is None else "schedule_group_missing"
            raise store.SyncError(409, error)


def migrate(db, account, request, max_payload_bytes):
    epoch = db.execute("SELECT epoch FROM sync_meta WHERE singleton = 1").fetchone()[0]
    if request["epoch"] != epoch:
        raise store.SyncError(409, "reset_required")
    username = account["username"]
    saved_mode = mode(db, username)
    if saved_mode is not None:
        if any(request[key] != saved_mode[key] for key in ("revision", "stamp")):
            raise store.SyncError(409, "workspace_migrated")
        return {"epoch": epoch, "schedule": saved_mode}

    raw = account["workspace"]
    stamp = hashlib.sha256((raw or "").encode("utf-8")).hexdigest()
    revision = account["revision"]
    if revision != request["revision"] or stamp != request["stamp"]:
        raise store.SyncError(409, "revision_conflict")
    try:
        workspace = json.loads(raw) if raw is not None else {"data": [], "projects": [], "countdowns": [], "seq": 0}
    except (ValueError, RecursionError) as exc:
        raise store.SyncError(409, "invalid_schedule_snapshot") from exc
    if not valid_workspace(workspace, strict=True):
        raise store.SyncError(409, "invalid_schedule_snapshot")

    namespace = str(uuid.uuid4())
    db.execute("INSERT OR IGNORE INTO sync_accounts (username) VALUES (?)", (username,))
    sequence, count, size = db.execute("""SELECT seq, record_count, storage_bytes FROM sync_accounts
                                          WHERE username = ?""", (username,)).fetchone()
    for kind, record_id, index, payload in records_from_snapshot(workspace, namespace):
        try:
            payload_size = store.byte_size(store.encode(payload))
        except UnicodeError as exc:
            raise store.SyncError(409, "invalid_schedule_snapshot") from exc
        if payload_size > max_payload_bytes:
            raise store.SyncError(413, "record_too_large")
        sequence += 1
        count += 1
        record = {"seq": sequence, "kind": kind, "id": record_id, "version": 1,
                  "deleted": False, "payload": payload, "legacy_position": index}
        encoded = store.encode(record)
        size += store.byte_size(encoded)
        if sequence > MAX_INTEGER or count > store.MAX_RECORDS or size > store.MAX_STORAGE_BYTES:
            raise store.SyncError(413, "sync_quota_exceeded")
        db.execute("INSERT INTO sync_records VALUES (?, ?, ?, ?, ?)", (username, kind, record_id, sequence, encoded))
        if kind == "schedule_item":
            set_project_ref(db, username, record_id, payload)
    check_project_refs(db, username)
    check_group_refs(db, username)
    db.execute("UPDATE sync_accounts SET seq = ?, record_count = ?, storage_bytes = ? WHERE username = ?",
               (sequence, count, size, username))
    db.execute("UPDATE accounts SET workspace = NULL WHERE username = ?", (username,))
    db.execute("INSERT INTO schedule_cutovers VALUES (?, ?, ?, ?, ?)",
               (username, namespace, revision, stamp, workspace["seq"]))
    return {"epoch": epoch, "schedule": mode(db, username)}
