#!/bin/bash
# backup_freshness_check.sh（バックアップサーバーで実行）
# 毎朝、今日の 02:00 のバックアップが最後まで終わったか（バックアップサーバーの両SSD と Google Drive）と、
# 05:00 のバックアップサーバー自身の設定の控え（config_backup.sh）が Google Drive に送れたかを確かめ、
# 終わっていなければ LINE（講師通知）へ1日1通だけ送る。正常なら何も送らない。
# 送り方: NotificationAPI 経由。API に届かないときだけ LINE に直接送る（/usr/local/lib/notify/notify.sh）。
# cron: 15 6,7 * * *（07:15 は、06:15 にまだ処理中だったときと、通知に失敗したときのやり直し）
# 使い方:
#   backup_freshness_check.sh            通常（cron から）
#   backup_freshness_check.sh --dry-run  判定と送る文を表示するだけ（LINE に送らず、記録も変えない）
#   backup_freshness_check.sh --test     判定を問わず【試験】付きで1通送る（記録は変えない）
# 試験用: BF_CONFIG_DIR・BF_STATE_DIR・BF_GDRIVE_LOG・BF_SENT_FILE・BF_NOW・BF_LOCK_DIR・BF_LINE_ENV・BF_LINE_URL（直接送る先）・
#         NOTIFY_TEST_API_URL（API の場所）で、見る場所・「いま」・送り先を変えられる（ふだんは付けない）。
# 12月13日: 通知を NotificationAPI 経由にした。
# 12月28日: 設定の控えの確認を足した。
set -u
MODE="${1:-}"
case "$MODE" in
  ""|--dry-run|--test) ;;
  *) echo "使い方: $0 [--dry-run|--test]" >&2; exit 2 ;;
esac

S="${BF_STATE_DIR:-/home/ksk/backup-state}"
G="${BF_GDRIVE_LOG:-/home/ksk/logs/backup_to_gdrive.log}"
C="${BF_CONFIG_DIR:-/var/lib/config-backup}"
SENT="${BF_SENT_FILE:-/var/tmp/backup_freshness.sent}"
NOW="${BF_NOW:-now}"
LOCKS="${BF_LOCK_DIR:-/home/ksk/logs}"
LINE_ENV="${BF_LINE_ENV:-/home/ksk/.config/monitor/line.env}"
LINE_URL="${BF_LINE_URL:-https://api.line.me/v2/bot/message/push}"
TODAY=$(date -d "$NOW" +%Y%m%d) || exit 2
TODAY_ISO=$(date -d "$NOW" +%F)
HOUR=$(date -d "$NOW" +%-H)
STAMP=$(date -d "$NOW" '+%F %T')
NG=()
GEN=""

# 0. まだ処理中か（バックアップや Google Drive への保存がロックを持っていれば途中）
if ! { flock -n "$LOCKS/backup_transaction.lock" true && flock -n "$LOCKS/backup_to_ssd.lock" true; }; then
  if [ "$HOUR" -lt 7 ] && [ "$MODE" = "" ]; then
    echo "$STAMP 処理中のため 07:15 に見直す"
    exit 0
  fi
  NG+=("バックアップか Google Drive への保存が、まだ終わっていない（ロックが取れない）")
fi

# 1・2. バックアップサーバーの世代（今日の 02:00 の分か、両SSD への複製が終わったか）
for f in incoming replicating; do
  if [ -e "$S/$f" ] || [ -L "$S/$f" ]; then
    NG+=("途中の印 $f が残っている（$(cat "$S/$f" 2>/dev/null)）")
  fi
done
if [ -s "$S/ready" ] && [ -s "$S/replicated" ]; then
  GEN=$(cat "$S/replicated")
  R=$(cat "$S/ready")
  [ "$GEN" = "$R" ] || NG+=("ready（$R）と replicated（$GEN）が違う")
  if [[ "$GEN" =~ ^([0-9]{8})T([0-9]{6})-[0-9a-f]+$ ]]; then
    D="${BASH_REMATCH[1]}"; T="${BASH_REMATCH[2]}"
    if [ "$D" != "$TODAY" ] || [[ "$T" < "015500" ]]; then
      NG+=("今日の 02:00 の世代がない（最新は $GEN）")
    fi
  else
    NG+=("replicated の世代 ID の形が想定外（$GEN）")
  fi
else
  NG+=("ready か replicated がない")
fi

# 3. Google Drive への保存（今日の開始から後に、エラーなしと、その世代の完了があるか）
if [ -n "$GEN" ]; then
  start=$(grep -n "===== 開始" "$G" 2>/dev/null | tail -n 1 | cut -d: -f1)
  if [ -z "$start" ]; then
    NG+=("Google Drive のログに開始の記録がない")
  else
    sline=$(sed -n "${start}p" "$G")
    rest=$(tail -n +"$start" "$G")
    if [[ "$sline" != "${TODAY_ISO}T"* ]]; then
      NG+=("今日の Google Drive への保存が始まっていない（最後の開始: ${sline%% *}）")
    else
      grep -q "no errors were found" <<< "$rest" || NG+=("Google Drive の検査（no errors were found）の記録がない")
      grep -qF "===== 完了 世代 $GEN " <<< "$rest" || NG+=("Google Drive に世代 $GEN の完了の記録がない")
    fi
  fi
fi

# 4. バックアップサーバー自身の設定の控え（今日の成功の記録があるか）
x=$(head -n 1 "$C/last_ok" 2>/dev/null)
if [ "${x:0:10}" != "$TODAY_ISO" ]; then
  e=$(head -n 1 "$C/last_error" 2>/dev/null)
  [ "${e:0:10}" = "$TODAY_ISO" ] && e="理由: ${e:20:200}" || e="今日の実行の記録がない"
  x="${x:0:19}"
  NG+=("設定の控え（05:00）が Google Drive に送れていない（${e}。最後の成功: ${x:-なし}。見方: sudo journalctl -u config-backup -n 40）")
fi

# 結果
if [ ${#NG[@]} -eq 0 ]; then
  echo "$STAMP OK 世代 $GEN"
  [ "$MODE" = "--test" ] || exit 0
  MSG="【試験】【バックアップの確認】正常でした（世代 $GEN）。これは試験の送信です。"
else
  LIST=$(printf -- '・%s\n' "${NG[@]}")
  J=$(printf '%s / ' "${NG[@]}"); echo "$STAMP NG: ${J% / }"
  P=""; [ "$MODE" = "--test" ] && P="【試験】"
  MSG="${P}【バックアップ未完了】今朝のバックアップが最後まで終わっていません（バックアップサーバーで $(date -d "$NOW" +%H:%M) に確認）。
${LIST}
最新の世代: ${GEN:-不明}
手順書03 の「状態と原因の確認」から調べてください。"
  if [ "$MODE" = "" ] && [ "$(cat "$SENT" 2>/dev/null)" = "$TODAY" ]; then
    echo "$STAMP 今日はもう送ったので送らない"
    exit 1
  fi
fi

if [ "$MODE" = "--dry-run" ]; then
  printf '%s\n--- 送る文（--dry-run のため送らない）---\n%s\n' "$STAMP" "$MSG"
  exit 0
fi

. "$LINE_ENV" || exit 1
. /usr/local/lib/notify/notify.sh || exit 1
if NOTIFY_LINE_URL="$LINE_URL" notify_send "$MSG"; then
  echo "$STAMP ${MODE:+$MODE }送信 済み（${NOTIFY_PATH}、API ${NOTIFY_API_CODE:-なし}）"
  [ "$MODE" = "" ] && echo "$TODAY" > "$SENT"
  [ ${#NG[@]} -eq 0 ] && exit 0
  exit 1
fi
echo "$STAMP ${MODE:+$MODE }送信 失敗（API ${NOTIFY_API_CODE:-なし}、直接も失敗）"
exit 1
