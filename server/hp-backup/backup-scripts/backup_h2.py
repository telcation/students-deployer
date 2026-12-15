#!/usr/bin/env python3

import os
import sys
import signal
import time
import hashlib
import tempfile
import subprocess
from pathlib import Path
from datetime import datetime

from discover_h2 import discover

os.umask(0o077)

DEST = Path(
    os.environ.get(
        "BACKUP_DB_DIR",
        str(Path.home() / "backup-work/database_backup")
    )
) / "h2"
HOST = "telcation.f5.si"


def log(message):
    now = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{now}] {message}", flush=True)


def run(args):
    return subprocess.run(
        args,
        check=True,
        text=True,
        capture_output=True,
    ).stdout.strip()


def property_value(service, name):
    return run([
        "systemctl", "show", service,
        "-p", name, "--value",
    ])


def service_state(service):
    return property_value(service, "ActiveState")


def http_code(url):
    try:
        return run([
            "curl", "-sS",
            "--max-time", "3",
            "--resolve", f"{HOST}:443:127.0.0.1",
            "-o", "/dev/null",
            "-w", "%{http_code}",
            f"https://{HOST}{url}",
        ])
    except subprocess.CalledProcessError:
        return "000"


def wait_ready(service, url, expected):
    deadline = time.monotonic() + 120

    while time.monotonic() < deadline:
        if (
            service_state(service) == "active"
            and http_code(url) == expected
        ):
            return True

        time.sleep(1)

    return False


def check_unused(db):
    result = subprocess.run(
        ["sudo", "-n", "/usr/local/sbin/backup-helper", "fuser", str(db)],
        capture_output=True,
        text=True,
    )

    if (
        result.returncode != 1
        or result.stdout.strip()
        or result.stderr.strip()
    ):
        raise RuntimeError(
            f"DB未使用を確認できません: {db}"
        )


def copy_database(db):
    source = Path(db)
    target = DEST / source.relative_to("/")

    target.parent.mkdir(
        parents=True,
        exist_ok=True,
        mode=0o700,
    )

    check_unused(source)

    fd, name = tempfile.mkstemp(
        prefix=".backup-",
        suffix=".tmp",
        dir=target.parent,
    )

    temporary = Path(name)

    try:
        with os.fdopen(fd, "wb") as f:
            subprocess.run(
                ["sudo", "-n", "/usr/local/sbin/backup-helper", "cat-db", str(source)],
                stdout=f,
                check=True,
            )
            f.flush()
            os.fsync(f.fileno())

        source_hash = run([
            "sudo", "-n", "/usr/local/sbin/backup-helper", "sha256-db", str(source)
        ]).split()[0]

        with temporary.open("rb") as f:
            backup_hash = hashlib.file_digest(
                f, "sha256"
            ).hexdigest()

        if source_hash != backup_hash:
            raise RuntimeError(
                f"チェックサム不一致: {source}"
            )

        check_unused(source)

        os.chmod(temporary, 0o600)
        os.replace(temporary, target)

        log(
            f"DB保存成功: {source} "
            f"({target.stat().st_size:,} bytes)"
        )

    finally:
        temporary.unlink(missing_ok=True)


def backup_service(target):
    service = target["service"]
    url = target["url"]
    databases = target["databases"]

    state = service_state(service)

    log(f"===== {service} =====")
    log(f"停止前状態: {state}")

    if state == "inactive":
        for db in databases:
            copy_database(db)

        log("停止中のため起動しません")
        return

    if state != "active":
        raise RuntimeError(
            f"想定外のサービス状態: {state}"
        )

    expected = http_code(url)

    if not expected.startswith(("2", "3")):
        raise RuntimeError(
            f"停止前HTTP応答異常: {expected}"
        )

    log(f"停止前HTTP応答: {expected}")

    start = time.monotonic()

    try:
        log("サービス停止")

        run([
            "sudo", "-n", "/usr/local/sbin/backup-helper", "svc",
            "stop", service,
        ])

        if service_state(service) != "inactive":
            raise RuntimeError("正常停止できません")

        if property_value(service, "Result") != "success":
            raise RuntimeError("停止結果が異常です")

        if property_value(service, "MainPID") != "0":
            raise RuntimeError("プロセスが残っています")

        status = property_value(
            service, "ExecMainStatus"
        )

        if status in ("9", "137"):
            raise RuntimeError(
                "SIGKILLによる強制終了を検出"
            )

        for db in databases:
            copy_database(db)

    finally:
        log("サービス起動")

        run([
            "sudo", "-n", "/usr/local/sbin/backup-helper", "svc",
            "start", service,
        ])

        if not wait_ready(service, url, expected):
            raise RuntimeError(
                f"サービス復旧失敗: {service}"
            )

        elapsed = time.monotonic() - start

        log(f"復旧後HTTP応答: {expected}")
        log(f"停止から復旧まで: {elapsed:.1f}秒")


def handle_signal(signum, frame):
    raise SystemExit(128 + signum)


signal.signal(signal.SIGTERM, handle_signal)
signal.signal(signal.SIGINT, handle_signal)


def main():
    dry_run = "--dry-run" in sys.argv

    log("===== H2バックアップ開始 =====")

    try:
        targets = discover()

        if not targets:
            raise RuntimeError("H2対象がありません")

        log(f"対象サービス数: {len(targets)}")

        if not dry_run:
            run(["sudo", "-n", "/usr/local/sbin/backup-helper", "check"])

        for target in targets:
            if dry_run:
                log(f"対象: {target['service']}")
                log(
                    f"状態: "
                    f"{service_state(target['service'])}"
                )
                log(f"URL: {target['url']}")

                for db in target["databases"]:
                    log(f"DB: {db}")

            else:
                backup_service(target)

        if dry_run:
            log("===== ドライラン正常終了 =====")
        else:
            log("===== H2バックアップ正常終了 =====")

        return 0

    except Exception as e:
        log(f"ERROR: {e}")
        log("後続サービスの処理を中止します")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
