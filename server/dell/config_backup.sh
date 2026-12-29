#!/bin/bash
# =============================================================
# config_backup.sh — バックアップサーバー自身の設定の控えを作り、Google Drive に送る
# 置き場所: /usr/local/sbin/config_backup.sh（root:root 755）
# 実行: config-backup.timer（毎日 05:00、root）
# 動き: 設定・鍵・データを tar で集め、ディスクに平文を書かずに age で暗号化する。
#       必要なものが入っているかを確かめ、restic で Google Drive に送り、
#       取り出してハッシュが同じことまで確かめる。
# 使い方:
#   config_backup.sh            通常（timer から）
#   config_backup.sh --dry-run  控えを作って確かめるだけ（送らず、記録も変えない）
# 結果: sudo journalctl -u config-backup -n 40 --no-pager
#       /var/lib/config-backup/ の last_ok（最後の成功）・last_error（失敗の理由）
#       同じ場所の backup-server-config.tar.gz.age が最新の控え（ksk で読める）
# 通知: ここからは送らない。06:15 の backup_freshness_check.sh が last_ok を見て、
#       今日の成功がなければ LINE に送る（同じ失敗で何通も届かないように）。
# 注意: ・restic の接続情報は ksk の持ち物なので、root で読み込まず ksk に切り替えて使う。
#       ・タグは backup-server-config。本番データ（タグ telcation）とは別に世代を数える。
#         使わなくなった部分の削除（prune）は、04:30 の backup_to_gdrive.sh が行う。
#       ・復号の鍵はこの機械に置かない（Main の %USERPROFILE%\.age）。
# 2026年12月28日 作成
# =============================================================
set -u -o pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8
MODE="${1:-}"
case "$MODE" in ""|--dry-run) ;; *) echo "使い方: $0 [--dry-run]" >&2; exit 2 ;; esac
[ "$(id -u)" = 0 ] || { echo "root で実行してください" >&2; exit 2; }
# 名前は 2026年12月29日に backup-server-new から backup-server に変えた。古い名前も通すのは、
# 変更の前の控えから戻した機械でも動くようにするため
case "$(hostname)" in backup-server|backup-server-new) ;; *) echo "バックアップサーバーではありません（$(hostname)）" >&2; exit 2 ;; esac

RECIPIENT=age1jhmmhssyrn7jquxqu4l9pfhrawg75vcsfuqnhgahmxmpcdyp9cus5jq799   # 本番のバックアップと同じ公開鍵
TAG=backup-server-config
NAME=backup-server-config.tar.gz.age
STATE=/var/lib/config-backup
MIN_BYTES=1000000
MAX_BYTES=100000000
LOCK_WAIT=3600      # 04:30 の Google Drive への保存などを待つ秒数
RETRY_WAIT=300      # 送れなかったときに待つ秒数（あわせて3回まで）

# 控えに入れる場所（/ から見た名前）
TARGETS=(etc var/lib/samba var/spool/cron/crontabs var/lib/config-backup/info usr/local root home/ksk)
# 外すもの（大きいもの、作り直せるもの）
SKIP=(home/ksk/backups home/ksk/.cache home/ksk/ssd-test home/ksk/notifications-venv root/.launchpadlib root/.cache)
# 入っていなければ失敗にするもの
NEED=(
  etc/fstab etc/shadow etc/samba/smb.conf etc/cups/printers.conf etc/cups/ppd/EPSON_EP_315.ppd
  etc/netplan/98-macmini.yaml etc/sudoers.d/notifications etc/cron.d/standby-proxy etc/standby-apps.conf
  etc/systemd/system/macmini-power-restore.service
  var/lib/samba/private/passdb.tdb var/spool/cron/crontabs/ksk var/lib/config-backup/info/packages.txt
  usr/local/bin/check-timemachine-mount.sh usr/local/lib/notify/notify.sh
  usr/local/sbin/standby-promote usr/local/sbin/standby-export usr/local/sbin/standby-manifest
  usr/local/sbin/morning_check.sh usr/local/sbin/config_backup.sh
  home/ksk/monitor_main_server.sh home/ksk/scripts/backup-gate home/ksk/scripts/backup_to_gdrive.sh
  home/ksk/standby/codes_baseline.txt home/ksk/.ssh/authorized_keys home/ksk/.config/monitor/line.env
  home/ksk/.config/restic/env home/ksk/.config/restic/pass home/ksk/.config/rclone/rclone.conf
  home/ksk/notifications/.env home/ksk/notifications/service_account.json
  home/ksk/notifications/calendar_config.json home/ksk/notifications/reminders.json
  home/ksk/actions-runner/.runner home/ksk/actions-runner/.credentials
  home/ksk/actions-runner/.credentials_rsaparams
)

NEW="$STATE/new.age"; LIST="$STATE/new.list"
cleanup() { rm -f "$NEW" "$LIST"; }
fail() {
  echo "ERROR $*"
  if [ "$MODE" = "" ]; then
    printf '%s %s\n' "$(date '+%F %T')" "$*" > "$STATE/last_error" && chmod 644 "$STATE/last_error"
  fi
  exit 1
}
restic_ksk() {
  runuser -u ksk -- env HOME=/home/ksk bash -c '
    set -euo pipefail
    . "$HOME/.config/restic/env"; export RESTIC_REPOSITORY RESTIC_PASSWORD_FILE
    exec restic --retry-lock 10m "$@"' _ "$@"
}

echo "===== 設定の控え 開始 $(date '+%F %T') ${MODE} ====="
mkdir -p "$STATE" && chmod 755 "$STATE" || exit 1
trap cleanup EXIT
trap 'fail "途中で止められた"' TERM INT

# ---- 1. 排他（ほかのバックアップと同じ順序: transaction → ssd） ----
exec 8< /home/ksk/logs/backup_transaction.lock || fail "transaction のロックのファイルが開けない"
flock -w "$LOCK_WAIT" 8 || fail "ほかのバックアップが終わらない（transaction のロック）"
exec 9< /home/ksk/logs/backup_to_ssd.lock || fail "ssd のロックのファイルが開けない"
flock -w "$LOCK_WAIT" 9 || fail "ほかのバックアップが終わらない（ssd のロック）"

# ---- 2. パッケージなどの一覧（入れ直すときの手がかり） ----
mkdir -p "$STATE/info" || fail "一覧の場所を作れない"
dpkg --get-selections > "$STATE/info/packages.txt" || fail "パッケージの一覧"
apt-mark showmanual > "$STATE/info/packages-manual.txt" || fail "手で入れたパッケージの一覧"
systemctl list-unit-files --state=enabled --no-legend --no-pager > "$STATE/info/enabled-units.txt" || fail "有効なユニットの一覧"
lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINTS,MODEL,SERIAL > "$STATE/info/disks.txt" || fail "ディスクの一覧"

# ---- 3. 控えを作る（平文はディスクに書かない） ----
EX=()
for s in "${SKIP[@]}"; do EX+=("--exclude=$s"); done
# GitHub のランナーは登録情報の5つだけを入れ、本体（作り直せる）は外す
while IFS= read -r -d '' f; do
  case "$f" in .runner|.credentials|.credentials_rsaparams|.env|.path) ;; *) EX+=("--exclude=home/ksk/actions-runner/$f") ;; esac
done < <(find /home/ksk/actions-runner -mindepth 1 -maxdepth 1 -printf '%f\0')

cleanup
tar -C / --numeric-owner --acls --xattrs --warning=no-file-changed --warning=no-file-ignored \
    -cvzf - --index-file="$LIST" \
    --anchored --no-wildcards "${EX[@]}" --wildcards '--exclude=home/ksk/dell-config-*' \
    "${TARGETS[@]}" | age -r "$RECIPIENT" -o "$NEW"
rc=("${PIPESTATUS[@]}")
# tar の 1 は「読んでいる間に書き足されたファイルがある」（ログなど）で、控えはできている。2 は失敗
[ "${rc[0]}" -le 1 ] && [ "${rc[1]}" = 0 ] || fail "控えを作れない（tar ${rc[0]}、age ${rc[1]}）"

# ---- 4. 中身を確かめる ----
size=$(stat -c %s "$NEW"); count=$(wc -l < "$LIST"); sum=$(sha256sum < "$NEW" | cut -d' ' -f1)
[ "$size" -ge "$MIN_BYTES" ] || fail "控えが小さすぎる（${size} バイト）"
[ "$size" -le "$MAX_BYTES" ] || fail "控えが大きすぎる（${size} バイト。大きなファイルが増えていないか）"
miss=""
for n in "${NEED[@]}"; do grep -qxF -- "$n" "$LIST" || miss="$miss /$n"; done
[ -z "$miss" ] || fail "必要なものが入っていない:$miss"
for s in "${SKIP[@]}"; do
  ! grep -qF -- "$s/" "$LIST" || fail "外すはずのものが入っている: /$s"
done
echo "作成 OK  ${count} 件、${size} バイト、必要なもの ${#NEED[@]} 種類あり（tar ${rc[0]}、age ${rc[1]}）"
echo "SHA256   $sum"
if [ "$MODE" = --dry-run ]; then echo "===== --dry-run のため送らずに終了 ====="; exit 0; fi

# ---- 5. 送って、取り出して比べる ----
id=""
for i in 1 2 3; do
  id=$(restic_ksk backup --json --stdin --stdin-filename "/$NAME" --tag "$TAG" < "$NEW" |
    python3 -c '
import json, sys
for l in sys.stdin:
    try: d = json.loads(l)
    except ValueError: continue
    if d.get("message_type") == "summary": print(d["snapshot_id"])') && [ -n "$id" ] && break
  id=""; echo "送信 失敗 ${i}回目"; [ "$i" = 3 ] || sleep "$RETRY_WAIT"
done
[ -n "$id" ] || fail "Google Drive に送れない"
echo "送信 OK  世代 ${id:0:8}（タグ ${TAG}）"
back=$(restic_ksk dump "$id" "/$NAME" | sha256sum | cut -d' ' -f1) || fail "Google Drive から取り出せない（世代 ${id:0:8}）"
[ "$back" = "$sum" ] || fail "取り出したもののハッシュが違う（世代 ${id:0:8}）"
echo "取り出し OK  ハッシュ一致"

# ---- 6. 世代の整理（日次7・週次4・月次12・年次3。本番データの世代には触れない） ----
#         機械の名前では分けない（名前を変える前の世代も、続けて数えるため）
restic_ksk forget --quiet --tag "$TAG" --group-by tags \
  --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 3 || fail "世代の整理に失敗（今日の控えは送れている）"

# ---- 7. 記録 ----
chown root:ksk "$NEW" && chmod 640 "$NEW" && mv -f "$NEW" "$STATE/$NAME" || fail "最新の控えを置けない"
printf '%s 世代 %s %s バイト SHA256 %s\n' "$(date '+%F %T')" "${id:0:8}" "$size" "$sum" > "$STATE/last_ok" &&
  chmod 644 "$STATE/last_ok" || fail "成功の記録を書けない"
rm -f "$STATE/last_error"
echo "===== 完了 $(date '+%F %T') ====="
