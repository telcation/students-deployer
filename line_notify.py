# line_notify.py (extracted from students_redeploy.py; no behavior change)
from __future__ import annotations

import json
import urllib.request
import urllib.error

import config  # type: ignore

# LINE notify (optional)
# 通知は NotificationAPI（VPS の notification-api）経由で送る。
# API に届かない（202 以外・つながらない）ときだけ、LINE に直接送る（予備の道）。
# 2026年12月13日: NotificationAPI 経由に変更
LINE_NOTIFY_ENABLED = bool(getattr(config, "LINE_NOTIFY_ENABLED", False))
NOTIFICATION_BASE_URL = str(getattr(config, "NOTIFICATION_BASE_URL", "https://telcation.com/notification")).strip().rstrip("/")
NOTIFICATION_API_KEY = str(getattr(config, "NOTIFICATION_API_KEY", "")).strip()
NOTIFY_LINE_TARGETS = str(getattr(config, "NOTIFY_LINE_TARGETS", "group")).strip()
# 予備の道（API 不通のときだけ使う）
LINE_CHANNEL_ACCESS_TOKEN = str(getattr(config, "LINE_CHANNEL_ACCESS_TOKEN", "")).strip()
# 送信先（ユーザーID/グループID/ルームID）をカンマ区切りで複数指定可
LINE_NOTIFY_TO = str(getattr(config, "LINE_NOTIFY_TO", "")).strip()
LINE_NOTIFY_PREFIX = str(getattr(config, "LINE_NOTIFY_PREFIX", "【申請通知】")).strip()
FALLBACK_PREFIX = "（API 不通のため直接送信）"


def _api_notify(text: str) -> bool:
    """NotificationAPI に送る。202 で受け付けられたら True。"""
    if not NOTIFICATION_API_KEY:
        print("[NOTIFY] NOTIFICATION_API_KEY is not set", flush=True)
        return False
    payload = {"message": text, "line": True, "email": False}
    targets = [t.strip() for t in NOTIFY_LINE_TARGETS.split(",") if t.strip()]
    if targets:
        payload["line_targets"] = targets
    req = urllib.request.Request(
        f"{NOTIFICATION_BASE_URL}/api/notify",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-API-Key": NOTIFICATION_API_KEY},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            if resp.status == 202:
                return True
            print(f"[NOTIFY] API status={resp.status}", flush=True)
    except urllib.error.HTTPError as e:
        print(f"[NOTIFY] API HTTPError {e.code}: {e.reason}", flush=True)
    except Exception as e:
        print(f"[NOTIFY] API exception: {e}", flush=True)
    return False


def _line_push_direct(text: str) -> None:
    """予備の道：LINE Messaging API に直接 push。失敗しても例外は飲み込む。"""
    if not LINE_CHANNEL_ACCESS_TOKEN or not LINE_NOTIFY_TO:
        print("[LINE] fallback not configured", flush=True)
        return

    tos = [t.strip() for t in LINE_NOTIFY_TO.split(",") if t.strip()]
    url = "https://api.line.me/v2/bot/message/push"
    headers = {
        "Content-Type": "application/json",
        "Authorization": f"Bearer {LINE_CHANNEL_ACCESS_TOKEN}",
    }

    for to in tos:
        body = {
            "to": to,
            "messages": [{"type": "text", "text": FALLBACK_PREFIX + text}],
        }
        data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(url, data=data, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                if getattr(resp, "status", 200) >= 300:
                    print(f"[LINE] push failed status={resp.status}", flush=True)
        except urllib.error.HTTPError as e:
            print(f"[LINE] HTTPError {e.code}: {e.reason}", flush=True)
        except Exception as e:
            print(f"[LINE] push exception: {e}", flush=True)


def _line_push(text: str) -> None:
    """通知を送る（NotificationAPI → だめなら LINE に直接）。失敗しても例外は飲み込む（申請処理を止めない）。"""
    if not LINE_NOTIFY_ENABLED:
        return
    try:
        if _api_notify(text):
            return
        _line_push_direct(text)
    except Exception as e:
        print(f"[NOTIFY] exception: {e}", flush=True)



def _notify_new_request(student_id: str, term: str, app_name: str, kind: str, app_desc: str | None,
                        python_version: str | None, java_release: str | None) -> None:
    desc = (app_desc or "").strip()
    lines = [
        f"{LINE_NOTIFY_PREFIX} 新規申請",
        f"受講者ID: {student_id}（{term}）",
        f"種別: {kind}",
        f"アプリ名: {app_name}",
    ]
    if python_version:
        lines.append(f"Python: {python_version}")
    if java_release:
        lines.append(f"Java: {java_release}")
    if desc:
        lines.append(f"概要: {desc}")
    _line_push("\n".join(lines))


def _notify_extra_file_upload(student_id: str, term: str, app_name: str, kind: str,
                               filename: str, size_bytes: int) -> None:
    """
    通常のデプロイ（zip）チェックを通さない「個別ファイル配置」機能が使われた際の通知。
    .env 等の秘密情報が絡みやすい操作のため、granularなON/OFF設定（on_new/on_publish等）とは
    独立に、LINE通知が有効なら常に講師へ知らせる（見落とし防止・監査目的）。
    """
    lines = [
        f"{LINE_NOTIFY_PREFIX} 個別ファイル配置",
        f"受講者ID: {student_id}（{term}）",
        f"種別: {kind}",
        f"アプリ名: {app_name}",
        f"ファイル名: {filename}（{size_bytes}bytes）",
        "※ 通常のデプロイチェックは通していません。",
    ]
    _line_push("\n".join(lines))


def _notify_first_deploy_result(student_id: str, term: str, app_name: str, kind: str,
                                ok: bool, *,
                                app_desc: str = "",
                                python_version: str = "",
                                java_release: str = "",
                                public_url: str | None = None,
                                error: str | None = None) -> None:
    lines = [
        f"{LINE_NOTIFY_PREFIX} ",
        f"受講者ID: {student_id}（{term}）",
        f"種別: {kind}",
        f"アプリ名: {app_name}",
    ]
    if app_desc:
        one = app_desc.replace("\n", " ").strip()
        lines.append(f"概要: {one[:120]}")
    if kind == "flask" and python_version:
        lines.append(f"Python: {python_version}")
    if kind == "spring" and java_release:
        lines.append(f"Java: {java_release}")
    if public_url:
        lines.append(f"URL: {public_url}")
    if error:
        one = (error.replace("\n", " ").strip())[:200]
        lines.append(f"理由: {one}")

    _line_push("\n".join(lines))

