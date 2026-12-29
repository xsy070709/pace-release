"""Validate the wire format for the version 1 incremental sync endpoint."""

import json
import re
import unicodedata
from datetime import date
from urllib.parse import parse_qsl

from . import cloud_schedule
from .cloud_sync_store import FOCUS_DURATION_KIND, SyncError


MAX_REQUEST_BYTES = 1024 * 1024
MAX_PAYLOAD_BYTES = 16 * 1024
MAX_MUTATIONS = 50
MAX_PAGE_SIZE = 100
DEFAULT_PAGE_SIZE = 50
FOCUS_DURATION_ID = "6b594cde-28ec-4f49-85eb-18a53db3e77c"
MAX_INTEGER = (1 << 53) - 1
UUID4 = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
CIVIL_DAY = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")


def uuid4(value):
    return isinstance(value, str) and UUID4.fullmatch(value) is not None


def integer(value, minimum, maximum):
    return type(value) is int and minimum <= value <= maximum


def bounded_text(value, maximum=None, *, empty=False):
    return (isinstance(value, str) and (maximum is None or len(value) <= maximum)
            and (empty or bool(value.strip())))


def civil_day(value):
    if not isinstance(value, str) or CIVIL_DAY.fullmatch(value) is None:
        return False
    try:
        date.fromisoformat(value)
    except ValueError:
        return False
    return True


def note_row(row):
    if not isinstance(row, dict) or not {"text"} <= row.keys() <= {"text", "kind", "checked"}:
        return False
    kind = row.get("kind", "paragraph")
    return (
        kind in ("paragraph", "heading", "bullet", "check")
        and isinstance(row["text"], str)
        and ("checked" not in row or (kind == "check" and type(row["checked"]) is bool))
    )


def attachment_row(row):
    if not isinstance(row, dict) or row.keys() != {"kind", "sha256", "filename", "media"}:
        return False
    name = row["filename"]
    digest = row["sha256"]
    if (row["kind"] != "attachment" or row["media"] not in ("image", "audio", "video", "file")
            or not isinstance(digest, str)
            or re.fullmatch(r"[0-9a-f]{64}", digest) is None
            or not isinstance(name, str) or not 1 <= len(name) <= 120
            or unicodedata.normalize("NFC", name) != name
            or name in {".", ".."} or name[-1] in ". "
            or any(char in '<>:"/\\|?*' or unicodedata.category(char).startswith("C") for char in name)):
        return False
    stem = name.split(".", 1)[0].rstrip(" ").upper()
    return re.fullmatch(r"CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9¹²³]", stem) is None


def note_v2(payload):
    return (
        payload.keys() == {"schema", "title", "folder", "rows"}
        and type(payload["schema"]) is int and payload["schema"] == 2
        and bounded_text(payload["title"], 200, empty=True)
        and integer(payload["folder"], 0, 2)
        and isinstance(payload["rows"], list) and len(payload["rows"]) <= 500
        and all(note_row(row) or attachment_row(row) for row in payload["rows"])
    )


PAYLOAD_FIELDS = {
    "note": {
        "title": lambda value: bounded_text(value, 200, empty=True),
        "folder": lambda value: integer(value, 0, 2),
        "rows": lambda value: isinstance(value, list) and len(value) <= 500 and all(map(note_row, value)),
    },
    "assistant_turn": {
        "thread_id": uuid4,
        "thread_name": lambda value: bounded_text(value, 200),
        "position": lambda value: integer(value, 1, MAX_INTEGER),
        "user": bounded_text,
        "assistant": bounded_text,
    },
    "memory": {
        "key": lambda value: bounded_text(value, 200),
        "value": lambda value: bounded_text(value, 4000),
    },
    "focus_entry": {
        "day": civil_day,
        "minutes": lambda value: integer(value, 1, 1440),
    },
    FOCUS_DURATION_KIND: {
        "minutes": lambda value: value is None or (type(value) is int and value in (15, 25, 45, 60)),
    },
}


def unique_object(pairs):
    value = dict(pairs)
    if len(value) != len(pairs):
        raise ValueError("duplicate JSON field")
    return value


def read_page_query(env):
    query = env.get("QUERY_STRING", "")
    if len(query) > 1024:
        raise SyncError(400, "invalid_sync_request")
    try:
        pairs = parse_qsl(query, keep_blank_values=True, strict_parsing=True, max_num_fields=4)
    except ValueError as exc:
        raise SyncError(400, "invalid_sync_request") from exc
    fields = dict(pairs)
    limit = fields.get("limit", str(DEFAULT_PAGE_SIZE))
    if (len(fields) != len(pairs) or fields.keys() - {"cursor", "limit", "project_description", "focus_preferences"}
            or re.fullmatch(r"[1-9][0-9]{0,2}", limit) is None or int(limit) > MAX_PAGE_SIZE
            or fields.get("project_description", "1") != "1" or fields.get("focus_preferences", "1") != "1"):
        raise SyncError(400, "invalid_sync_request")
    return fields.get("cursor"), int(limit), "project_description" in fields, "focus_preferences" in fields


def read_mutations(env):
    length = env.get("CONTENT_LENGTH", "")
    if env.get("HTTP_TRANSFER_ENCODING") or re.fullmatch(r"[0-9]{1,10}", length) is None:
        raise SyncError(400, "invalid_sync_request")
    length = int(length)
    if length > MAX_REQUEST_BYTES:
        raise SyncError(413, "sync_request_too_large")
    body = env["wsgi.input"].read(length)
    try:
        if len(body) != length:
            raise ValueError("incomplete body")
        request = json.loads(body.decode("utf-8"), object_pairs_hook=unique_object)
    except (ValueError, RecursionError) as exc:
        raise SyncError(400, "invalid_sync_request") from exc

    fields = {"epoch", "receipt_floor", "mutations"}
    if not isinstance(request, dict) or not fields <= request.keys() <= fields | {"schedule_namespace"}:
        raise SyncError(400, "invalid_sync_request")
    mutations = request["mutations"]
    if (not uuid4(request["epoch"]) or not integer(request["receipt_floor"], 0, MAX_INTEGER)
            or not isinstance(mutations, list) or not 1 <= len(mutations) <= MAX_MUTATIONS):
        raise SyncError(400, "invalid_sync_request")

    seen = set()
    for mutation in mutations:
        validate_mutation(mutation)
        if mutation["op_id"] in seen:
            raise SyncError(400, "invalid_sync_request")
        seen.add(mutation["op_id"])
    schedules = any(mutation["kind"] in cloud_schedule.KINDS for mutation in mutations)
    if schedules != ("schedule_namespace" in request) or (schedules and not uuid4(request["schedule_namespace"])):
        raise SyncError(400, "invalid_sync_request")
    return request


def display_receipt(value):
    """Only the outcome of a completed turn, never a proposal or tool handle."""
    if not isinstance(value, dict) or value.keys() != {"state", "editable_count", "count"}:
        return False
    total, count = value["editable_count"], value["count"]
    if not integer(total, 0, 2**31 - 1) or not integer(count, 0, total):
        return False
    if value["state"] == "not_written":
        return total == count == 0
    return value["state"] in ("saved", "failed") and count > 0


def workspace_display(value):
    """An aggregate of an acknowledged operation. IDs belong only to its source."""
    if not isinstance(value, dict) or value.keys() != {"entity", "action", "count"}:
        return False
    entity, action, count = value["entity"], value["action"], value["count"]
    if not integer(count, 1, 20) or (count > 1 and action not in ("delete", "link", "unlink")):
        return False
    if entity == "task":
        return action in ("link", "unlink")
    return (entity in ("note", "project", "countdown") and
            (action in ("create", "edit", "delete") or (entity == "note" and action == "append")))


def validate_mutation(mutation):
    fields = {"op_id", "kind", "id", "base_version", "payload"}
    if not isinstance(mutation, dict) or mutation.keys() != fields:
        raise SyncError(400, "invalid_record")
    kind = mutation["kind"]
    schedule = kind in cloud_schedule.KINDS
    record_id_valid = cloud_schedule.schedule_uuid if schedule else uuid4
    if (not isinstance(kind, str) or (kind not in PAYLOAD_FIELDS and not schedule)
            or not record_id_valid(mutation["id"]) or not uuid4(mutation["op_id"])
            or not integer(mutation["base_version"], 0, MAX_INTEGER)):
        raise SyncError(400, "invalid_record")

    payload = mutation["payload"]
    if kind == FOCUS_DURATION_KIND and (mutation["id"] != FOCUS_DURATION_ID or payload is None):
        raise SyncError(400, "invalid_record")
    if payload is None:
        return
    checks = PAYLOAD_FIELDS.get(kind)
    if kind == "assistant_turn" and isinstance(payload, dict) and "calendar_write" in payload:
        checks = {**checks, "calendar_write": display_receipt}
    elif kind == "assistant_turn" and isinstance(payload, dict) and "workspace_write" in payload:
        checks = {**checks, "workspace_write": workspace_display,
                  "user": lambda text: text == "工作区操作", "assistant": lambda text: text == "工作区回执"}
    valid_regular = (checks is not None and isinstance(payload, dict) and payload.keys() == checks.keys()
                     and all(check(payload[key]) for key, check in checks.items()))
    if not (valid_regular or (kind == "note" and isinstance(payload, dict) and note_v2(payload))
            or (schedule and cloud_schedule.valid_payload(kind, payload))):
        raise SyncError(400, "invalid_record")
    try:
        size = len(json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8"))
    except UnicodeError as exc:
        raise SyncError(400, "invalid_record") from exc
    if size > MAX_PAYLOAD_BYTES:
        raise SyncError(413, "record_too_large")
