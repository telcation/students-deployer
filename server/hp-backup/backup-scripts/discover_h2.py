#!/usr/bin/env python3

import os
import sys
import json
import subprocess
from pathlib import Path

ROOT = Path("/srv/students")

EXCLUDE_DIRS = {
    "venv",
    ".venv",
    "env",
    ".git",
    "__pycache__",
    "node_modules",
    "site-packages",
    ".cache",
}

# 標準ルールに従わない例外アプリ
EXCEPTIONS = [
    (
        "tomcat10.service",
        "/var/lib/tomcat10/data/jewelry_db.mv.db",
        "/b/2026-01/260136/Jewelry-Production-Management/",
    ),
]


def log(message):
    print(message, file=sys.stderr)


def service_property(service, name):
    return subprocess.check_output(
        [
            "systemctl",
            "show",
            service,
            "--property", name,
            "--value",
        ],
        text=True,
    ).strip()


def scan_error(error):
    raise error


def discover():
    targets = {}
    errors = []

    def register(service, db, url, app_dir=None):
        try:
            if service_property(
                service, "LoadState"
            ) != "loaded":
                raise RuntimeError(
                    "サービスが存在しません"
                )

            if app_dir is not None:
                working_dir = service_property(
                    service, "WorkingDirectory"
                )

                if working_dir != str(app_dir):
                    raise RuntimeError(
                        "WorkingDirectoryが不一致"
                    )

            if service not in targets:
                targets[service] = {
                    "service": service,
                    "url": url,
                    "databases": [],
                }

            targets[service]["databases"].append(
                str(db)
            )

        except Exception as e:
            errors.append(f"{db}: {e}")

    for current, dirs, files in os.walk(
        ROOT,
        followlinks=False,
        onerror=scan_error,
    ):
        dirs[:] = [
            d for d in dirs
            if d not in EXCLUDE_DIRS
        ]

        for name in sorted(files):
            if not name.endswith(".mv.db"):
                continue

            db = Path(current) / name

            if db.is_symlink():
                errors.append(
                    f"シンボリックリンク: {db}"
                )
                continue

            parts = db.relative_to(ROOT).parts

            if len(parts) < 4:
                errors.append(
                    f"標準外の配置: {db}"
                )
                continue

            term, student_id, app = parts[:3]

            app_dir = ROOT / term / student_id / app

            service = (
                f"spring_{term}_{student_id}_{app}.service"
            )

            url = f"/b/{term}/{student_id}/{app}/"

            register(service, db, url, app_dir)

    for service, filename, url in EXCEPTIONS:
        db = Path(filename)

        if not db.is_file():
            errors.append(
                f"例外DBが存在しません: {db}"
            )
            continue

        register(service, db, url)

    if errors:
        for error in errors:
            log(f"ERROR: {error}")

        raise RuntimeError(
            f"H2検出エラー: {len(errors)}件"
        )

    return [
        targets[key]
        for key in sorted(targets)
    ]


def main():
    try:
        targets = discover()

        count = sum(
            len(t["databases"])
            for t in targets
        )

        print(
            json.dumps(
                targets,
                ensure_ascii=False,
                indent=2,
            )
        )

        log(f"サービス数: {len(targets)}")
        log(f"DBファイル数: {count}")

        return 0

    except Exception as e:
        log(f"ERROR: {e}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
