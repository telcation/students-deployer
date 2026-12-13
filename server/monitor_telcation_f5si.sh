#!/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# =============================================================
# 死活監視スクリプト
# 設置場所: telcation.f5.si サーバー
# 監視対象: telcation.com
# 送り方: NotificationAPI 経由。API に届かないときだけ LINE に直接送る（/usr/local/lib/notify/notify.sh）。
#       監視対象の VPS は NotificationAPI 自身が動くサーバーなので、VPS の障害の通知は、
#       ふつう予備の道（頭に「（API 不通のため直接送信）」）で届く。復旧の通知は API 経由で届く。
# 判定: 2回連続（10分）で応答なし → 障害。
#       そのとき外部（LINE API）に届けばVPS障害として通知、
#       届かなければ自宅回線の断としてログのみ。回線回復後も障害なら通知。
#       通知に失敗したら DOWN_SILENT として記録し、次回に再送する。復旧の通知も同じ。
# 試験: NOTIFY_TEST_API_URL・NOTIFY_LINE_URL で、送り先を変えられる（ふだんは付けない）。
# 12月13日: 通知を NotificationAPI 経由にした。送れたかを確かめ、失敗したら次回に再送するようにした
#           （それまでは送信の成否を見ず、トークンがコマンドの引数に出ていた）。
# =============================================================

# -------- 設定 --------
TARGET_URL="https://telcation.com"
TARGET_NAME="telcation.com"
. /home/appuser/.config/monitor/line.env || exit 1
. /usr/local/lib/notify/notify.sh || exit 1
STATUS_FILE="/var/tmp/monitor_telcation_com.status"
FAIL_FILE="/var/tmp/monitor_telcation_com.failcount"
TIMEOUT=10        # タイムアウト秒数
HTTP_OK_MIN=200   # 正常とみなすHTTPステータスコード（最小）
HTTP_OK_MAX=399   # 正常とみなすHTTPステータスコード（最大）
FAIL_THRESHOLD=2  # 何回連続で失敗したら障害とみなすか（5分間隔×2＝10分）
# ----------------------

# 送れたら 0、送れなかったら 1
send_line() {
    notify_send "$1"
}

# 自宅回線が外に出られるか（LINE APIのサーバーに届くか）
internet_ok() {
    local code
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 8 --connect-timeout 8 https://api.line.me/ 2>/dev/null)
    [ -n "${code}" ] && [ "${code}" != "000" ]
}

# HTTPステータスコードを取得
HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" \
    --max-time "${TIMEOUT}" \
    --connect-timeout "${TIMEOUT}" \
    "${TARGET_URL}" 2>/dev/null)

CURRENT_TIME=$(date '+%Y-%m-%d %H:%M:%S')

# 前回の状態（UP / DOWN＝通知済み / DOWN_SILENT＝回線断か通知失敗のため未通知）。初回はUP扱い
PREV_STATUS="UP"
if [ -f "${STATUS_FILE}" ]; then
    PREV_STATUS=$(cat "${STATUS_FILE}")
fi

# 応答の判定
if [ -n "${HTTP_STATUS}" ] && \
   [ "${HTTP_STATUS}" -ge "${HTTP_OK_MIN}" ] 2>/dev/null && \
   [ "${HTTP_STATUS}" -le "${HTTP_OK_MAX}" ] 2>/dev/null; then
    RESPONDED=1
else
    RESPONDED=0
fi

if [ "${RESPONDED}" = 1 ]; then
    rm -f "${FAIL_FILE}"

    if [ "${PREV_STATUS}" = "DOWN" ]; then
        MSG="
[復旧通知] telcation.f5.si 監視より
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

# ---- 応答なし ----
FAILS=$(( $(cat "${FAIL_FILE}" 2>/dev/null || echo 0) + 1 ))
echo "${FAILS}" > "${FAIL_FILE}"

if [ "${FAILS}" -lt "${FAIL_THRESHOLD}" ]; then
    echo "${CURRENT_TIME} [CHECK] ${TARGET_NAME} HTTP:${HTTP_STATUS:-N/A} 失敗${FAILS}回目（様子見）"
    exit 0
fi

if [ "${PREV_STATUS}" = "DOWN" ]; then
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} HTTP:${HTTP_STATUS:-N/A} 継続（通知済み）"
    exit 0
fi

# UP または DOWN_SILENT から障害を通知するか判断する
if internet_ok; then
    MSG="
[障害通知] telcation.f5.si 監視より
対象サーバー: ${TARGET_NAME}
ステータス: ❌ DOWN（${FAILS}回連続で応答なし）
HTTPコード: ${HTTP_STATUS:-N/A}
確認時刻: ${CURRENT_TIME}
※自宅回線は正常。VPS側の障害の可能性
※NotificationAPI（LINE・Gmail中継）も停止している可能性あり"
    if send_line "${MSG}"; then
        echo "DOWN" > "${STATUS_FILE}"
        echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} HTTP:${HTTP_STATUS:-N/A} 通知済み（${NOTIFY_PATH}）"
    else
        echo "DOWN_SILENT" > "${STATUS_FILE}"
        echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} HTTP:${HTTP_STATUS:-N/A} 通知に失敗（次回に再送）"
    fi
else
    echo "DOWN_SILENT" > "${STATUS_FILE}"
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} HTTP:${HTTP_STATUS:-N/A} 自宅回線断のため通知なし"
fi
