#!/bin/bash
# =============================================================
# NotificationAPI の見張り
# 設置場所: telcation.com サーバー（VPS、/home/user/bin）
# cron: */5 * * * *（ログは cron で /home/user/monitor_notify_worker.log に追記）
# 注意: NotificationAPI そのものの異常を知らせるので、この見張りだけは API を通さず、
#       LINE（講師通知）へ直接送る（通知をすべて API 経由にした中の、ただ1つの例外）。
#       API は通知を受け付けた時点で 202 を返すので、worker が止まっていても送る側は気づけない。
#       それを補うための見張り。
# 判定: 次のどれか1つでも当てはまれば異常。2回連続（10分）で異常なら通知する。
#       1) notification-api.service か notification-worker.service が active でない
#       2) http://127.0.0.1:5001/health が ok を返さない
#       3) 送れずに残っている通知がある（pending・sending が10分より古い、retry が60分より古い）
#       4) 直近24時間に failed（再送をあきらめた通知）がある
#       通知に失敗したら DOWN_SILENT として記録し、次回に再送する。復旧の通知も同じ。
# 試験: MNW_STATE・MNW_DB・MNW_HEALTH_URL・MNW_SYSTEMCTL・MONITOR_LINE_ENV・MONITOR_LINE_URL で、
#       状態・見る場所・送り先を変えられる（ふだんは付けない）。
# 2026年12月13日 作成
# =============================================================
set -u

# -------- 設定 --------
TARGET_NAME="NotificationAPI（VPS）"
STATE="${MNW_STATE:-/var/tmp/monitor_notify_worker}"
STATUS_FILE="${STATE}.status"
FAIL_FILE="${STATE}.failcount"
DB="${MNW_DB:-/srv/notification-service/data/notifications.db}"
HEALTH_URL="${MNW_HEALTH_URL:-http://127.0.0.1:5001/health}"
SYSTEMCTL="${MNW_SYSTEMCTL:-systemctl}"
LINE_ENV="${MONITOR_LINE_ENV:-/home/user/.config/monitor/line.env}"
LINE_URL="${MONITOR_LINE_URL:-https://api.line.me/v2/bot/message/push}"
FAIL_THRESHOLD=2  # 何回連続で異常なら通知するか（5分間隔×2＝10分）
# ----------------------

. "$LINE_ENV" || exit 1

# LINE に直接送る。送れたら 0、送れなかったら 1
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

CURRENT_TIME=$(date '+%Y-%m-%d %H:%M:%S')
NG=()

# 1) サービス
for u in notification-api.service notification-worker.service; do
    s=$($SYSTEMCTL is-active "$u" 2>/dev/null)
    [ "$s" = "active" ] || NG+=("$u が動いていない（${s:-不明}）")
done

# 2) /health
h=$(curl -s --max-time 10 --connect-timeout 10 "$HEALTH_URL" 2>/dev/null)
case "$h" in
    *'"status":"ok"'*|*'"status": "ok"'*) ;;
    *) NG+=("/health が ok を返さない") ;;
esac

# 3) 4) 待ち行列（読み取り専用で開く）
q=$(python3 - "$DB" <<'EOF' 2>&1
import sqlite3, sys, datetime
c = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True, timeout=10)
now = datetime.datetime.now(datetime.timezone.utc)
ago = lambda **kw: (now - datetime.timedelta(**kw)).isoformat()
stuck = c.execute("SELECT COUNT(*) FROM notifications WHERE status IN ('pending','sending') AND created_at < ?", (ago(minutes=10),)).fetchone()[0]
retry = c.execute("SELECT COUNT(*) FROM notifications WHERE status='retry' AND created_at < ?", (ago(minutes=60),)).fetchone()[0]
failed = c.execute("SELECT COUNT(*) FROM notifications WHERE status='failed' AND created_at >= ?", (ago(hours=24),)).fetchone()[0]
print(stuck, retry, failed)
EOF
)
if [[ "$q" =~ ^([0-9]+)\ ([0-9]+)\ ([0-9]+)$ ]]; then
    [ "${BASH_REMATCH[1]}" -eq 0 ] || NG+=("送れずに残っている通知 ${BASH_REMATCH[1]}件（10分より古い pending・sending）")
    [ "${BASH_REMATCH[2]}" -eq 0 ] || NG+=("再送待ちのまま60分を過ぎた通知 ${BASH_REMATCH[2]}件（retry）")
    [ "${BASH_REMATCH[3]}" -eq 0 ] || NG+=("直近24時間に再送をあきらめた通知 ${BASH_REMATCH[3]}件（failed）")
else
    NG+=("待ち行列を読めない（$(printf '%s' "$q" | tail -1 | cut -c1-100)）")
fi

# 前回の状態（UP / DOWN＝通知済み / DOWN_SILENT＝通知失敗のため未通知）。初回はUP扱い
PREV_STATUS="UP"
[ -f "$STATUS_FILE" ] && PREV_STATUS=$(cat "$STATUS_FILE")

if [ ${#NG[@]} -eq 0 ]; then
    rm -f "$FAIL_FILE"
    if [ "$PREV_STATUS" = "DOWN" ]; then
        MSG="[復旧通知] NotificationAPI の見張りより
対象: ${TARGET_NAME}
ステータス: ✅ 正常（API・worker・待ち行列）
復旧時刻: ${CURRENT_TIME}
※この通知は API を通さず、LINE に直接送っています"
        if send_line "$MSG"; then
            echo "UP" > "$STATUS_FILE"
            echo "$CURRENT_TIME [RECOVER] ${TARGET_NAME} 通知済み（direct）"
        else
            echo "$CURRENT_TIME [RECOVER] ${TARGET_NAME} 通知に失敗（次回に再送）"
        fi
    elif [ "$PREV_STATUS" = "DOWN_SILENT" ]; then
        echo "UP" > "$STATUS_FILE"
        echo "$CURRENT_TIME [RECOVER] ${TARGET_NAME}（障害の通知が届いていないため、復旧も通知しない）"
    else
        echo "UP" > "$STATUS_FILE"
        echo "$CURRENT_TIME [UP] ${TARGET_NAME}"
    fi
    exit 0
fi

REASONS=$(printf '・%s\n' "${NG[@]}")
FAILS=$(( $(cat "$FAIL_FILE" 2>/dev/null || echo 0) + 1 ))
echo "$FAILS" > "$FAIL_FILE"

if [ "$FAILS" -lt "$FAIL_THRESHOLD" ]; then
    echo "$CURRENT_TIME [CHECK] ${TARGET_NAME} 異常${FAILS}回目（様子見）: ${NG[*]}"
    exit 0
fi

if [ "$PREV_STATUS" = "DOWN" ]; then
    echo "$CURRENT_TIME [DOWN] ${TARGET_NAME} 異常${FAILS}回目（通知済み）: ${NG[*]}"
    exit 0
fi

# UP または DOWN_SILENT から障害を通知する（失敗したら次回に再送）
MSG="[障害通知] NotificationAPI の見張りより
対象: ${TARGET_NAME}
ステータス: ❌ 異常（${FAILS}回連続）
${REASONS}
確認時刻: ${CURRENT_TIME}
影響: ほかの通知（監視・バックアップなど）が届かない可能性あり
※この通知は API を通さず、LINE に直接送っています"
if send_line "$MSG"; then
    echo "DOWN" > "$STATUS_FILE"
    echo "$CURRENT_TIME [DOWN] ${TARGET_NAME} 異常${FAILS}回目 通知済み（direct）: ${NG[*]}"
else
    echo "DOWN_SILENT" > "$STATUS_FILE"
    echo "$CURRENT_TIME [DOWN] ${TARGET_NAME} 異常${FAILS}回目 通知に失敗（次回に再送）: ${NG[*]}"
fi
