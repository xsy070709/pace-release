"""Restore a SQLite snapshot while the app service is stopped."""

import argparse
import os
from contextlib import closing
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile

try:
    from pace.cloud_accounts import initialize as initialize_accounts
    from pace.cloud_sync_store import reset_epoch
except ModuleNotFoundError as exc:
    if exc.name != "pace":
        raise
    # Direct execution from a source checkout puts deploy/cloud on sys.path.
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
    from pace.cloud_accounts import initialize as initialize_accounts
    from pace.cloud_sync_store import reset_epoch


def has_table(db, table):
    return db.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", (table,)).fetchone() is not None


def schedule_authorities(db):
    if not has_table(db, "schedule_cutovers"):
        return {}
    return dict(db.execute("SELECT username, namespace FROM schedule_cutovers"))


def project_group_history(db):
    return tuple(
        set(db.execute(f"SELECT username, project_id, {field} FROM {table}")) if has_table(db, table) else set()
        for table, field in (("schedule_group_projects", "upgrade_version"), ("schedule_group_ids", "group_id"))
    )


def account_states(db):
    if has_table(db, "account_lifecycle"):
        rows = db.execute("""SELECT accounts.username, key_digest, account_id, retired
            FROM accounts LEFT JOIN account_lifecycle USING (username)""")
    else:
        rows = db.execute("SELECT username, key_digest, NULL, 0 FROM accounts")
    return {username: (key, account_id, bool(retired)) for username, key, account_id, retired in rows}


def verify_account_restore(current, incoming):
    if any(not account_id for _, account_id, _ in current.values()):
        raise SystemExit("Current database has accounts without identities; upgrade it before restoring")
    if any(not account_id for _, account_id, _ in incoming.values()):
        raise SystemExit("Backup has accounts without identities; in-place restore requires matching account identities")
    for username, (key, account_id, retired) in current.items():
        if username not in incoming:
            raise SystemExit("Backup would remove an existing account")
        restored_key, restored_id, restored_retired = incoming[username]
        if account_id != restored_id:
            raise SystemExit("Backup does not preserve an existing account identity")
        if retired and not restored_retired:
            raise SystemExit("Backup would revert account retirement")
        if key != restored_key:
            raise SystemExit("Backup does not preserve current account credentials")


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--new-database", action="store_true", help="restore to a destination with no current database")
args = parser.parse_args()
database = Path(os.environ["PACE_CLOUD_DB"])
existing_database = database.exists()
if existing_database and args.new_database:
    parser.error("--new-database requires a destination with no current database")
if not existing_database and not args.new_database:
    parser.error("A missing destination requires --new-database")

with tempfile.TemporaryDirectory(dir=database.parent) as directory:
    incoming = Path(directory) / "incoming.sqlite3"
    with incoming.open("wb") as output:
        shutil.copyfileobj(sys.stdin.buffer, output)
    with incoming.open("rb") as snapshot_file:
        if snapshot_file.read(16) != b"SQLite format 3\x00":
            raise SystemExit("Backup is not a SQLite database")
    with closing(sqlite3.connect(incoming)) as snapshot, snapshot:
        snapshot.execute("PRAGMA secure_delete = ON")
        if snapshot.execute("PRAGMA integrity_check").fetchone() != ("ok",):
            raise SystemExit("Backup failed the SQLite integrity check")
        columns = {column[1] for column in snapshot.execute("PRAGMA table_info(accounts)")}
        if not {"username", "key_digest", "revision", "workspace"} <= columns:
            raise SystemExit("Backup does not contain PACE cloud accounts")
        incoming_authorities = schedule_authorities(snapshot)
        incoming_group_history = project_group_history(snapshot)
        incoming_accounts = account_states(snapshot)
        if any(retired and key is not None for key, _, retired in incoming_accounts.values()):
            raise SystemExit("Backup contains active credentials for a retired account")
        snapshot.execute("BEGIN IMMEDIATE")
        for table in ("sessions", "account_invitations"):
            if has_table(snapshot, table):
                snapshot.execute(f"DELETE FROM {table}")
        if args.new_database:
            initialize_accounts(snapshot)
        reset_epoch(snapshot)
    if database.exists() != existing_database:
        raise SystemExit("Restore destination changed during verification")
    if existing_database:
        with closing(sqlite3.connect(database.resolve().as_uri() + "?mode=ro", uri=True)) as current:
            if any(incoming_authorities.get(user) != namespace
                   for user, namespace in schedule_authorities(current).items()):
                raise SystemExit("Backup would revert a schedule cutover")
            if any(not current_history <= restored_history for current_history, restored_history
                   in zip(project_group_history(current), incoming_group_history)):
                raise SystemExit("Backup would revert project group history")
            verify_account_restore(account_states(current), incoming_accounts)
            with closing(sqlite3.connect(str(database) + ".before-restore")) as previous:
                current.backup(previous)
    for suffix in ("-wal", "-shm"):
        Path(str(database) + suffix).unlink(missing_ok=True)
    os.replace(incoming, database)
