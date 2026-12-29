"""Export one cloud account to a new ZIP from the administrator's shell."""

import argparse
from contextlib import closing
import os
from pathlib import Path
import sqlite3
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile

from .cloud import USERNAME
from .cloud_export_data import ExportError, write_archive


def export_account(db_path, username, destination, *, include_retired=False):
    if not isinstance(username, str) or USERNAME.fullmatch(username) is None:
        raise ExportError("invalid_username")
    source = Path(db_path).resolve(strict=True)
    if not source.is_file():
        raise ExportError("invalid_database_path")
    target = Path(destination)
    target = target.parent.resolve(strict=True) / target.name
    if os.path.lexists(target):
        raise FileExistsError(target)

    fd, staged = tempfile.mkstemp(dir=target.parent, prefix=".pace-export-", suffix=".tmp")
    try:
        with os.fdopen(fd, "wb") as output:
            with closing(sqlite3.connect(source.as_uri() + "?mode=ro", uri=True)) as db:
                db.execute("PRAGMA query_only = ON")
                db.execute("BEGIN")
                with ZipFile(output, "w", compression=ZIP_DEFLATED) as archive:
                    write_archive(db, archive, username, include_retired=include_retired)
            output.flush()
            os.fsync(output.fileno())
        # Publish only after closing the complete ZIP, with no kernel-level overwrite.
        if os.name == "nt":
            os.rename(staged, target)
        else:
            os.link(staged, target)
    finally:
        Path(staged).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("username")
    parser.add_argument("output")
    parser.add_argument("--include-retired", action="store_true", help="explicitly allow export of a retired account")
    args = parser.parse_args()
    path = os.environ.get("PACE_CLOUD_DB")
    if not path:
        parser.error("请设置 PACE_CLOUD_DB")
    try:
        export_account(path, args.username, args.output, include_retired=args.include_retired)
    except ExportError as exc:
        parser.exit(1, f"导出失败 ({exc})\n")
    except FileExistsError:
        parser.exit(1, "导出目标已存在\n")
    except sqlite3.Error:
        parser.exit(1, "无法读取一致的云数据库快照\n")
    except OSError:
        parser.exit(1, "无法发布导出文件，请检查数据库和目录权限，以及非 Windows 文件系统的硬链接支持\n")
    print("账号导出完成")


if __name__ == "__main__":
    main()
