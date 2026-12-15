#!/usr/bin/env python3

import os
import sqlite3
import tempfile
import time
from pathlib import Path
from datetime import datetime

os.umask(0o077)

ROOTS = [
    Path("/srv/students"),
    Path("/srv/flask"),
    Path("/var/www"),
    Path("/home/appuser/students_deployer"),
    Path("/home/appuser/apps"),
]

DEST = Path(
    os.environ.get(
        "BACKUP_DB_DIR",
        str(Path.home() / "backup-work/database_backup")
    )
) / "sqlite"

EXCLUDE_DIRS = {
    "venv",
    ".venv",
    "env",
    ".env",
    ".git",
    "__pycache__",
    "node_modules",
    "site-packages",
    ".cache",
}

EXTENSIONS = {
    ".db",
    ".sqlite",
    ".sqlite3",
}

SQLITE_HEADER = b"SQLite format 3\x00"


def log(message):
    now = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{now}] {message}", flush=True)


def scan_error(error):
    raise error


def find_databases():
    for root in ROOTS:
        if not root.is_dir():
            raise FileNotFoundError(root)

        for current, dirs, files in os.walk(
            root,
            followlinks=False,
            onerror=scan_error,
        ):
            dirs[:] = [
                d for d in dirs
                if d not in EXCLUDE_DIRS
            ]

            for name in sorted(files):
                path = Path(current) / name

                if path.suffix.lower() not in EXTENSIONS:
                    continue

                if name.endswith(".mv.db"):
                    continue

                if path.is_symlink():
                    continue

                if not path.is_file():
                    continue

                with path.open("rb") as f:
                    header = f.read(16)

                if header == SQLITE_HEADER:
                    yield path
                else:
                    log(f"SKIP: SQLite以外: {path}")


def backup_database(source):
    relative = source.relative_to("/")
    target = DEST / relative

    target.parent.mkdir(
        parents=True,
        exist_ok=True,
        mode=0o700,
    )

    fd, name = tempfile.mkstemp(
        prefix=".backup-",
        suffix=".tmp",
        dir=target.parent,
    )

    os.close(fd)
    temporary = Path(name)

    src = None
    dst = None

    deadline = time.monotonic() + 60

    def progress(status, remaining, total):
        if time.monotonic() > deadline:
            raise TimeoutError(
                "SQLiteバックアップ時間超過"
            )

    try:
        src = sqlite3.connect(
            source.as_uri() + "?mode=ro",
            uri=True,
            timeout=5,
        )

        dst = sqlite3.connect(temporary)

        src.backup(
            dst,
            pages=128,
            progress=progress,
            sleep=0.1,
        )

        result = dst.execute(
            "PRAGMA integrity_check"
        ).fetchall()

        if result != [("ok",)]:
            raise RuntimeError(
                "integrity_check failed"
            )

        dst.close()
        dst = None

        src.close()
        src = None

        os.chmod(temporary, 0o600)

        with temporary.open("rb") as f:
            os.fsync(f.fileno())

        os.replace(temporary, target)

        log(
            f"OK: {source} "
            f"({target.stat().st_size:,} bytes)"
        )

    finally:
        if dst is not None:
            dst.close()

        if src is not None:
            src.close()

        temporary.unlink(missing_ok=True)


def main():
    import sys

    if sys.argv[1:] not in ([], ["--dry-run"]):
        raise SystemExit("ERROR: 不正な引数")

    dry_run = sys.argv[1:] == ["--dry-run"]
    log("===== SQLiteバックアップ開始 =====")

    success = 0
    errors = 0

    try:
        databases = sorted(set(find_databases()))
    except Exception as e:
        log(f"ERROR: DB検索失敗: {e}")
        return 1

    log(f"検出件数: {len(databases)}")

    if not databases:
        log("ERROR: SQLiteが検出されません")
        return 1

    for source in databases:
        try:
            if dry_run:
                print(f"DRY RUN: {source}")
            else:
                backup_database(source)
            success += 1
        except Exception as e:
            errors += 1
            log(f"ERROR: {source}: {e}")

    log(f"成功: {success}件")
    log(f"失敗: {errors}件")
    log("===== SQLiteバックアップ終了 =====")

    return 0 if errors == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
