#!/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# =============================================================
# 死活監視スクリプト
# 設置場所: telcation.f5.si サーバー（HP）/home/appuser/monitor_dell.sh（700）
# 監視対象: backup-server-new（Mac mini、192.168.3.201）の SSH ポート
# 通知: NotificationAPI 経由（backup_notify.py）。LINE を直接は呼ばない。
# 判定: 2回連続（10分）で応答なし → 障害。ルーターの再起動などの短い断は通知しない。
#       通知に失敗したら DOWN_SILENT として記録し、次回に再送する。
# 試験: MONITOR_DELL_HOST と MONITOR_DELL_STATE で、対象と状態ファイルの場所を変えられる。
# =============================================================

# -------- 設定 --------
TARGET_HOST="${MONITOR_DELL_HOST:-192.168.3.201}"
TARGET_PORT=22
TARGET_NAME="backup-server-new（Mac mini、${TARGET_HOST}）"
NOTIFY=/home/appuser/backup-scripts/backup_notify.py
STATE="${MONITOR_DELL_STATE:-/var/tmp/monitor_dell}"
STATUS_FILE="${STATE}.status"
FAIL_FILE="${STATE}.failcount"
TIMEOUT=5         # 接続のタイムアウト秒数
FAIL_THRESHOLD=2  # 何回連続で失敗したら障害とみなすか（5分間隔×2＝10分）
# ----------------------

notify() {
    python3 "${NOTIFY}" --subject "$1" --message "$2" > /dev/null 2>&1
}

CURRENT_TIME=$(date '+%Y-%m-%d %H:%M:%S')

# 前回の状態（UP / DOWN＝通知済み / DOWN_SILENT＝通知失敗のため未通知）。初回はUP扱い
PREV_STATUS="UP"
if [ -f "${STATUS_FILE}" ]; then
    PREV_STATUS=$(cat "${STATUS_FILE}")
fi

if timeout "${TIMEOUT}" bash -c "</dev/tcp/${TARGET_HOST}/${TARGET_PORT}" 2>/dev/null; then
    rm -f "${FAIL_FILE}"
    if [ "${PREV_STATUS}" = "DOWN" ]; then
        if notify "[復旧通知] telcation.f5.si 監視より" "対象サーバー: ${TARGET_NAME}
ステータス: ✅ UP（SSH ${TARGET_PORT} に応答）
復旧時刻: ${CURRENT_TIME}"; then
            echo "${CURRENT_TIME} [RECOVER] ${TARGET_NAME} 通知済み"
        else
            echo "${CURRENT_TIME} [RECOVER] ${TARGET_NAME} 復旧通知に失敗"
        fi
    elif [ "${PREV_STATUS}" = "DOWN_SILENT" ]; then
        echo "${CURRENT_TIME} [RECOVER] ${TARGET_NAME}（障害通知が届かないまま復旧したため通知なし）"
    else
        echo "${CURRENT_TIME} [UP] ${TARGET_NAME}"
    fi
    echo "UP" > "${STATUS_FILE}"
    exit 0
fi

# ---- 応答なし ----
FAILS=$(( $(cat "${FAIL_FILE}" 2>/dev/null || echo 0) + 1 ))
echo "${FAILS}" > "${FAIL_FILE}"

if [ "${FAILS}" -lt "${FAIL_THRESHOLD}" ]; then
    echo "${CURRENT_TIME} [CHECK] ${TARGET_NAME} 失敗${FAILS}回目（様子見）"
    exit 0
fi

if [ "${PREV_STATUS}" = "DOWN" ]; then
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} 継続（通知済み）"
    exit 0
fi

# UP または DOWN_SILENT から障害を通知する（失敗したら次回に再送）
if notify "[障害通知] telcation.f5.si 監視より" "対象サーバー: ${TARGET_NAME}
ステータス: ❌ DOWN（SSH ${TARGET_PORT} に${FAILS}回連続で応答なし）
確認時刻: ${CURRENT_TIME}
影響: 日次・週次バックアップの受け取り、Google Driveへの保存、DDNS更新、リマインダー、HPの監視"; then
    echo "DOWN" > "${STATUS_FILE}"
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} 通知済み"
else
    echo "DOWN_SILENT" > "${STATUS_FILE}"
    echo "${CURRENT_TIME} [DOWN] ${TARGET_NAME} 通知に失敗（次回に再送）"
fi
