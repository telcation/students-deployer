#!/usr/bin/env python3

import os
import sys
import fnmatch
from pathlib import Path

import backup_sqlite
import backup_secrets
import discover_h2

HOME = Path.home()
CONFIG = HOME / "backup-config"
ROOTS = backup_sqlite.ROOTS


def matches(name, pattern):
    return fnmatch.fnmatchcase(name, pattern)


def scan_error(error):
    raise error


def main():
    print("===== バックアップ事前検査 =====")

    errors = []
    counts = {
        "SQLite": 0,
        "H2": 0,
        "機密ファイル": 0,
        "DB付随ファイル": 0,
        "ライブラリ例外": 0,
    }

    sqlite_files = set(backup_sqlite.find_databases())

    h2_files = {
        Path(db)
        for target in discover_h2.discover()
        for db in target["databases"]
    }

    secret_files = set(
        backup_secrets.discover(
            backup_secrets.load_patterns()
        )
    )

    includes = []
    excludes = []

    for line in (CONFIG / "rsync-filter.txt").read_text().splitlines():
        line = line.strip()

        if not line or line.startswith("#"):
            continue

        if line.startswith("+ "):
            includes.append(line[2:])
        elif line.startswith("- "):
            excludes.append(line[2:])
        else:
            raise RuntimeError(
                f"未対応のフィルタ形式: {line}"
            )

    def library_exception(path, root):
        relative = "/" + path.relative_to(root).as_posix()

        if not any(matches(relative, p) for p in includes):
            return False

        # pykakasiは確認済み辞書DBだけを許可
        if "/site-packages/pykakasi/data/" in relative:
            return path.name in {
                "halfkana3.db",
                "hepburndict3.db",
                "hepburnhira3.db",
                "itaijidict4.db",
                "kanwadict4.db",
                "kunreidict3.db",
                "kunreihira3.db",
                "passportdict3.db",
                "passporthira3.db",
            }

        return True

    def companion_database(path):
        name = path.name

        for suffix in ("-wal", "-shm", "-journal"):
            if name.endswith(suffix):
                base = path.with_name(name[:-len(suffix)])
                return base in sqlite_files

        for suffix in (
            ".lock.db",
            ".trace.db",
            ".newFile",
            ".tempFile",
        ):
            if name.endswith(suffix):
                base = path.with_name(
                    name[:-len(suffix)] + ".mv.db"
                )
                return base in h2_files

        return False

    for root in ROOTS:
        if not root.is_dir() or root.is_symlink():
            raise RuntimeError(f"検索ルート異常: {root}")

        for directory, dirs, files in os.walk(
            root,
            followlinks=False,
            onerror=scan_error,
        ):
            for name in sorted(dirs + files):
                path = Path(directory) / name

                exact = any(
                    matches(name, p)
                    for p in excludes
                )

                insensitive = any(
                    matches(name.lower(), p.lower())
                    for p in excludes
                )

                if not insensitive:
                    continue

                if not exact:
                    errors.append(
                        f"大文字・小文字による除外漏れ: {path}"
                    )
                    continue

                if path.is_symlink():
                    errors.append(
                        f"対象ファイルがリンク: {path}"
                    )
                    continue

                if not path.is_file():
                    errors.append(
                        f"対象が通常ファイルではない: {path}"
                    )
                    continue

                if library_exception(path, root):
                    counts["ライブラリ例外"] += 1

                elif path in sqlite_files:
                    counts["SQLite"] += 1

                elif path in h2_files:
                    counts["H2"] += 1

                elif path in secret_files:
                    counts["機密ファイル"] += 1

                elif companion_database(path):
                    counts["DB付随ファイル"] += 1

                else:
                    errors.append(
                        f"保存方法未定義: {path}"
                    )

    for name, count in counts.items():
        print(f"{name}: {count}件")

    print(f"H2全登録数: {len(h2_files)}件")
    print(f"検査異常: {len(errors)}件")

    if errors:
        for error in errors:
            print(f"ERROR: {error}", file=sys.stderr)

        return 1

    print("OK: バックアップ事前検査合格")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:
        print(f"ERROR: {error}", file=sys.stderr)
        sys.exit(1)
