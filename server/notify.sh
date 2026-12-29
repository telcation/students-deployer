# notify.sh — 通知の共通の送り方（bash から source して使う）
# 置き場所: /usr/local/lib/notify/notify.sh（root:root 644）。本番サーバー・バックアップサーバー・VPS で同じものを置く。
# リポジトリ: students-deployer の server/notify.sh
#
# 使い方:
#   . ~/.config/monitor/line.env          # 設定（下記）
#   . /usr/local/lib/notify/notify.sh
#   if notify_send "本文"; then echo "送れた（$NOTIFY_PATH）"; fi
#
# 動き: まず NotificationAPI（VPS）に送る。202（受け付けた）なら成功。
#       202 でなければ（API が止まっている・つながらない・キーが違う など）、本文の頭に
#       「（API 不通のため直接送信）」を付けて、LINE に直接送る（予備の道）。200 なら成功。
#       送れたら 0、どちらでも送れなければ 1 を返す（呼ぶ側は、1 なら次回に再送する）。
#       NOTIFY_PATH に api・direct・none、NOTIFY_API_CODE に API の応答の番号（000＝つながらない）が入る。
#
# 設定（line.env に書く）:
#   NOTIFY_API_URL       https://telcation.com/notification（VPS では http://127.0.0.1:5001）
#   NOTIFY_API_KEY       機械ごとのキー（hp-monitor・dell-monitor・vps-monitor）
#   NOTIFY_LINE_TARGETS  group（カンマ区切り。空なら API の既定の送り先）
#   LINE_TOKEN・LINE_GROUP_ID  予備の道（API に届かないときだけ使う）
#
# 試験: NOTIFY_TEST_API_URL で API の場所を、NOTIFY_LINE_URL で直接送る先を変えられる（ふだんは付けない）。
# キーとトークンは、コマンドの引数に出さない（-H @<(...) で渡すので、ps に出ない）。
# 2026年12月13日 作成（通知をすべて NotificationAPI 経由にするため）

NOTIFY_FALLBACK_PREFIX="（API 不通のため直接送信）"

notify_send() {
    local msg="$1" body code api_url
    NOTIFY_PATH=none
    NOTIFY_API_CODE=""
    api_url="${NOTIFY_TEST_API_URL:-${NOTIFY_API_URL:-}}"

    # 1. NotificationAPI
    if [ -n "$api_url" ] && [ -n "${NOTIFY_API_KEY:-}" ]; then
        body=$(MSG="$msg" TG="${NOTIFY_LINE_TARGETS:-}" python3 -c '
import json, os
p = {"message": os.environ["MSG"], "line": True, "email": False}
t = [x.strip() for x in os.environ["TG"].split(",") if x.strip()]
if t:
    p["line_targets"] = t
print(json.dumps(p, ensure_ascii=False))') || body=""
        if [ -n "$body" ]; then
            code=$(printf '%s' "$body" | curl -s -o /dev/null -w '%{http_code}' --max-time 10 --connect-timeout 10 \
                -X POST "${api_url%/}/api/notify" \
                -H 'Content-Type: application/json' \
                -H @<(printf 'X-API-Key: %s\n' "$NOTIFY_API_KEY") \
                --data-binary @-)
            NOTIFY_API_CODE="$code"
            if [ "$code" = "202" ]; then
                NOTIFY_PATH=api
                return 0
            fi
        fi
    fi

    # 2. 予備の道（LINE に直接）
    if [ -z "${LINE_TOKEN:-}" ] || [ -z "${LINE_GROUP_ID:-}" ]; then
        return 1
    fi
    body=$(MSG="${NOTIFY_FALLBACK_PREFIX}${msg}" TO="$LINE_GROUP_ID" python3 -c 'import json,os; print(json.dumps({"to":os.environ["TO"],"messages":[{"type":"text","text":os.environ["MSG"]}]}, ensure_ascii=False))') || return 1
    code=$(printf '%s' "$body" | curl -s -o /dev/null -w '%{http_code}' --max-time 10 --connect-timeout 10 \
        -X POST "${NOTIFY_LINE_URL:-https://api.line.me/v2/bot/message/push}" \
        -H 'Content-Type: application/json' \
        -H @<(printf 'Authorization: Bearer %s\n' "$LINE_TOKEN") \
        --data-binary @-)
    if [ "$code" = "200" ]; then
        NOTIFY_PATH=direct
        return 0
    fi
    return 1
}
