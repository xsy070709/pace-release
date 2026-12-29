"""Import the previous local assistant database once, leaving the source intact."""
from pathlib import Path
import sqlite3
import sys
from contextlib import closing
from tempfile import TemporaryDirectory

def migrate(source: Path, target: Path):
    if target.exists():
        return
    target.parent.mkdir(exist_ok=True, parents=True)
    with TemporaryDirectory(dir=target.parent) as tmp:
        snapshot = Path(tmp) / target.name
        with closing(sqlite3.connect(source.resolve().as_uri() + "?mode=ro", uri=True)) as old, closing(sqlite3.connect(snapshot)) as new:
            old.backup(new)
            if new.execute("PRAGMA quick_check").fetchone() != ("ok",):
                raise ValueError("数据库完整性检查失败")
        snapshot.rename(target)

if __name__ == "__main__":
    migrate(Path(sys.argv[1]), Path(sys.argv[2]))
