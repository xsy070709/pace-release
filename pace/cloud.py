"""Account-scoped workspace storage for the PACE cloud service."""

import argparse
import base64
import hashlib
import json
import os
import re
import secrets
import sqlite3
import time
import threading
from collections import deque, OrderedDict
import uuid
from contextlib import closing
from http import HTTPStatus

from . import cloud_accounts, cloud_attachments, cloud_project_groups, cloud_schedule, cloud_sync, cloud_sync_store
from .cloud_accounts import digest


MAX_BODY = 4 * 1024 * 1024
MAX_INTEGER = (1 << 53) - 1
USERNAME = re.compile(r"[a-z][a-z0-9_-]{2,31}")
ACCESS_KEY = re.compile(r"[A-Za-z0-9_-]{43}")
SCHEMA = """CREATE TABLE IF NOT EXISTS accounts (
    username TEXT PRIMARY KEY,
    key_digest BLOB,
    revision INTEGER NOT NULL DEFAULT 0,
    workspace TEXT
)"""
SESSION_SCHEMA = """CREATE TABLE IF NOT EXISTS sessions (
    token_digest BLOB PRIMARY KEY,
    username TEXT NOT NULL REFERENCES accounts(username),
    expires INTEGER NOT NULL
)"""
SESSION_LIFETIME = 90 * 24 * 3600


def connect(path):
    db = sqlite3.connect(path)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA secure_delete = ON")
    db.execute("PRAGMA foreign_keys = ON")
    return db


def initialize(path):
    with closing(connect(path)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        db.execute(SCHEMA)
        db.execute(SESSION_SCHEMA)
        db.execute("CREATE INDEX IF NOT EXISTS sessions_account ON sessions(username)")
        cloud_accounts.initialize(db)
        cloud_sync_store.initialize(db)
        cloud_attachments.initialize(db)
        cloud_schedule.initialize(db)
        cloud_project_groups.initialize(db)


def account(path, operation, username):
    if not USERNAME.fullmatch(username):
        raise ValueError("账号须为 3–32 个小写字母、数字、下划线或连字符，以字母开头")
    if operation not in {"create", "rotate", "disable", "retire"}:
        raise ValueError("未知账号操作")
    key = secrets.token_urlsafe(32) if operation in {"create", "rotate"} else None
    value = digest(key) if key else None
    with closing(connect(path)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        if operation == "create":
            try:
                cloud_accounts.create_account(db, username, value)
            except sqlite3.IntegrityError as exc:
                raise ValueError("账号已存在") from exc
        elif operation == "retire":
            cloud_accounts.retire(db, username)
        elif operation == "rotate" and cloud_accounts.is_retired(db, username):
            raise ValueError("账号已退役")
        elif not db.execute("UPDATE accounts SET key_digest = ? WHERE username = ?", (value, username)).rowcount:
            raise ValueError("账号不存在")
        else:
            db.execute("DELETE FROM sessions WHERE username = ?", (username,))
    return key


def credentials(header):
    scheme, _, encoded = header.partition(" ")
    if scheme.lower() != "basic" or not 1 <= len(encoded) <= 220:
        return None
    try:
        user, _, key = base64.b64decode(encoded, validate=True).decode("ascii").partition(":")
    except ValueError:
        return None
    if USERNAME.fullmatch(user) and cloud_accounts.PASSWORD.fullmatch(key):
        return user, key
    return None


def bearer(header):
    scheme, _, token = header.partition(" ")
    if scheme.lower() == "bearer" and ACCESS_KEY.fullmatch(token):
        return digest(token)
    return None


def authorized_session(db, token, *, include_workspace=False):
    columns = "accounts.*" if include_workspace else "accounts.username"
    return db.execute(
        f"""SELECT {columns} FROM sessions JOIN accounts USING (username)
            WHERE token_digest = ? AND expires > ? AND key_digest IS NOT NULL""",
        (token, int(time.time())),
    ).fetchone()


def authorized_account(db, basic, token, *, allow_password=False):
    if token is not None:
        return authorized_session(db, token, include_workspace=True)
    if basic is not None:
        username, supplied = basic
        row = db.execute("SELECT * FROM accounts WHERE username = ?", (username,)).fetchone()
        stored = row["key_digest"] if row else None
        if (allow_password or (isinstance(stored, bytes) and len(stored) == 32)) and cloud_accounts.verify_password(stored, supplied):
            return row
    return None


def session_request(db_path, env, start):
    if env.get("CONTENT_LENGTH", "") not in {"", "0"} or env.get("HTTP_TRANSFER_ENCODING"):
        return reply(start, 400, {"error": "unexpected_body"})
    header = env.get("HTTP_AUTHORIZATION", "")
    with closing(connect(db_path)) as db, db:
        if env["REQUEST_METHOD"] == "DELETE":
            token = bearer(header)
            if token is None:
                return unauthorized(start)
            db.execute("DELETE FROM sessions WHERE token_digest = ?", (token,))
            return reply(start, 200, {"revoked": True})
        db.execute("BEGIN IMMEDIATE")
        row = authorized_account(db, credentials(header), None, allow_password=True)
        if row is None:
            return unauthorized(start)
        now = int(time.time())
        db.execute("DELETE FROM sessions WHERE expires <= ?", (now,))
        token = secrets.token_urlsafe(32)
        db.execute(
            "INSERT INTO sessions VALUES (?, ?, ?)",
            (digest(token), row["username"], now + SESSION_LIFETIME),
        )
        return reply(start, 200, {"token": token})


def registration_request(db_path, env, start, mode="invitation", limit=50):
    if mode == "closed":
        raise cloud_sync_store.SyncError(403, "registration_closed")
    if env.get("CONTENT_TYPE", "").partition(";")[0].strip().lower() != "application/json":
        return reply(start, 415, {"error": "json_required"})
    length = env.get("CONTENT_LENGTH", "")
    if (env.get("QUERY_STRING") or env.get("HTTP_TRANSFER_ENCODING")
            or re.fullmatch(r"[0-9]{1,4}", length) is None or not 1 <= int(length) <= 512):
        raise cloud_sync_store.SyncError(400, "invalid_registration")
    raw = env["wsgi.input"].read(int(length))
    try:
        if len(raw) != int(length):
            raise ValueError("incomplete body")
        request = json.loads(raw.decode("utf-8"), object_pairs_hook=cloud_sync.unique_object)
    except (ValueError, RecursionError) as exc:
        raise cloud_sync_store.SyncError(400, "invalid_registration") from exc
    if isinstance(request, dict) and request.keys() == {"username", "password"}:
        if mode != "self_service":
            raise cloud_sync_store.SyncError(403, "registration_closed")
        username, password = request["username"], request["password"]
        if (not isinstance(username, str) or USERNAME.fullmatch(username) is None
                or not isinstance(password, str) or cloud_accounts.PASSWORD.fullmatch(password) is None):
            raise cloud_sync_store.SyncError(400, "invalid_registration")
        with closing(connect(db_path)) as db, db:
            db.execute("BEGIN IMMEDIATE")
            result = cloud_accounts.register_self(db, username, password, limit)
        return reply(start, 201, result)
    if not isinstance(request, dict) or request.keys() != {"username", "invitation"}:
        raise cloud_sync_store.SyncError(400, "invalid_registration")
    username, invitation = request["username"], request["invitation"]
    if (not isinstance(username, str) or USERNAME.fullmatch(username) is None
            or not isinstance(invitation, str) or ACCESS_KEY.fullmatch(invitation) is None):
        raise cloud_sync_store.SyncError(400, "invalid_registration")

    with closing(connect(db_path)) as db:
        if not cloud_accounts.invitation_available(db, invitation):
            raise cloud_sync_store.SyncError(403, "invalid_invitation")
        with db:
            db.execute("BEGIN IMMEDIATE")
            result = cloud_accounts.register(db, username, invitation)
    return reply(start, 201, result)


def encode(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")


def reply(start, status, value, *, extra=()):
    body = encode(value)
    headers = [
        ("Content-Type", "application/json; charset=utf-8"),
        ("Content-Length", str(len(body))),
        ("Cache-Control", "no-store"),
        *extra,
    ]
    start(f"{status} {HTTPStatus(status).phrase}", headers)
    return [body]


def unauthorized(start, *, scheme="Basic"):
    return reply(start, 401, {"error": "unauthorized"},
                 extra=[("WWW-Authenticate", f'{scheme} realm="PACE Cloud"')])


def read_update(env, require_stamp):
    length = env.get("CONTENT_LENGTH", "")
    if not re.fullmatch(r"[0-9]{1,10}", length):
        raise ValueError("invalid_content_length")
    length = int(length)
    if length > MAX_BODY:
        raise OverflowError
    body = env["wsgi.input"].read(length)
    if len(body) != length:
        raise ValueError("incomplete_body")
    value = json.loads(body.decode("utf-8"))
    fields = {"workspace", "revision", "stamp"} if require_stamp else {"workspace", "revision"}
    if not isinstance(value, dict) or value.keys() != fields:
        raise ValueError("invalid_update")
    revision, workspace = value["revision"], value["workspace"]
    if (not cloud_schedule.valid_integer(revision) or not 0 <= revision < MAX_INTEGER
            or not cloud_schedule.valid_workspace(workspace, require_stamp)):
        raise ValueError("invalid_workspace")
    expected_stamp = value.get("stamp")
    if require_stamp and (not isinstance(expected_stamp, str) or not re.fullmatch(r"[0-9a-f]{64}", expected_stamp)):
        raise ValueError("invalid_stamp")
    return revision, expected_stamp, workspace, encode(workspace).decode("utf-8")


def workspace_reply(start, revision, workspace, encoded, token):
    response = {"revision": revision, "workspace": workspace}
    if token is not None:
        response["stamp"] = hashlib.sha256((encoded or "").encode("utf-8")).hexdigest()
    return reply(start, 200, response)


def workspace_request(db_path, env, start):
    header = env.get("HTTP_AUTHORIZATION", "")
    basic, token = credentials(header), bearer(header)
    if basic is None and token is None:
        return unauthorized(start)
    with closing(connect(db_path)) as db:
        if env["REQUEST_METHOD"] == "GET":
            db.execute("BEGIN")
        row = authorized_account(db, basic, token)
        if row is None:
            return unauthorized(start)
        if cloud_schedule.mode(db, row["username"]) is not None:
            return reply(start, 409, {"error": "workspace_migrated"})
        if env["REQUEST_METHOD"] == "GET":
            saved = json.loads(row["workspace"]) if row["workspace"] is not None else None
            return workspace_reply(start, row["revision"], saved, row["workspace"], token)

        if env.get("CONTENT_TYPE", "").partition(";")[0].strip().lower() != "application/json":
            return reply(start, 415, {"error": "json_required"})
        try:
            expected, expected_stamp, value, encoded = read_update(env, token is not None)
        except OverflowError:
            return reply(start, 413, {"error": "workspace_too_large"})
        except (ValueError, RecursionError):
            return reply(start, 400, {"error": "invalid_workspace"})
        if cloud_schedule.has_legacy_project_description(value):
            return reply(start, 409, {"error": "project_description_requires_cutover"})

        with db:
            db.execute("BEGIN IMMEDIATE")
            row = authorized_account(db, basic, token)
            if row is None:
                return unauthorized(start)
            if cloud_schedule.mode(db, row["username"]) is not None:
                return reply(start, 409, {"error": "workspace_migrated"})
            stored = json.loads(row["workspace"]) if row["workspace"] is not None else None
            if cloud_schedule.has_legacy_project_description(stored):
                return reply(start, 409, {"error": "project_description_requires_cutover"})
            if expected_stamp is not None:
                stamp = hashlib.sha256((row["workspace"] or "").encode("utf-8")).hexdigest()
                if stamp != expected_stamp:
                    return reply(start, 409, {"error": "revision_conflict"})
                if stored is not None and value["seq"] < stored["seq"]:
                    return reply(start, 409, {"error": "sequence_regression"})
            changed = db.execute(
                """UPDATE accounts SET workspace = ?, revision = revision + 1
                   WHERE username = ? AND revision = ?""",
                (encoded, row["username"], expected),
            ).rowcount
            if not changed:
                return reply(start, 409, {"error": "revision_conflict"})
        return workspace_reply(start, expected + 1, value, encoded, token)


def read_schedule_command(env, error):
    length = env.get("CONTENT_LENGTH", "")
    if (env.get("QUERY_STRING") or env.get("HTTP_TRANSFER_ENCODING")
            or re.fullmatch(r"[0-9]{1,4}", length) is None or not 1 <= int(length) <= 512):
        raise cloud_sync_store.SyncError(400, error)
    raw = env["wsgi.input"].read(int(length))
    try:
        if len(raw) != int(length):
            raise ValueError("incomplete body")
        return json.loads(raw.decode("utf-8"), object_pairs_hook=cloud_sync.unique_object)
    except (ValueError, RecursionError) as exc:
        raise cloud_sync_store.SyncError(400, error) from exc


def migrate_schedule_request(db_path, env, start):
    token = bearer(env.get("HTTP_AUTHORIZATION", ""))
    if token is None:
        return unauthorized(start, scheme="Bearer")
    with closing(connect(db_path)) as db:
        if authorized_session(db, token) is None:
            return unauthorized(start, scheme="Bearer")
        if env.get("CONTENT_TYPE", "").partition(";")[0].strip().lower() != "application/json":
            return reply(start, 415, {"error": "json_required"})
        request = read_schedule_command(env, "invalid_migration")
        if (not isinstance(request, dict) or request.keys() != {"epoch", "revision", "stamp"}
                or not cloud_sync.uuid4(request["epoch"])
                or not cloud_sync.integer(request["revision"], 0, MAX_INTEGER)
                or not isinstance(request["stamp"], str) or re.fullmatch(r"[0-9a-f]{64}", request["stamp"]) is None):
            raise cloud_sync_store.SyncError(400, "invalid_migration")
        with db:
            db.execute("BEGIN IMMEDIATE")
            account = authorized_session(db, token, include_workspace=True)
            if account is None:
                return unauthorized(start, scheme="Bearer")
            result = cloud_schedule.migrate(db, account, request, cloud_sync.MAX_PAYLOAD_BYTES)
    return reply(start, 200, result)


def upgrade_groups_request(db_path, env, start, project_id):
    token = bearer(env.get("HTTP_AUTHORIZATION", ""))
    if token is None:
        return unauthorized(start, scheme="Bearer")
    with closing(connect(db_path)) as db:
        if authorized_session(db, token) is None:
            return unauthorized(start, scheme="Bearer")
        if env.get("CONTENT_TYPE", "").partition(";")[0].strip().lower() != "application/json":
            return reply(start, 415, {"error": "json_required"})
        request = read_schedule_command(env, "invalid_group_upgrade")
        if (not cloud_schedule.schedule_uuid(project_id) or not isinstance(request, dict)
                or request.keys() != {"epoch", "schedule_namespace", "base_version"}
                or not cloud_sync.uuid4(request["epoch"]) or not cloud_sync.uuid4(request["schedule_namespace"])
                or not cloud_sync.integer(request["base_version"], 1, MAX_INTEGER)):
            raise cloud_sync_store.SyncError(400, "invalid_group_upgrade")
        with db:
            db.execute("BEGIN IMMEDIATE")
            session = authorized_session(db, token)
            if session is None:
                return unauthorized(start, scheme="Bearer")
            result = cloud_project_groups.upgrade(db, session["username"], project_id, request, cloud_sync.MAX_PAYLOAD_BYTES)
    return reply(start, 200, result)


def sync_request(db_path, env, start):
    token = bearer(env.get("HTTP_AUTHORIZATION", ""))
    if token is None:
        return unauthorized(start, scheme="Bearer")

    writing = env["REQUEST_METHOD"] == "POST"
    with closing(connect(db_path)) as db:
        if writing:
            if authorized_session(db, token) is None:
                return unauthorized(start, scheme="Bearer")
            if env.get("CONTENT_TYPE", "").partition(";")[0].strip().lower() != "application/json":
                return reply(start, 415, {"error": "json_required"})
            if env.get("QUERY_STRING"):
                raise cloud_sync_store.SyncError(400, "invalid_sync_request")
            request = cloud_sync.read_mutations(env)

        with db:
            db.execute("BEGIN IMMEDIATE" if writing else "BEGIN")
            session = authorized_session(db, token)
            if session is None:
                return unauthorized(start, scheme="Bearer")
            username = session["username"]
            if writing:
                result = cloud_sync_store.mutate(db, username, request)
            else:
                if env.get("CONTENT_LENGTH", "") not in {"", "0"} or env.get("HTTP_TRANSFER_ENCODING"):
                    raise cloud_sync_store.SyncError(400, "invalid_sync_request")
                cursor, limit, include_description, include_focus = cloud_sync.read_page_query(env)
                result = cloud_sync_store.get_page(db, username, cursor, limit,
                                                   include_project_description=include_description,
                                                   include_focus_preferences=include_focus)
                # The client must see support on this connection before it
                # can send display-only calendar outcomes with assistant turns.
                result["assistant_history"] = 1
    return reply(start, 200, result)


def read_attachment(env):
    if env.get("CONTENT_TYPE", "").strip().lower() != "application/octet-stream":
        raise cloud_sync_store.SyncError(415, "binary_required")
    length = env.get("CONTENT_LENGTH", "")
    if (env.get("HTTP_TRANSFER_ENCODING") or env.get("HTTP_CONTENT_ENCODING")
            or env.get("HTTP_CONTENT_RANGE") or re.fullmatch(r"[0-9]{1,10}", length) is None):
        raise cloud_sync_store.SyncError(400, "invalid_attachment_request")
    size = int(length)
    if size > cloud_attachments.MAX_BLOB_BYTES:
        raise cloud_sync_store.SyncError(413, "attachment_too_large")
    if size == 0:
        raise cloud_sync_store.SyncError(400, "empty_attachment")
    data = env["wsgi.input"].read(size)
    if len(data) != size:
        raise cloud_sync_store.SyncError(400, "invalid_attachment_request")
    return data


def attachment_request(db_path, env, start, sha256):
    token = bearer(env.get("HTTP_AUTHORIZATION", ""))
    if token is None:
        return unauthorized(start, scheme="Bearer")
    method = env["REQUEST_METHOD"]
    if env.get("QUERY_STRING"):
        raise cloud_sync_store.SyncError(400, "invalid_attachment_request")
    if sha256 is not None and not cloud_attachments.valid_digest(sha256):
        raise cloud_sync_store.SyncError(400, "invalid_attachment_digest")
    if method != "PUT" and (env.get("CONTENT_LENGTH", "") not in {"", "0"}
                            or env.get("HTTP_TRANSFER_ENCODING")):
        raise cloud_sync_store.SyncError(400, "invalid_attachment_request")

    with closing(connect(db_path)) as db:
        if method == "PUT":
            if authorized_session(db, token) is None:
                return unauthorized(start, scheme="Bearer")
            data = read_attachment(env)
        with db:
            db.execute("BEGIN" if method == "GET" else "BEGIN IMMEDIATE")
            session = authorized_session(db, token)
            if session is None:
                return unauthorized(start, scheme="Bearer")
            username = session["username"]
            if method == "GET":
                data = cloud_attachments.download(db, username, sha256)
            elif method == "PUT":
                created = cloud_attachments.upload(db, username, sha256, data)
            elif method == "DELETE":
                cloud_attachments.delete(db, username, sha256)
            else:
                deleted = cloud_attachments.collect(db, username)

    if method == "GET":
        start("200 OK", [
            ("Content-Type", "application/octet-stream"),
            ("Content-Length", str(len(data))),
            ("Content-Disposition", "attachment"),
            ("X-Content-Type-Options", "nosniff"),
            ("Cache-Control", "no-store"),
        ])
        return [data]
    if method == "PUT":
        return reply(start, 201 if created else 200, {"sha256": sha256, "size": len(data)})
    if method == "DELETE":
        start("204 No Content", [("Cache-Control", "no-store")])
        return []
    return reply(start, 200, {"deleted": deleted})


def create_app(db_path=None):
    path = db_path if db_path is not None else os.environ["PACE_CLOUD_DB"]
    mode = os.environ.get("PACE_CLOUD_REGISTRATION_MODE", "invitation")
    if mode not in {"closed", "invitation", "self_service"}:
        raise ValueError("invalid registration mode")
    limit = int(os.environ.get("PACE_CLOUD_ACCOUNT_LIMIT", "50"))
    if not 1 <= limit <= 10000:
        raise ValueError("invalid account limit")
    initialize(path)
    # Bound the cost of self-service login and registration before doing password hashing.
    # REMOTE_ADDR is the immediate peer; a reverse proxy may conservatively share a bucket.
    attempts, global_attempts, rate_lock = OrderedDict(), deque(), threading.Lock()

    def admit(env):
        now, peer = time.monotonic(), env.get("REMOTE_ADDR", "")
        with rate_lock:
            while global_attempts and global_attempts[0] <= now - 60:
                global_attempts.popleft()
            bucket = attempts.get(peer)
            if bucket is None:
                if len(attempts) >= 1024:
                    for old_peer, old_times in list(attempts.items()):
                        if not old_times or old_times[-1] <= now - 60:
                            attempts.pop(old_peer)
                    if len(attempts) >= 1024:
                        return False
                bucket = attempts[peer] = deque()
            while bucket and bucket[0] <= now - 60:
                bucket.popleft()
            if len(bucket) >= 30 or len(global_attempts) >= 120:
                return False
            bucket.append(now)
            global_attempts.append(now)
            return True

    def app(env, start):
        route, method = env["PATH_INFO"], env["REQUEST_METHOD"]
        try:
            if (method == "POST"
                    and route in {"/v1/account/register", "/v1/session"} and not admit(env)):
                return reply(start, 429, {"error": "rate_limited"}, extra=[("Retry-After", "60")])
            if route == "/healthz" and method == "GET":
                with closing(connect(path)) as db:
                    db.execute("SELECT username FROM accounts LIMIT 1").fetchone()
                return reply(start, 200, {"status": "ok"})
            if route == "/v1/workspace":
                if method in {"GET", "PUT"}:
                    return workspace_request(path, env, start)
                allow = "GET, PUT"
            elif route == "/v1/session":
                if method in {"POST", "DELETE"}:
                    return session_request(path, env, start)
                allow = "POST, DELETE"
            elif route == "/v1/account/register":
                if method == "GET":
                    return reply(start, 200, {"mode": mode})
                if method == "POST":
                    return registration_request(path, env, start, mode, limit)
                allow = "GET, POST"
            elif route == "/v1/sync":
                if method in {"GET", "POST"}:
                    return sync_request(path, env, start)
                allow = "GET, POST"
            elif route == "/v1/schedule/migrate":
                if method == "POST":
                    return migrate_schedule_request(path, env, start)
                allow = "POST"
            elif route.startswith("/v1/schedule/projects/") and route.endswith("/groups/upgrade"):
                if method == "POST":
                    project_id = route.removeprefix("/v1/schedule/projects/").removesuffix("/groups/upgrade")
                    return upgrade_groups_request(path, env, start, project_id)
                allow = "POST"
            elif route == "/v1/attachments/gc":
                if method == "POST":
                    return attachment_request(path, env, start, None)
                allow = "POST"
            elif route.startswith("/v1/attachments/"):
                if method in {"GET", "PUT", "DELETE"}:
                    return attachment_request(path, env, start, route[len("/v1/attachments/"):])
                allow = "GET, PUT, DELETE"
            else:
                return reply(start, 404, {"error": "not_found"})
            return reply(start, 405, {"error": "method_not_allowed"}, extra=[("Allow", allow)])
        except cloud_sync_store.SyncError as exc:
            return reply(start, exc.status, {"error": exc.code})
        except sqlite3.OperationalError:
            return reply(start, 503, {"error": "storage_unavailable"})

    return app


def main():
    parser = argparse.ArgumentParser(description="PACE 云同步账号管理")
    commands = parser.add_subparsers(dest="command", required=True)
    account_command = commands.add_parser("account")
    account_command.add_argument("operation", choices=["create", "rotate", "disable", "retire"])
    account_command.add_argument("username")
    account_command.add_argument("--confirm")
    invite_command = commands.add_parser("invite")
    invite_operations = invite_command.add_subparsers(dest="operation", required=True)
    invite_operations.add_parser("create").add_argument("--hours", type=int, default=24)
    invite_operations.add_parser("revoke").add_argument("id", type=uuid.UUID)
    args = parser.parse_args()
    if args.command == "account" and args.operation == "retire" and args.confirm != args.username:
        parser.error("退役账号须用 --confirm 重复填写用户名")
    path = os.environ.get("PACE_CLOUD_DB")
    if not path:
        parser.error("请设置 PACE_CLOUD_DB")
    try:
        initialize(path)
        if args.command == "invite":
            with closing(connect(path)) as db, db:
                db.execute("BEGIN IMMEDIATE")
                if args.operation == "create":
                    invitation = cloud_accounts.issue_invite(db, args.hours)
                else:
                    cloud_accounts.revoke_invite(db, str(args.id))
            if args.operation == "create":
                print(encode(invitation).decode("utf-8"))
            return
        key = account(path, args.operation, args.username)
    except (ValueError, cloud_sync_store.SyncError) as exc:
        parser.exit(1, f"{exc}\n")
    except sqlite3.Error:
        parser.exit(1, "无法更新云数据库\n")
    if args.operation == "retire":
        print(f"已退役 {args.username}")
    elif key is None:
        print(f"已停用 {args.username}")
    else:
        print(f"账号 {args.username}\n口令 {key}")


if __name__ == "__main__":
    main()
