#!/bin/bash
# monitor_main_server.sh（Dell で実行）
# LAN から telcation.f5.si（HP、192.168.3.200）の死活を確かめ、LINE（講師通知）へ直接送る。
# cron: */5 * * * *（ログは自分で /var/log/monitor_main_server.log に書く）
# 判定: HTTP 200 なら正常。2回連続（10分）で正常でなければ障害として通知する。
#       通知に失敗したら DOWN_SILENT として記録し、次回に再送する。復旧の通知も同じ。
# 試験: MONITOR_MAIN_URL・MONITOR_MAIN_RESOLVE・MONITOR_MAIN_STATE・MONITOR_MAIN_LOG・
#       MONITOR_LINE_ENV・MONITOR_LINE_URL で、対象・状態・ログ・送り先を変えられる（ふだんは付けない）。
# 12月11日: ほかの監視（2回連続・再送）にそろえて書き直した。状態ファイルは /tmp から /var/tmp へ移した。

TARGET_URL="${MONITOR_MAIN_URL:-https://telcation.f5.si}"
TARGET_NAME="telcation.f5.si"
RESOLVE="${MONITOR_MAIN_RESOLVE-telcation.f5.si:443:192.168.3.200}"
STATE="${MONITOR_MAIN_STATE:-/var/tmp/monitor_main_server}"
STATUS_FILE="${STATE}.status"
FAIL_FILE="${STATE}.failcount"
OLD_STATUS_FILE="/tmp/monitor_main_server_status"   # 12月11日より前の置き場所（引き継ぐだけ）
LOG_FILE="${MONITOR_MAIN_LOG:-/var/log/monitor_main_server.log}"
LINE_ENV="${MONITOR_LINE_ENV:-/home/ksk/.config/monitor/line.env}"
LINE_URL="${MONITOR_LINE_URL:-https://api.line.me/v2/bot/message/push}"
FAIL_THRESHOLD=2  # 何回連続で失敗したら障害とみなすか（5分間隔×2＝10分）

. "$LINE_ENV" || exit 1

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG_FILE"
}

# 送れたら 0、送れなかったら 1
send_line() {
    local body code
    body=$(MSG="$1" TO="$LINE_GROUP_ID" python3 -c 'import json,os; print(json.dumps({"to":os.environ["TO"],"messages":[{"type":"text","text":os.environ["MSG"]}]}, ensure_ascii=False))') || return 1
    code=$(printf '%s' "$body" | curl -s -o /dev/null -w '%{http_code}' --max-time 10 --connect-timeout 10 \
        -X POST "$LINE_URL" \
        -H 'Content-Type: application/json' \
        -H @<(printf 'Authorization: Bearer %s\n' "$LINE_TOKEN") \
        --data-binary @-)
    [ "$code" = "200" ]
}

# 前回の状態（UP / DOWN＝通知済み / DOWN_SILENT＝通知失敗のため未通知）。初回はUP扱い
if [ -f "$STATUS_FILE" ]; then
    PREV_STATUS=$(cat "$STATUS_FILE")
elif [ -f "$OLD_STATUS_FILE" ]; then
    PREV_STATUS=$(cat "$OLD_STATUS_FILE")
else
    PREV_STATUS="UP"
fi

# 死活確認
if [ -n "$RESOLVE" ]; then
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --resolve "$RESOLVE" --max-time 10 --connect-timeout 10 "$TARGET_URL")
else
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 --connect-timeout 10 "$TARGET_URL")
fi

if [ "$HTTP_CODE" = "200" ]; then
    rm -f "$FAIL_FILE"
    if [ "$PREV_STATUS" = "DOWN" ]; then
        MSG="【復旧】telcation.f5.si が復旧しました。
ポート転送を 192.168.3.200 に戻してください。"
        if send_line "$MSG"; then
            echo "UP" > "$STATUS_FILE"
            log "[RECOVER] ${TARGET_NAME} HTTP=${HTTP_CODE} 通知済み"
        else
            log "[RECOVER] ${TARGET_NAME} HTTP=${HTTP_CODE} 通知に失敗（次回に再送）"
        fi
    elif [ "$PREV_STATUS" = "DOWN_SILENT" ]; then
        echo "UP" > "$STATUS_FILE"
        log "[RECOVER] ${TARGET_NAME} HTTP=${HTTP_CODE}（障害の通知が届いていないため、復旧も通知しない）"
    else
        echo "UP" > "$STATUS_FILE"
        log "[UP] ${TARGET_NAME} HTTP=${HTTP_CODE}"
    fi
    exit 0
fi

# 正常でない
FAILS=$(( $(cat "$FAIL_FILE" 2>/dev/null || echo 0) + 1 ))
echo "$FAILS" > "$FAIL_FILE"

if [ "$FAILS" -lt "$FAIL_THRESHOLD" ]; then
    log "[CHECK] ${TARGET_NAME} HTTP=${HTTP_CODE} 失敗${FAILS}回目（様子見）"
    exit 0
fi

if [ "$PREV_STATUS" = "DOWN" ]; then
    log "[DOWN] ${TARGET_NAME} HTTP=${HTTP_CODE} 失敗${FAILS}回目（通知済み）"
    exit 0
fi

# UP または DOWN_SILENT から障害を通知する（失敗したら次回に再送）
MSG="【警告】telcation.f5.si がダウンしました（HTTP: ${HTTP_CODE}、${FAILS}回連続）
手動でポート転送を 192.168.3.201 に切り替えてください。"
if send_line "$MSG"; then
    echo "DOWN" > "$STATUS_FILE"
    log "[DOWN] ${TARGET_NAME} HTTP=${HTTP_CODE} 失敗${FAILS}回目 通知済み"
else
    echo "DOWN_SILENT" > "$STATUS_FILE"
    log "[DOWN] ${TARGET_NAME} HTTP=${HTTP_CODE} 失敗${FAILS}回目 通知に失敗（次回に再送）"
fi
