"""Account-scoped note attachment blobs and references.

Callers own the transaction. Writes must run in an immediate transaction so
quota checks, attachment deletion, and note reference changes serialize.
"""

import hashlib
import re
import time

from .cloud_sync_store import SyncError


MAX_BLOB_BYTES = 8 * 1024 * 1024
MAX_STORAGE_BYTES = 128 * 1024 * 1024
MAX_BLOBS = 512
ORPHAN_AGE_SECONDS = 24 * 60 * 60
MAX_COLLECT = 32
DIGEST = re.compile(r"[0-9a-f]{64}")

SCHEMAS = (
    """CREATE TABLE IF NOT EXISTS attachment_blobs (
        username TEXT NOT NULL REFERENCES accounts(username),
        sha256 TEXT NOT NULL,
        data BLOB NOT NULL,
        staged_at INTEGER NOT NULL,
        PRIMARY KEY (username, sha256)
    )""",
    """CREATE TABLE IF NOT EXISTS attachment_refs (
        username TEXT NOT NULL,
        note_id TEXT NOT NULL,
        sha256 TEXT NOT NULL,
        PRIMARY KEY (username, note_id, sha256),
        FOREIGN KEY (username, sha256) REFERENCES attachment_blobs (username, sha256)
    ) WITHOUT ROWID""",
    "CREATE INDEX IF NOT EXISTS attachment_refs_digest ON attachment_refs (username, sha256)",
)


def initialize(db):
    for schema in SCHEMAS:
        db.execute(schema)


def valid_digest(value):
    return isinstance(value, str) and DIGEST.fullmatch(value) is not None


def upload(db, username, sha256, data):
    if not valid_digest(sha256):
        raise SyncError(400, "invalid_attachment_digest")
    if not data:
        raise SyncError(400, "empty_attachment")
    if len(data) > MAX_BLOB_BYTES:
        raise SyncError(413, "attachment_too_large")
    if hashlib.sha256(data).hexdigest() != sha256:
        raise SyncError(422, "attachment_digest_mismatch")

    now = int(time.time())
    existing = db.execute(
        "SELECT data FROM attachment_blobs WHERE username = ? AND sha256 = ?",
        (username, sha256),
    ).fetchone()
    if existing is not None:
        if existing[0] != data:
            raise SyncError(503, "attachment_corrupt")
        db.execute(
            """UPDATE attachment_blobs SET staged_at = MAX(staged_at, ?)
               WHERE username = ? AND sha256 = ?""",
            (now, username, sha256),
        )
        return False

    count, stored_bytes = db.execute(
        """SELECT COUNT(*), COALESCE(SUM(length(data)), 0)
           FROM attachment_blobs WHERE username = ?""",
        (username,),
    ).fetchone()
    if count >= MAX_BLOBS or stored_bytes + len(data) > MAX_STORAGE_BYTES:
        raise SyncError(413, "attachment_quota_exceeded")
    db.execute(
        "INSERT INTO attachment_blobs (username, sha256, data, staged_at) VALUES (?, ?, ?, ?)",
        (username, sha256, data, now),
    )
    return True


def download(db, username, sha256):
    row = db.execute(
        "SELECT data FROM attachment_blobs WHERE username = ? AND sha256 = ?",
        (username, sha256),
    ).fetchone()
    if row is None:
        raise SyncError(404, "attachment_not_found")
    data = row[0]
    if not isinstance(data, bytes) or hashlib.sha256(data).hexdigest() != sha256:
        raise SyncError(503, "attachment_corrupt")
    return data


def delete(db, username, sha256):
    if db.execute(
        "SELECT 1 FROM attachment_refs WHERE username = ? AND sha256 = ? LIMIT 1",
        (username, sha256),
    ).fetchone() is not None:
        raise SyncError(409, "attachment_in_use")
    db.execute("DELETE FROM attachment_blobs WHERE username = ? AND sha256 = ?", (username, sha256))


def collect(db, username):
    cutoff = int(time.time()) - ORPHAN_AGE_SECONDS
    return db.execute(
        """DELETE FROM attachment_blobs WHERE username = ? AND sha256 IN (
               SELECT blob.sha256 FROM attachment_blobs AS blob
               WHERE blob.username = ? AND blob.staged_at <= ? AND NOT EXISTS (
                   SELECT 1 FROM attachment_refs AS ref
                   WHERE ref.username = blob.username AND ref.sha256 = blob.sha256
               ) ORDER BY blob.staged_at, blob.sha256 LIMIT ?
           )""",
        (username, username, cutoff, MAX_COLLECT),
    ).rowcount


def replace_refs(db, username, note_id, hashes):
    wanted = set(hashes)
    previous = {row[0] for row in db.execute(
        "SELECT sha256 FROM attachment_refs WHERE username = ? AND note_id = ?",
        (username, note_id),
    )}
    added = wanted - previous
    for sha256 in added:
        if db.execute(
            "SELECT 1 FROM attachment_blobs WHERE username = ? AND sha256 = ?",
            (username, sha256),
        ).fetchone() is None:
            raise SyncError(409, "attachment_missing")

    removed = previous - wanted
    if removed:
        now = int(time.time())
        db.executemany(
            "DELETE FROM attachment_refs WHERE username = ? AND note_id = ? AND sha256 = ?",
            [(username, note_id, sha256) for sha256 in removed],
        )
        db.executemany(
            """UPDATE attachment_blobs SET staged_at = MAX(staged_at, ?)
               WHERE username = ? AND sha256 = ?""",
            [(now, username, sha256) for sha256 in removed],
        )
    db.executemany(
        "INSERT INTO attachment_refs (username, note_id, sha256) VALUES (?, ?, ?)",
        [(username, note_id, sha256) for sha256 in added],
    )
