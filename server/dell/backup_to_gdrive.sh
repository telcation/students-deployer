#!/usr/bin/env bash
# バックアップサーバー（ksk@backup-server）: 二次複製完了済みの世代を Google Drive へ restic で世代保存する
# 配置: /home/ksk/scripts/backup_to_gdrive.sh（700 ksk:ksk）
# 設定: /home/ksk/.config/restic/env（600）
# 使い方: backup_to_gdrive.sh [--dry-run]
set -euo pipefail
umask 077

ENV_FILE=/home/ksk/.config/restic/env
LOG=/home/ksk/logs/backup_to_gdrive.log
S=/home/ksk/backup-state
P=/home/ksk/backups/telcation
M=/mnt/backup-copy
UUID_EXPECTED=3b6044bd-7902-4686-96ef-3652585d88b8
SNAP_DIR=/home/ksk/backups/server-config-snapshots

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

exec >>"$LOG" 2>&1
log() { printf '%s %s\n' "$(date -Is)" "$*"; }

# ---- 通知（NotificationAPI v3: POST /api/notify、202で受付。失敗してもバックアップ結果は変えない） ----
# env に NOTIFICATION_BASE_URL / NOTIFICATION_API_KEY / NOTIFY_LINE_TARGETS（例: group）を設定
notify() {
  [ -n "${NOTIFICATION_API_KEY:-}" ] || { log "WARN 通知未設定"; return 0; }
  local body code
  body=$(MSG="$1" TGT="${NOTIFY_LINE_TARGETS:-group}" python3 -c '
import json, os
print(json.dumps({"message": os.environ["MSG"][:5000], "line": True, "email": False,
                  "line_targets": os.environ["TGT"].split(",")}, ensure_ascii=False))')
  # APIキーはコマンドライン引数に出さず、標準入力の設定として渡す
  code=$(printf 'header = "X-API-Key: %s"\n' "$NOTIFICATION_API_KEY" |
    curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --config - \
      -H 'Content-Type: application/json' --data-binary "$body" \
      "${NOTIFICATION_BASE_URL:-https://telcation.com/notification}/api/notify") || code=000
  [ "$code" = 202 ] || log "WARN 通知失敗 HTTP $code"
}

fail() { trap - ERR; log "ERROR $*"; notify "【GDrive保存 失敗】$*"; exit 1; }
trap 'fail "予期しない終了（行 $LINENO）"' ERR

log "===== 開始 dry_run=$DRY_RUN"

# ---- 設定読込 ----
[ -f "$ENV_FILE" ] && [ ! -L "$ENV_FILE" ] || fail "設定ファイルなし: $ENV_FILE"
[ "$(stat -c %a "$ENV_FILE")" = 600 ] || fail "設定ファイル権限が600でない"
# shellcheck disable=SC1090
. "$ENV_FILE"
: "${RESTIC_REPOSITORY:?}" "${RESTIC_PASSWORD_FILE:?}"
export RESTIC_REPOSITORY RESTIC_PASSWORD_FILE
[ "$(stat -c %a "$RESTIC_PASSWORD_FILE")" = 600 ] || fail "パスワードファイル権限が600でない"

# ---- 排他（01仕様の順序: transaction → ssd）。本番サーバーからの処理中なら最大2時間待つ ----
exec 8< /home/ksk/logs/backup_transaction.lock
flock -w "${LOCK_WAIT_SEC:-7200}" 8 || fail "transactionロック待ち時間超過"
exec 9< /home/ksk/logs/backup_to_ssd.lock
flock -w "${LOCK_WAIT_SEC:-7200}" 9 || fail "ssdロック待ち時間超過"

# ---- 世代状態の確認（02日常点検と同じ条件） ----
for f in incoming replicating; do
  [ ! -e "$S/$f" ] && [ ! -L "$S/$f" ] || fail "中間マーカー残留: $f"
done
for f in ready replicated sha256sum.txt; do
  [ -s "$S/$f" ] && [ ! -L "$S/$f" ] || fail "状態ファイル不正: $f"
done
GEN=$(cat "$S/ready")
[ "$GEN" = "$(cat "$S/replicated")" ] || fail "ready と replicated が不一致"
[ "$(stat -c %a "$S/sha256sum.txt")" = 600 ] || fail "マニフェスト権限が600でない"
[ "$(findmnt -n -o UUID --mountpoint "$M")" = "$UUID_EXPECTED" ] || fail "外付けSSDのUUID不一致"
(cd "$P" && sha256sum --quiet -c "$S/sha256sum.txt") || fail "一次SHA256不一致"
log "世代 $GEN 照合OK"

# 同じ世代を二重に保存しない
EXIST=$(restic snapshots --tag "gen:$GEN" --json)
if printf '%s' "$EXIST" | grep -q '"id"'; then
  log "世代 $GEN は保存済み。終了"
  exit 0
fi

LIMIT_OPT=()
[ -n "${RESTIC_LIMIT_UPLOAD_KIB:-}" ] && LIMIT_OPT=(--limit-upload "$RESTIC_LIMIT_UPLOAD_KIB")

if [ "$DRY_RUN" = 1 ]; then
  restic backup --dry-run -v "${LIMIT_OPT[@]}" --tag "gen:$GEN" "$P" "$S" "$SNAP_DIR"
  log "dry-run 完了"
  exit 0
fi

# ---- 保存（一次データ・世代状態とマニフェスト・設定スナップショット） ----
# --group-by paths: 機械の名前が変わっても、前の世代を元にして差だけを調べる
restic backup "${LIMIT_OPT[@]}" --group-by paths --tag telcation --tag "gen:$GEN" "$P" "$S" "$SNAP_DIR"

# ---- 世代整理と抜き取り検査 ----
# GFS: 日次7・週次4・月次12・年次3
# --group-by paths: 機械の名前では分けない（2026年12月29日に名前を変える前の世代も、続けて数えるため）
restic forget --tag telcation --group-by paths \
  --keep-daily "${KEEP_DAILY:-7}" --keep-weekly "${KEEP_WEEKLY:-4}" \
  --keep-monthly "${KEEP_MONTHLY:-12}" --keep-yearly "${KEEP_YEARLY:-3}" --prune
restic check --read-data-subset="${CHECK_SUBSET:-5%}"

STATS=$(restic stats --mode raw-data 2>/dev/null | awk -F': *' '/Total Size/{print $2}')
log "===== 完了 世代 $GEN リポジトリ ${STATS:-不明}"
# 成功の通知は週1回（日曜）だけ。失敗は毎回通知する
if [ "$(date +%u)" = 7 ] || [ "${NOTIFY_EVERY_SUCCESS:-0}" = 1 ]; then
  NSNAP=$(restic snapshots --tag telcation --json | python3 -c 'import json,sys; print(len(json.load(sys.stdin) or []))')
  notify "【GDrive保存 成功】世代 $GEN／保持 ${NSNAP}世代／リポジトリ ${STATS:-不明}"
fi
