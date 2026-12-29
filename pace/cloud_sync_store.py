"""Transactional record storage for the version 1 incremental sync protocol.

Callers own the transaction, including rollback when SyncError escapes a write.
Current rows expose their latest sequence, including permanent tombstones.
Per-account quotas bound retained IDs, live record bytes, and metadata-only
receipts. A receipt floor fences unknown operations after receipt eviction.
"""

import base64
import hmac
import json
import re
import secrets
import uuid


MAX_RECORDS = 10_000
MAX_RECEIPTS = 100_000
MAX_STORAGE_BYTES = 64 * 1024 * 1024
MAX_INTEGER = (1 << 53) - 1
FOCUS_DURATION_KIND = "focus_duration_preference"

SCHEMAS = (
    """CREATE TABLE IF NOT EXISTS sync_meta (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        epoch TEXT NOT NULL,
        cursor_key BLOB NOT NULL
    )""",
    """CREATE TABLE IF NOT EXISTS sync_accounts (
        username TEXT PRIMARY KEY REFERENCES accounts(username),
        seq INTEGER NOT NULL DEFAULT 0,
        record_count INTEGER NOT NULL DEFAULT 0,
        receipt_count INTEGER NOT NULL DEFAULT 0,
        storage_bytes INTEGER NOT NULL DEFAULT 0,
        receipt_floor INTEGER NOT NULL DEFAULT 0
    )""",
    """CREATE TABLE IF NOT EXISTS sync_records (
        username TEXT NOT NULL REFERENCES accounts(username),
        kind TEXT NOT NULL,
        record_id TEXT NOT NULL,
        seq INTEGER NOT NULL,
        record TEXT NOT NULL,
        PRIMARY KEY (username, kind, record_id),
        UNIQUE (username, seq)
    )""",
)
RECEIPT_SCHEMA = """CREATE TABLE IF NOT EXISTS sync_receipts (
    receipt_id INTEGER PRIMARY KEY,
    username TEXT NOT NULL REFERENCES accounts(username),
    op_id TEXT NOT NULL,
    request_digest BLOB NOT NULL,
    result TEXT NOT NULL,
    UNIQUE (username, op_id)
)"""


class SyncError(Exception):
    def __init__(self, status, code):
        super().__init__(code)
        self.status = status
        self.code = code


def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True,
                      allow_nan=False, separators=(",", ":"))


def byte_size(value):
    return len(value.encode("utf-8"))


def initialize(db):
    for schema in SCHEMAS:
        db.execute(schema)
    db.execute("INSERT OR IGNORE INTO sync_meta VALUES (1, ?, ?)", (str(uuid.uuid4()), secrets.token_bytes(32)))
    columns = {row[1] for row in db.execute("PRAGMA table_info(sync_accounts)")}
    legacy_receipts = "receipt_floor" not in columns
    if legacy_receipts:
        db.execute("ALTER TABLE sync_accounts ADD COLUMN receipt_floor INTEGER NOT NULL DEFAULT 0")
        db.execute("DROP TABLE IF EXISTS sync_receipts")
        db.execute("""UPDATE sync_accounts SET storage_bytes = COALESCE((
            SELECT SUM(length(CAST(record AS BLOB))) FROM sync_records
            WHERE sync_records.username = sync_accounts.username
              AND json_extract(record, '$.deleted') = 0
        ), 0)""")
    db.execute(RECEIPT_SCHEMA)
    if legacy_receipts:
        rotate_epoch(db)
    db.execute("CREATE INDEX IF NOT EXISTS sync_receipts_fifo ON sync_receipts (username, receipt_id)")


def reset_epoch(db):
    """Fence devices after an offline database restore, retaining restored data."""
    initialize(db)
    rotate_epoch(db)


def rotate_epoch(db):
    db.execute("UPDATE sync_meta SET epoch = ?, cursor_key = ? WHERE singleton = 1",
               (str(uuid.uuid4()), secrets.token_bytes(32)))
    db.execute("UPDATE sync_accounts SET receipt_count = 0, receipt_floor = 0")
    db.execute("DELETE FROM sync_receipts")


def cursor_signature(key, username, current_epoch, after, upper, *, include_focus_preferences=False):
    scope = [1, current_epoch, username, after, upper]
    if include_focus_preferences:
        scope.append("focus_preferences_v1")
    message = encode(scope).encode("utf-8")
    return hmac.digest(key, message, "sha256").hex()


def cursor_token(current_epoch, after, upper, signature):
    raw = encode([1, current_epoch, after, upper, signature]).encode("utf-8")
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def cursor_bounds(token, key, username, current_epoch, maximum, *, include_focus_preferences=False):
    if not isinstance(token, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,512}", token):
        raise SyncError(400, "invalid_cursor")
    try:
        raw = base64.b64decode(token + "=" * (-len(token) % 4), altchars=b"-_", validate=True)
        values = json.loads(raw.decode("utf-8"))
    except ValueError:
        raise SyncError(400, "invalid_cursor") from None
    if (not isinstance(values, list) or len(values) != 5
            or type(values[0]) is not int or values[0] != 1
            or not isinstance(values[1], str) or re.fullmatch(r"[0-9a-f-]{36}", values[1]) is None
            or type(values[2]) is not int or type(values[3]) is not int
            or not 0 <= values[2] <= values[3] <= MAX_INTEGER
            or not isinstance(values[4], str) or re.fullmatch(r"[0-9a-f]{64}", values[4]) is None):
        raise SyncError(400, "invalid_cursor")
    _, supplied_epoch, after, upper, signature = values
    if cursor_token(supplied_epoch, after, upper, signature) != token:
        raise SyncError(400, "invalid_cursor")
    expected = cursor_signature(key, username, current_epoch, after, upper,
                                include_focus_preferences=include_focus_preferences)
    if supplied_epoch != current_epoch or upper > maximum or not hmac.compare_digest(signature, expected):
        raise SyncError(409, "reset_required")
    return after, upper


def get_page(db, username, cursor, limit, *, include_project_description=False, include_focus_preferences=False):
    from .cloud_schedule import mode

    if type(limit) is not int or not 1 <= limit <= 100:
        raise SyncError(400, "invalid_limit")
    current_epoch, key = db.execute("SELECT epoch, cursor_key FROM sync_meta WHERE singleton = 1").fetchone()
    state = db.execute("SELECT seq, receipt_floor FROM sync_accounts WHERE username = ?", (username,)).fetchone()
    maximum, receipt_floor = state if state else (0, 0)
    after, upper = 0, maximum
    if cursor is not None:
        after, upper = cursor_bounds(cursor, key, username, current_epoch, maximum,
                                     include_focus_preferences=include_focus_preferences)
        if after == upper:
            upper = maximum
    rows = db.execute(
        """SELECT record FROM sync_records WHERE username = ? AND seq > ? AND seq <= ?
           AND (? OR kind <> ?) ORDER BY seq LIMIT ?""",
        (username, after, upper, include_focus_preferences, FOCUS_DURATION_KIND, limit + 1),
    ).fetchall()
    has_more = len(rows) > limit
    changes = [json.loads(row[0]) for row in rows[:limit]]
    if not include_project_description:
        for record in changes:
            if record["kind"] == "schedule_project" and not record["deleted"]:
                record["payload"]["fields"].pop("description", None)
    position = changes[-1]["seq"] if has_more else upper
    signature = cursor_signature(key, username, current_epoch, position, upper,
                                 include_focus_preferences=include_focus_preferences)
    page = {
        "epoch": current_epoch,
        "receipt_floor": receipt_floor,
        "changes": changes,
        "cursor": cursor_token(current_epoch, position, upper, signature),
        "has_more": has_more,
    }
    schedule = mode(db, username)
    if schedule is not None:
        page["schedule"] = schedule
    return page


def record_metadata(record):
    if record is None:
        return None
    return {field: record[field] for field in ("seq", "kind", "id", "version", "deleted")}


def mutate(db, username, request):
    from . import cloud_schedule

    current_epoch, key = db.execute("SELECT epoch, cursor_key FROM sync_meta WHERE singleton = 1").fetchone()
    if request["epoch"] != current_epoch:
        raise SyncError(409, "reset_required")
    namespace = request.get("schedule_namespace")
    if any(mutation["kind"] in cloud_schedule.KINDS for mutation in request["mutations"]):
        schedule = cloud_schedule.mode(db, username)
        if schedule is None or namespace != schedule["namespace"]:
            raise SyncError(409, "schedule_not_enabled")
    db.execute("INSERT OR IGNORE INTO sync_accounts (username) VALUES (?)", (username,))
    state = db.execute(
        """SELECT seq, record_count, receipt_count, storage_bytes, receipt_floor
           FROM sync_accounts WHERE username = ?""",
        (username,),
    ).fetchone()
    sequence, record_count, receipt_count, storage_bytes, receipt_floor = state
    allowed_records = max(record_count, MAX_RECORDS)
    allowed_bytes = max(storage_bytes, MAX_STORAGE_BYTES)
    supplied_floor = request["receipt_floor"]
    if supplied_floor > receipt_floor:
        raise SyncError(409, "receipt_window_expired")

    results = []
    changed_schedule = False
    group_projects = set()
    for mutation in request["mutations"]:
        message = encode(["sync-operation", username, mutation]).encode("utf-8")
        request_digest = hmac.digest(key, message, "sha256")
        prior = db.execute(
            "SELECT request_digest, result FROM sync_receipts WHERE username = ? AND op_id = ?",
            (username, mutation["op_id"]),
        ).fetchone()
        if prior is not None:
            if not hmac.compare_digest(prior[0], request_digest):
                raise SyncError(409, "operation_id_reused")
            results.append(json.loads(prior[1]))
            continue
        if supplied_floor < receipt_floor:
            raise SyncError(409, "receipt_window_expired")

        stored = db.execute(
            "SELECT record FROM sync_records WHERE username = ? AND kind = ? AND record_id = ?",
            (username, mutation["kind"], mutation["id"]),
        ).fetchone()
        record = json.loads(stored[0]) if stored else None
        schedule_kind = mutation["kind"] in cloud_schedule.KINDS
        can_apply = (
            record is None and mutation["base_version"] == 0 and mutation["payload"] is not None
            and (not schedule_kind or mutation["id"][14] == "4")
        ) or (
            record is not None and not record["deleted"]
            and mutation["base_version"] == record["version"]
        )
        status = "conflict"
        if can_apply:
            payload = mutation["payload"]
            if schedule_kind:
                changed_schedule = True
                if mutation["kind"] == "schedule_item":
                    cloud_schedule.set_project_ref(db, username, mutation["id"], payload)
                    if payload is not None and payload.get("project_id") is not None:
                        fields = payload["fields"]
                        if fields.get("task") is True or fields.get("d") is None:
                            group_projects.add(payload["project_id"])
                elif mutation["kind"] == "schedule_project":
                    group_projects.add(mutation["id"])
                    if payload is not None:
                        from .cloud_project_groups import apply_project_edit
                        from .cloud_sync import MAX_PAYLOAD_BYTES

                        previous = record["payload"] if record is not None else None
                        if (previous is not None and "description" in previous["fields"]
                                and "description" not in payload["fields"]):
                            fields = {**payload["fields"], "description": previous["fields"]["description"]}
                            payload = {**payload, "fields": fields}
                            if byte_size(encode(payload)) > MAX_PAYLOAD_BYTES:
                                raise SyncError(413, "record_too_large")
                        apply_project_edit(db, username, mutation["id"], previous, payload)
            if mutation["kind"] == "note":
                from .cloud_attachments import replace_refs

                had_attachments_schema = record is not None and record["payload"].get("schema") == 2
                has_attachments_schema = payload is not None and payload.get("schema") == 2
                if had_attachments_schema and payload is not None and not has_attachments_schema:
                    raise SyncError(409, "note_schema_downgrade")
                if had_attachments_schema or has_attachments_schema:
                    hashes = ([row["sha256"] for row in payload["rows"] if row.get("kind") == "attachment"]
                              if has_attachments_schema else [])
                    replace_refs(db, username, mutation["id"], hashes)
            sequence += 1
            record_count += stored is None
            legacy_position = record.get("legacy_position") if record is not None else None
            record = {
                "seq": sequence,
                "kind": mutation["kind"],
                "id": mutation["id"],
                "version": 1 if record is None else record["version"] + 1,
                "deleted": payload is None,
                "payload": payload,
            }
            if legacy_position is not None:
                record["legacy_position"] = legacy_position
            encoded_record = encode(record)
            if stored is not None:
                storage_bytes -= byte_size(stored[0])
            if not record["deleted"]:
                storage_bytes += byte_size(encoded_record)
            db.execute(
                """INSERT INTO sync_records VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT (username, kind, record_id) DO UPDATE SET
                       seq = excluded.seq, record = excluded.record""",
                (username, mutation["kind"], mutation["id"], sequence, encoded_record),
            )
            status = "applied"

        result = {"op_id": mutation["op_id"], "status": status, "record": record_metadata(record)}
        receipt_count += 1
        db.execute(
            "INSERT INTO sync_receipts (username, op_id, request_digest, result) VALUES (?, ?, ?, ?)",
            (username, mutation["op_id"], request_digest, encode(result)),
        )
        results.append(result)

    if changed_schedule:
        cloud_schedule.check_project_refs(db, username)
        cloud_schedule.check_group_refs(db, username, group_projects)
    if sequence > MAX_INTEGER or record_count > allowed_records or storage_bytes > allowed_bytes:
        raise SyncError(413, "sync_quota_exceeded")
    if receipt_count > MAX_RECEIPTS:
        receipt_floor += 1
        if receipt_floor > MAX_INTEGER:
            raise SyncError(413, "sync_quota_exceeded")
        db.execute(
            """DELETE FROM sync_receipts WHERE receipt_id IN (
                SELECT receipt_id FROM sync_receipts
                WHERE username = ? ORDER BY receipt_id LIMIT ?
            )""",
            (username, receipt_count - MAX_RECEIPTS),
        )
        receipt_count = MAX_RECEIPTS

    db.execute(
        """UPDATE sync_accounts
           SET seq = ?, record_count = ?, receipt_count = ?, storage_bytes = ?, receipt_floor = ?
           WHERE username = ?""",
        (sequence, record_count, receipt_count, storage_bytes, receipt_floor, username),
    )
    return {"epoch": current_epoch, "receipt_floor": receipt_floor, "results": results}
