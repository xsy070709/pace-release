"""Write the portable data for one account from an open SQLite read snapshot."""

import json

from . import cloud_attachments, cloud_schedule, cloud_sync, cloud_sync_store
from .cloud import MAX_BODY, USERNAME, encode


class ExportError(ValueError):
    """An export error safe to report without including stored user content."""


def stored_json(raw, error):
    try:
        return json.loads(raw, object_pairs_hook=cloud_sync.unique_object)
    except (TypeError, ValueError, RecursionError):
        raise ExportError(error) from None


def write_workspace(db, archive, username):
    size, raw = db.execute(
        """SELECT length(CAST(workspace AS BLOB)),
                  CASE WHEN length(CAST(workspace AS BLOB)) <= ? THEN workspace END
           FROM accounts WHERE username = ?""",
        (MAX_BODY, username),
    ).fetchone()
    workspace = None
    if size is not None:
        workspace = stored_json(raw, "invalid_workspace")
        if not cloud_schedule.valid_workspace(workspace, strict=True):
            raise ExportError("invalid_workspace")
    try:
        archive.writestr("workspace.json", encode(workspace))
    except UnicodeError:
        raise ExportError("invalid_workspace") from None


def schedule_authority(db, archive, username, tables):
    cutover = None
    if "schedule_cutovers" in tables:
        cutover = db.execute(
            "SELECT namespace, legacy_seq FROM schedule_cutovers WHERE username = ?", (username,),
        ).fetchone()
    if cutover is None:
        write_workspace(db, archive, username)
        return {"authority": "legacy", "snapshot": "workspace.json"}
    namespace, legacy_seq = cutover
    if (not cloud_sync.uuid4(namespace)
            or not cloud_sync.integer(legacy_seq, 0, cloud_sync.MAX_INTEGER)
            or "sync_records" not in tables):
        raise ExportError("invalid_schedule")
    return {"authority": "records", "namespace": namespace, "legacy_seq": legacy_seq}


def portable_record(raw, kind, record_id, seq, migrated):
    record = stored_json(raw, "invalid_record")
    required = {"seq", "kind", "id", "version", "deleted", "payload"}
    is_schedule = kind in cloud_schedule.KINDS
    if (not isinstance(record, dict) or not required <= record.keys() <= required | {"legacy_position"}
            or (record["kind"], record["id"], record["seq"]) != (kind, record_id, seq)
            or not cloud_sync.integer(record["seq"], 1, cloud_sync.MAX_INTEGER)
            or not cloud_sync.integer(record["version"], 1, cloud_sync.MAX_INTEGER)
            or type(record["deleted"]) is not bool
            or record["deleted"] != (record["payload"] is None)
            or ("legacy_position" in record and (
                not is_schedule
                or not cloud_sync.integer(record["legacy_position"], 0, cloud_sync.MAX_INTEGER)
            ))):
        raise ExportError("invalid_record")
    if record["deleted"]:
        return None
    if is_schedule and not migrated:
        raise ExportError("invalid_schedule")
    try:
        cloud_sync.validate_mutation({
            "kind": kind, "id": record_id, "payload": record["payload"],
            "op_id": "00000000-0000-4000-8000-000000000000", "base_version": record["version"],
        })
    except cloud_sync_store.SyncError:
        raise ExportError("invalid_record") from None
    fields = {"kind", "id", "version", "payload", "legacy_position"}
    return {key: record[key] for key in record if key in fields}


def check_schedule_references(projects, references):
    for project_id, group_id, group_index in references:
        if project_id not in projects:
            raise ExportError("invalid_schedule_reference")
        if group_index is None:
            continue
        stable, groups = projects[project_id]
        if stable != (group_id is not None) or (group_id if stable else group_index) not in groups:
            raise ExportError("invalid_schedule_reference")


def write_records(db, archive, username, tables, migrated):
    hashes = set()
    projects = {}
    references = []
    stored_bytes = 0
    with archive.open("records.jsonl", "w") as output:
        if "sync_records" not in tables:
            return hashes
        # Bound individual reads even if a database contains malformed oversized rows.
        rows = db.execute(
            """SELECT kind, record_id, seq, length(CAST(record AS BLOB)),
                      CASE WHEN length(CAST(record AS BLOB)) <= ? THEN record END
               FROM sync_records WHERE username = ? ORDER BY kind, record_id""",
            (cloud_sync.MAX_PAYLOAD_BYTES + 1024, username),
        )
        for count, (kind, record_id, seq, size, raw) in enumerate(rows, 1):
            if count > cloud_sync_store.MAX_RECORDS:
                raise ExportError("sync_quota_exceeded")
            record = portable_record(raw, kind, record_id, seq, migrated)
            if record is None:
                continue
            stored_bytes += size
            if stored_bytes > cloud_sync_store.MAX_STORAGE_BYTES:
                raise ExportError("sync_quota_exceeded")
            payload = record["payload"]
            if kind == "note" and payload.get("schema") == 2:
                hashes.update(row["sha256"] for row in payload["rows"] if row.get("kind") == "attachment")
                if len(hashes) > cloud_attachments.MAX_BLOBS:
                    raise ExportError("attachment_quota_exceeded")
            elif kind == "schedule_project":
                stable = payload.get("group_schema") == 2
                groups = ({group["id"] for group in payload["groups"]} if stable
                          else range(len(payload["fields"].get("groups", []))))
                projects[record_id] = stable, groups
            elif kind == "schedule_item" and payload.get("project_id") is not None:
                fields = payload["fields"]
                index = fields.get("group", 0) if fields.get("task") is True or fields.get("d") is None else None
                references.append((payload["project_id"], payload.get("group_id"), index))
            output.write(encode(record) + b"\n")
    check_schedule_references(projects, references)
    return hashes


def write_attachments(db, archive, username, tables, hashes):
    if hashes and "attachment_blobs" not in tables:
        raise ExportError("attachment_missing")
    attachments = []
    stored_bytes = 0
    for sha256 in sorted(hashes):
        row = db.execute(
            """SELECT typeof(data), length(data) FROM attachment_blobs
               WHERE username = ? AND sha256 = ?""",
            (username, sha256),
        ).fetchone()
        if row is None:
            raise ExportError("attachment_missing")
        data_type, size = row
        if data_type != "blob" or size < 1:
            raise ExportError("attachment_corrupt")
        stored_bytes += size
        if size > cloud_attachments.MAX_BLOB_BYTES or stored_bytes > cloud_attachments.MAX_STORAGE_BYTES:
            raise ExportError("attachment_quota_exceeded")
        try:
            data = cloud_attachments.download(db, username, sha256)
        except cloud_sync_store.SyncError as exc:
            code = "attachment_missing" if exc.status == 404 else "attachment_corrupt"
            raise ExportError(code) from None
        path = f"attachments/{sha256}"
        archive.writestr(path, data)
        attachments.append({"sha256": sha256, "size": size, "path": path})
    return attachments


def write_archive(db, archive, username, *, include_retired=False):
    if not isinstance(username, str) or USERNAME.fullmatch(username) is None:
        raise ExportError("invalid_username")
    if db.execute("SELECT 1 FROM accounts WHERE username = ?", (username,)).fetchone() is None:
        raise ExportError("account_not_found")
    tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    retired = False
    if "account_lifecycle" in tables:
        row = db.execute("SELECT retired FROM account_lifecycle WHERE username = ?", (username,)).fetchone()
        if row is None or row[0] not in (0, 1):
            raise ExportError("invalid_account_lifecycle")
        retired = bool(row[0])
    if retired and include_retired is not True:
        raise ExportError("account_retired")

    schedule = schedule_authority(db, archive, username, tables)
    hashes = write_records(db, archive, username, tables, schedule["authority"] == "records")
    attachments = write_attachments(db, archive, username, tables, hashes)
    archive.writestr("manifest.json", encode({
        "format": "pace-account-export",
        "version": 1,
        "username": username,
        "retired": retired,
        "schedule": schedule,
        "records": "records.jsonl",
        "attachments": attachments,
    }))
