"""Validate and back up a PACE cloud database."""

import argparse
import os
from contextlib import closing
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile
import time


class BackupError(ValueError):
    pass


def copy_snapshot(source_path, staged):
    busy_since = None

    def progress(status, remaining, total):
        nonlocal busy_since
        if status in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):
            now = time.monotonic()
            if busy_since is None:
                busy_since = now
            elif now - busy_since >= 10:
                raise BackupError("Source database remained locked")
        else:
            busy_since = None

    with closing(sqlite3.connect(staged)) as destination:
        with closing(sqlite3.connect(source_path.as_uri() + "?mode=ro", uri=True)) as source:
            source.execute("BEGIN")
            columns = {row[1]: (row[2].upper(), row[5]) for row in source.execute("PRAGMA table_info(accounts)")}
            expected = {"username": ("TEXT", 1), "key_digest": ("BLOB", 0),
                        "revision": ("INTEGER", 0), "workspace": ("TEXT", 0)}
            if any(columns.get(name) != definition for name, definition in expected.items()):
                raise BackupError("Source is not a PACE cloud database")
            source.backup(destination, progress=progress)
        if destination.execute("PRAGMA integrity_check").fetchone() != ("ok",):
            raise BackupError("Snapshot failed the SQLite integrity check")


def backup(source_path, output=None):
    source = Path(source_path).resolve()
    if not source.is_file():
        raise BackupError("Source database must be an existing file")

    target = None
    if output is not None:
        target = Path(output)
        target = target.parent.resolve(strict=True) / target.name
        if os.path.lexists(target):
            raise FileExistsError(target)

    with tempfile.TemporaryDirectory(dir=target.parent if target is not None else None,
                                     prefix=".pace-backup-") as directory:
        staged = Path(directory) / "snapshot.sqlite3"
        staged.touch(mode=0o600, exist_ok=False)
        copy_snapshot(source, staged)
        if target is None:
            with staged.open("rb") as snapshot:
                shutil.copyfileobj(snapshot, sys.stdout.buffer)
                sys.stdout.buffer.flush()
            return

        with staged.open("r+b") as snapshot:
            os.fsync(snapshot.fileno())
        # Publish a complete file, with no overwrite even if the name was claimed during the backup.
        if os.name == "nt":
            os.rename(staged, target)
        else:
            os.link(staged, target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", help="publish to a new file instead of writing binary stdout")
    args = parser.parse_args()
    source = os.environ.get("PACE_CLOUD_DB")
    if not source:
        parser.error("Set PACE_CLOUD_DB to the source database path")
    try:
        backup(source, args.output)
    except BackupError as exc:
        parser.exit(1, f"Backup failed: {exc}\n")
    except FileExistsError:
        parser.exit(1, "Backup failed: output already exists\n")
    except sqlite3.Error:
        parser.exit(1, "Backup failed: SQLite database could not be read or validated\n")
    except OSError:
        parser.exit(1, "Backup failed: could not read or publish the snapshot\n")


if __name__ == "__main__":
    main()
