#!/usr/bin/env python3

import argparse
import fnmatch
import os
import subprocess
import tempfile
import sys
from pathlib import Path

HOME = Path.home()

ROOTS = [
    Path("/srv/students"),
    Path("/srv/flask"),
    Path("/var/www"),
    HOME / "students_deployer",
    HOME / "apps",
]

PATTERN_FILE = HOME / "backup-config/secret-patterns.txt"
PUBLIC_KEY = HOME / "backup-config/hp-backup.pub"
DEST_DIR = HOME / "backup-work/secrets"
DEST_FILE = DEST_DIR / "secrets.tar.gz.age"


def load_patterns():
    patterns = [
        line.strip()
        for line in PATTERN_FILE.read_text().splitlines()
        if line.strip() and not line.startswith("#")
    ]

    if not patterns:
        raise RuntimeError("機密ファイル検出ルールが空です")

    return patterns


def walk_error(error):
    raise error


def discover(patterns):
    exception_file = HOME / "backup-config/secret-exceptions.txt"

    exceptions = [
        line.strip()
        for line in exception_file.read_text().splitlines()
        if line.strip() and not line.startswith("#")
    ]

    targets = set()

    for root in ROOTS:
        if not root.is_dir():
            raise RuntimeError(f"検索対象が存在しません: {root}")

        for directory, dirs, files in os.walk(
            root,
            followlinks=False,
            onerror=walk_error,
        ):
            for name in files:
                if not any(
                    fnmatch.fnmatchcase(name, pattern)
                    for pattern in patterns
                ):
                    continue

                path = Path(directory) / name

                if any(
                    fnmatch.fnmatchcase(str(path), pattern)
                    for pattern in exceptions
                ):
                    continue

                if path.is_symlink():
                    raise RuntimeError(
                        f"機密ファイルがシンボリックリンクです: {path}"
                    )

                if not path.is_file():
                    raise RuntimeError(
                        f"通常ファイルではありません: {path}"
                    )

                targets.add(path)

    return sorted(targets)


def encrypt(targets):
    DEST_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)

    if not PUBLIC_KEY.is_file():
        raise RuntimeError("公開鍵が存在しません")

    fd, temp_name = tempfile.mkstemp(
        prefix=".secrets-",
        suffix=".age",
        dir=DEST_DIR,
    )

    os.close(fd)
    temp_path = Path(temp_name)

    try:
        # ファイル一覧をNUL区切りでtarへ渡す
        file_list = b"".join(
            os.fsencode(str(path).lstrip("/")) + b"\0"
            for path in targets
        )

        # 平文アーカイブをディスクに保存しない
        with tempfile.TemporaryFile() as manifest:
            manifest.write(file_list)
            manifest.seek(0)

            with subprocess.Popen(
                [
                    "tar",
                    "-C", "/",
                    "--null",
                    "--verbatim-files-from",
                    "--no-recursion",
                    "-czf", "-",
                    "-T", "-",
                ],
                stdin=manifest,
                stdout=subprocess.PIPE,
            ) as tar_proc:

                try:
                    result = subprocess.run(
                        [
                            "age",
                            "-R", str(PUBLIC_KEY),
                            "-o", str(temp_path),
                        ],
                        stdin=tar_proc.stdout,
                        timeout=600,
                    )
                finally:
                    tar_proc.stdout.close()

                    if tar_proc.poll() is None:
                        try:
                            tar_proc.wait(timeout=10)
                        except subprocess.TimeoutExpired:
                            tar_proc.kill()
                            tar_proc.wait()

                if tar_proc.returncode != 0:
                    raise RuntimeError("tar圧縮失敗")

                if result.returncode != 0:
                    raise RuntimeError("age暗号化失敗")

        if temp_path.stat().st_size == 0:
            raise RuntimeError("暗号化ファイルが空です")

        temp_path.chmod(0o600)

        with temp_path.open("rb") as f:
            os.fsync(f.fileno())

        # 正常終了した場合だけ既存ファイルを置換
        os.replace(temp_path, DEST_FILE)

        print(f"保存先: {DEST_FILE}")
        print(f"サイズ: {DEST_FILE.stat().st_size} bytes")

    finally:
        temp_path.unlink(missing_ok=True)


def main():
    os.umask(0o077)

    parser = argparse.ArgumentParser()
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    patterns = load_patterns()
    targets = discover(patterns)

    print("===== 機密ファイルバックアップ =====")

    for path in targets:
        print(f"対象: {path}")

    print(f"検出件数: {len(targets)}")

    if not targets:
        raise RuntimeError("機密ファイルが検出されませんでした")

    if args.dry_run:
        print("DRY RUN: 暗号化処理は実行していません")
        return

    encrypt(targets)

    print("===== 正常終了 =====")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"ERROR: {error}", file=sys.stderr)
        sys.exit(1)
