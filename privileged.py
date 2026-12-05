# privileged.py
# root の権限が必要な操作は、すべて /usr/local/sbin/sd-helper を通す（段階C）。
# sd-helper が名前・パス・中身を確かめてから実行する。appuser に許すのは sd-helper だけ。
from __future__ import annotations

import subprocess
from pathlib import Path

HELPER = "/usr/local/sbin/sd-helper"


def _helper(*args: str, input_text: str | None = None, check: bool = False,
            capture: bool = True) -> subprocess.CompletedProcess:
    cmd = ["sudo", "-n", HELPER, *args]
    print("[privileged]", " ".join(args[:2]), *(args[2:3] if len(args) > 2 else []))
    r = subprocess.run(cmd, input=input_text, text=True, capture_output=capture)
    if check and r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or "").strip() or f"sd-helper {' '.join(args)} failed")
    return r


def unit_purge(service_name: str) -> subprocess.CompletedProcess:
    """止める・自動起動を外す・ユニットと drop-in を消す（存在しなくても成功扱い）"""
    return _helper("unit-purge", service_name)


def unit_install(service_name: str, unit_text: str) -> subprocess.CompletedProcess:
    """ユニットを設置して daemon-reload する（中身は sd-helper が確かめる）"""
    return _helper("unit-install", service_name, input_text=unit_text, check=True)


def unit(action: str, service_name: str, *, check: bool = False) -> subprocess.CompletedProcess:
    """action = start stop restart enable disable is-active status reset-failed"""
    return _helper("unit", action, service_name, check=check)


def daemon_reload() -> subprocess.CompletedProcess:
    return _helper("daemon-reload")


def nginx_write(conf_name: str, content: str) -> subprocess.CompletedProcess:
    """/etc/nginx/students.d/<conf_name> を書く（中身は sd-helper が許可リストで確かめる）"""
    return _helper("nginx-write", conf_name, input_text=content)


def nginx_remove(conf_name: str) -> subprocess.CompletedProcess:
    return _helper("nginx-remove", Path(conf_name).name)


def nginx_test() -> subprocess.CompletedProcess:
    return _helper("nginx-test")


def nginx_reload() -> subprocess.CompletedProcess:
    """nginx -t に通ったときだけ reload"""
    return _helper("nginx-reload")


def fix_logs(log_dir: str | Path) -> subprocess.CompletedProcess:
    return _helper("fix-logs", str(log_dir))


def rm_app_dir(app_dir: str | Path) -> subprocess.CompletedProcess:
    return _helper("rm-app-dir", str(app_dir).rstrip("/"))
