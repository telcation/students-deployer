#!/bin/bash
# =============================================================
# 死活監視スクリプト
# 設置場所: telcation.com サーバー（VPS、/home/user/bin）
# 監視対象: telcation.f5.si（インターネットから HP を見る）
# cron: */5 * * * *（ログは cron で /home/user/monitor_f5si.log に追記）
# 判定: HTTP 200〜399 なら正常。2回連続（10分）で正常でなければ障害として通知する。
#       通知に失敗したら DOWN_SILENT として記録し、次回に再送する。復旧の通知も同じ。
# 送り方: NotificationAPI（同じ VPS の 127.0.0.1:5001）経由。API に届かないときだけ LINE に直接送る
#       （/usr/local/lib/notify/notify.sh）。
# 試験: MONITOR_F5SI_URL・MONITOR_F5SI_STATE・MONITOR_LINE_ENV・MONITOR_LINE_URL（直接送る先）・
#       NOTIFY_TEST_API_URL（API の場所）で、対象・状態・送り先を変えられる（ふだんは付けない）。
# 12月11日: ほかの監視（2回連続・再送）にそろえて書き直した。
# 12月13日: 通知を NotificationAPI 経由にした。ログの「通知済み」に、送った道（api・direct）を付けた。
# =============================================================

# -------- 設定 --------
TARGET_URL="${MONITOR_F5SI_URL:-https://telcation.f5.si}"
TARGET_NAME="telcation.f5.si"
STATE="${MONITOR_F5SI_STATE:-/var/tmp/monitor_telcation_f5si}"
STATUS_FILE="${STATE}.status"
FAIL_FILE="${STATE}.failcount"
LINE_ENV="${MONITOR_LINE_ENV:-/home/user/.config/monitor/line.env}"
LINE_URL="${MONITOR_LINE_URL:-https://api.line.me/v2/bot/message/push}"
TIMEOUT=10        # タイムアウト秒数
HTTP_OK_MIN=200   # 正常とみなすHTTPステータスコード（最小）
HTTP_OK_MAX=399   # 正常とみなすHTTPステータスコード（最大）
FAIL_THRESHOLD=2  # 何回連続で失敗したら障害とみなすか（5分間隔×2＝10分）
# ----------------------

. "$LINE_ENV" || exit 1
. /usr/local/lib/notify/notify.sh || exit 1

# 送れたら 0、送れなかったら 1
# NotificationAPI 経由で送る（API に届かなければ LINE に直接。/usr/local/lib/notify/notify.sh）
send_line() {
    NOTIFY_LINE_URL="$LINE_URL" notify_send "$1"
}

# HTTPステータスコードを取得
HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" \
    --max-time "${TIMEOUT}" \
    --connect-timeout "${TIMEOUT}" \
    "${TARGET_URL}" 2>/dev/null)

CURRENT_TIME=$(date '+%Y-%m-%d %H:%M:%S')

# 前回の状態（UP / DOWN＝通知済み / DOWN_SILENT＝通知失敗のため未通知）。初回はUP扱い
PREV_STATUS="UP"
if [ -f "${STATUS_FILE}" ]; then
    PREV_STATUS=$(cat "${STATUS_FILE}")
fi

# 正常判定
if [ -n "${HTTP_STATUS}" ] && \
   [ "${HTTP_STATUS}" -ge "${HTTP_OK_MIN}" ] 2>/dev/null && \
   [ "${HTTP_STATUS}" -le "${HTTP_OK_MAX}" ] 2>/dev/null; then
    rm -f "${FAIL_FILE}"
    if [ "${PREV_STATUS}" = "DOWN" ]; then
        MSG="[復旧通知] telcation.com 監視より
対象サーバー: ${TARGET_NAME}
ステータス: ✅ UP（正常応答）
HTTPコード: ${HTTP_STATUS}
復旧時刻: ${CURRENT_TIME}"
        if send_line "${MSG}"; then
            echo "UP" > "${STATUS_FILE}"
            echo "${CURRENT_TIME} [RECOVER] ${TARGET_NAME} HTTP:${HTTP_STATUS} 通知済み（${NOTIFY_PATH}）"
        else
            echo "${CURRENT_TIME} [RECOVER] ${TARGET_NAME} HTTP:${HTTP_STATUS} 通知に失敗（次回に再送）"
        fi
    elif [ "${PREV_STATUS}" = "DOWN_SILENT" ]; then
        echo "UP" > "${STATUS_FILE}"
        echo "${CURRENT_TIME} [RECOVER] ${TARGET_NAME} HTTP:${HTTP_STATUS}（障害の通知が届いていないため、復旧も通知しない）"
    else
        echo "UP" > "${STATUS_FILE}"
        echo "${CURRENT_TIME} [UP] ${TARGET_NAME} HTTP:${HTTP_STATUS}"
    fi
    exit 0
fi

# 正常でない
FAILS=$(( $(cat "${FAIL_FILE}" 2>/dev/null || echo 0) + 1 ))
echo "${FAILS}" > "${FAIL_FILE}"

if [ "${FAILS}" -lt "${FAIL_THRESHOLD}" ]; then
    echo "${CURRENT_TIME} [CHECK] ${TARGET_NAME} HTTP:${HTTP_STATUS:-N/A} 失敗${FAILS}回目（様子見）"
    exit 0
fi

if [ "${PREV_STATUS}" = "DOWN" ]; then
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} HTTP:${HTTP_STATUS:-N/A} 失敗${FAILS}回目（通知済み）"
    exit 0
fi

# UP または DOWN_SILENT から障害を通知する（失敗したら次回に再送）
MSG="[障害通知] telcation.com 監視より
対象サーバー: ${TARGET_NAME}
ステータス: ❌ DOWN（${FAILS}回連続で応答なし）
HTTPコード: ${HTTP_STATUS:-タイムアウト}
検知時刻: ${CURRENT_TIME}"
if send_line "${MSG}"; then
    echo "DOWN" > "${STATUS_FILE}"
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} HTTP:${HTTP_STATUS:-N/A} 失敗${FAILS}回目 通知済み（${NOTIFY_PATH}）"
else
    echo "DOWN_SILENT" > "${STATUS_FILE}"
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} HTTP:${HTTP_STATUS:-N/A} 失敗${FAILS}回目 通知に失敗（次回に再送）"
fi
