#!/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# =============================================================
# Time Machine 用 HDD のマウント監視
# 設置場所: Mac mini（backup-server-new）/home/ksk/scripts/monitor_timemachine.sh（700）
# 実行: ksk の cron から5分おき
# 判定: 次のどれかに当てはまれば NG。2回連続（10分）で NG なら LINE（講師通知）へ通知。
#       1) /mnt/timemachine に期待した UUID の HDD がマウントされていない
#       2) マウントの元のデバイスが存在しない（USB 切断後に名前だけ残った古いマウント）
#       3) 中を読めない（I/O エラーなど）
#       通知に失敗したら DOWN_SILENT として記録し、次回に再送する。復旧の通知も同じ。
# 送り方: NotificationAPI 経由。API に届かないときだけ LINE に直接送る（/usr/local/lib/notify/notify.sh）。
# 試験: MONITOR_TM_MOUNT と MONITOR_TM_STATE で、対象と状態ファイルの場所を変えられる。
#       NOTIFY_TEST_API_URL・NOTIFY_LINE_URL で、送り先を変えられる（ふだんは付けない）。
# 12月13日: 通知を NotificationAPI 経由にした。復旧の通知に失敗したら、次回に再送するようにした。
# 復旧の手順: umount → fsck.ext4 -n（UUID 指定）→ mount → smbd 再起動（台帳05の記録を参照）
# =============================================================

# -------- 設定 --------
MOUNT="${MONITOR_TM_MOUNT:-/mnt/timemachine}"
EXPECTED_UUID="3c9e80e4-b136-4810-ad20-cb2332df26f6"
TARGET_NAME="Time Machine 用HDD（${MOUNT}）"
. /home/ksk/.config/monitor/line.env || exit 1
. /usr/local/lib/notify/notify.sh || exit 1
STATE="${MONITOR_TM_STATE:-/var/tmp/monitor_timemachine}"
STATUS_FILE="${STATE}.status"
FAIL_FILE="${STATE}.failcount"
READ_TIMEOUT=20   # 中を読むときのタイムアウト秒数
FAIL_THRESHOLD=2  # 何回連続で NG なら障害とみなすか（5分間隔×2＝10分）
# ----------------------

# 送れたら 0、送れなかったら 1
send_line() {
    notify_send "$1"
}

check_mount() {
    local info src uuid
    info=$(findmnt -n -o SOURCE,UUID --mountpoint "${MOUNT}" 2>/dev/null)
    if [ -z "${info}" ]; then
        REASON="マウントされていない"
        return 1
    fi
    read -r src uuid <<< "${info}"
    if [ "${uuid}" != "${EXPECTED_UUID}" ]; then
        REASON="UUID が違う（${uuid:-なし}、${src}）"
        return 1
    fi
    if [ ! -b "${src}" ]; then
        REASON="元のデバイス ${src} がない（USB 切断後の古いマウント）"
        return 1
    fi
    if ! timeout "${READ_TIMEOUT}" ls -A "${MOUNT}" > /dev/null 2>&1; then
        REASON="中を読めない（I/O エラーなど）"
        return 1
    fi
    return 0
}

CURRENT_TIME=$(date '+%Y-%m-%d %H:%M:%S')

# 前回の状態（UP / DOWN＝通知済み / DOWN_SILENT＝通知失敗のため未通知）。初回はUP扱い
PREV_STATUS="UP"
if [ -f "${STATUS_FILE}" ]; then
    PREV_STATUS=$(cat "${STATUS_FILE}")
fi

if check_mount; then
    rm -f "${FAIL_FILE}"
    if [ "${PREV_STATUS}" = "DOWN" ]; then
        if send_line "
[復旧通知] バックアップサーバー 監視より
対象: ${TARGET_NAME}
ステータス: ✅ 正常（マウント・UUID・読み取り）
復旧時刻: ${CURRENT_TIME}"; then
            echo "UP" > "${STATUS_FILE}"
            echo "${CURRENT_TIME} [RECOVER] ${TARGET_NAME} 通知済み（${NOTIFY_PATH}）"
        else
            echo "${CURRENT_TIME} [RECOVER] ${TARGET_NAME} 復旧通知に失敗（次回に再送）"
        fi
    elif [ "${PREV_STATUS}" = "DOWN_SILENT" ]; then
        echo "UP" > "${STATUS_FILE}"
        echo "${CURRENT_TIME} [RECOVER] ${TARGET_NAME}（障害通知が届かないまま復旧したため通知なし）"
    else
        echo "UP" > "${STATUS_FILE}"
        echo "${CURRENT_TIME} [UP] ${TARGET_NAME}"
    fi
    exit 0
fi

# ---- NG ----
FAILS=$(( $(cat "${FAIL_FILE}" 2>/dev/null || echo 0) + 1 ))
echo "${FAILS}" > "${FAIL_FILE}"

if [ "${FAILS}" -lt "${FAIL_THRESHOLD}" ]; then
    echo "${CURRENT_TIME} [CHECK] ${TARGET_NAME} ${REASON} ${FAILS}回目（様子見）"
    exit 0
fi

if [ "${PREV_STATUS}" = "DOWN" ]; then
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} ${REASON} 継続（通知済み）"
    exit 0
fi

if send_line "
[障害通知] バックアップサーバー 監視より
対象: ${TARGET_NAME}
ステータス: ❌ ${REASON}（${FAILS}回連続）
確認時刻: ${CURRENT_TIME}
影響: Mac mini の Time Machine が書き込めない
対処: umount → fsck.ext4 -n → mount → smbd 再起動（台帳05）"; then
    echo "DOWN" > "${STATUS_FILE}"
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} ${REASON} 通知済み（${NOTIFY_PATH}）"
else
    echo "DOWN_SILENT" > "${STATUS_FILE}"
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} ${REASON} 通知に失敗（次回に再送）"
fi
