"""Transactional account admission and permanent retirement.

Callers serialize writes with BEGIN IMMEDIATE and commit or roll back the
entire operation. Invitations are only stored as digests and expire in UTC.
"""

import hashlib
import re
import secrets
import time
import uuid

from .cloud_sync_store import SyncError


INVITATION = re.compile(r"[A-Za-z0-9_-]{43}")
MAX_PENDING_INVITES = 128
MAX_INVITE_HOURS = 168
PASSWORD = re.compile(r"[!-~]{12,128}")
_PASSWORD_PREFIX = b"pbkdf2-sha256-v1:"
_PASSWORD_ROUNDS = 600_000


def password_digest(password):
    if not isinstance(password, str) or PASSWORD.fullmatch(password) is None:
        raise SyncError(400, "invalid_password")
    salt = secrets.token_bytes(16)
    return _PASSWORD_PREFIX + salt + hashlib.pbkdf2_hmac(
        "sha256", password.encode("ascii"), salt, _PASSWORD_ROUNDS)


def verify_password(stored, supplied):
    if not isinstance(stored, bytes):
        return False
    if len(stored) == 32:  # Existing high-entropy generated access keys.
        return INVITATION.fullmatch(supplied) is not None and secrets.compare_digest(stored, digest(supplied))
    if len(stored) != len(_PASSWORD_PREFIX) + 48 or not stored.startswith(_PASSWORD_PREFIX):
        return False
    if PASSWORD.fullmatch(supplied) is None:
        return False
    salt = stored[len(_PASSWORD_PREFIX):len(_PASSWORD_PREFIX)+16]
    candidate = hashlib.pbkdf2_hmac("sha256", supplied.encode("ascii"), salt, _PASSWORD_ROUNDS)
    return secrets.compare_digest(stored[-32:], candidate)


def register_self(db, username, password, limit):
    # Called under BEGIN IMMEDIATE; disabled/retired accounts also count towards resource cap.
    if db.execute("SELECT 1 FROM accounts WHERE username = ?", (username,)).fetchone():
        raise SyncError(409, "username_unavailable")
    if db.execute("SELECT COUNT(*) FROM accounts").fetchone()[0] >= limit:
        raise SyncError(403, "registration_capacity")
    create_account(db, username, password_digest(password))
    return {"username": username, "registered": True}



def initialize(db):
    db.execute("""CREATE TABLE IF NOT EXISTS account_lifecycle (
        username TEXT PRIMARY KEY NOT NULL REFERENCES accounts(username),
        account_id TEXT NOT NULL UNIQUE,
        retired INTEGER NOT NULL DEFAULT 0 CHECK (retired IN (0, 1))
    )""")
    db.execute("""CREATE TABLE IF NOT EXISTS account_invitations (
        id TEXT PRIMARY KEY NOT NULL,
        token_digest BLOB NOT NULL UNIQUE,
        expires INTEGER NOT NULL
    )""")
    db.execute("""CREATE TRIGGER IF NOT EXISTS retired_account_credentials
        BEFORE UPDATE OF key_digest ON accounts
        WHEN NEW.key_digest IS NOT NULL AND EXISTS (
            SELECT 1 FROM account_lifecycle WHERE username = OLD.username AND retired = 1
        )
        BEGIN
            SELECT RAISE(ABORT, 'account_retired');
        END""")
    missing = db.execute("""SELECT accounts.username FROM accounts
        LEFT JOIN account_lifecycle USING (username)
        WHERE account_lifecycle.username IS NULL""").fetchall()
    db.executemany("INSERT INTO account_lifecycle (username, account_id) VALUES (?, ?)",
                   ((row[0], str(uuid.uuid4())) for row in missing))


def digest(token):
    # Access keys, sessions, and invitations are server-generated 256-bit tokens.
    return hashlib.sha256(token.encode("ascii")).digest()


def create_account(db, username, key_digest):
    db.execute("INSERT INTO accounts (username, key_digest) VALUES (?, ?)", (username, key_digest))
    db.execute("INSERT INTO account_lifecycle (username, account_id) VALUES (?, ?)",
               (username, str(uuid.uuid4())))


def is_retired(db, username):
    return db.execute("SELECT 1 FROM account_lifecycle WHERE username = ? AND retired = 1",
                      (username,)).fetchone() is not None


def retire(db, username):
    if not db.execute("UPDATE accounts SET key_digest = NULL WHERE username = ?", (username,)).rowcount:
        raise ValueError("账号不存在")
    db.execute("""INSERT INTO account_lifecycle (username, account_id, retired) VALUES (?, ?, 1)
        ON CONFLICT (username) DO UPDATE SET retired = 1""", (username, str(uuid.uuid4())))
    db.execute("DELETE FROM sessions WHERE username = ?", (username,))


def issue_invite(db, hours):
    if type(hours) is not int or not 1 <= hours <= MAX_INVITE_HOURS:
        raise ValueError(f"邀请有效期须为 1–{MAX_INVITE_HOURS} 小时")
    now = int(time.time())
    db.execute("DELETE FROM account_invitations WHERE expires <= ?", (now,))
    if db.execute("SELECT COUNT(*) FROM account_invitations").fetchone()[0] >= MAX_PENDING_INVITES:
        raise ValueError(f"待使用邀请已达 {MAX_PENDING_INVITES} 个，请先撤销不再需要的邀请")
    invite_id, invitation, expires = str(uuid.uuid4()), secrets.token_urlsafe(32), now + hours * 3600
    db.execute("INSERT INTO account_invitations (id, token_digest, expires) VALUES (?, ?, ?)",
               (invite_id, digest(invitation), expires))
    return {"id": invite_id, "invitation": invitation, "expires": expires}


def revoke_invite(db, invite_id):
    return bool(db.execute("DELETE FROM account_invitations WHERE id = ?", (invite_id,)).rowcount)


def invitation_available(db, invitation):
    if not isinstance(invitation, str) or INVITATION.fullmatch(invitation) is None:
        return False
    return db.execute("SELECT 1 FROM account_invitations WHERE token_digest = ? AND expires > ?",
                      (digest(invitation), int(time.time()))).fetchone() is not None


def register(db, username, invitation):
    # Recheck after acquiring the write lock, even if the request checked first.
    if not invitation_available(db, invitation):
        raise SyncError(403, "invalid_invitation")
    if db.execute("SELECT 1 FROM accounts WHERE username = ?", (username,)).fetchone():
        raise SyncError(409, "username_unavailable")
    key = secrets.token_urlsafe(32)
    create_account(db, username, digest(key))
    db.execute("DELETE FROM account_invitations WHERE token_digest = ?", (digest(invitation),))
    return {"username": username, "key": key}
