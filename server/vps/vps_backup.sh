#!/bin/bash
# =============================================================
# vps_backup.sh — VPS の設定・データの控えを作り、Google Drive に送る
# 置き場所: VPS の /usr/local/sbin/vps_backup.sh（root:root 755）
# 実行: vps-backup.timer（毎日 03:30、root）
# 動き: DB の写しと設定・秘密・データを tar で集め、age で暗号化する。
#       必要なものが入っているかを確かめ、restic で Google Drive に送り、
#       取り出してハッシュが同じことまで確かめる。
# 使い方:
#   vps_backup.sh            通常（timer から）
#   vps_backup.sh --dry-run  控えを作って確かめるだけ（送らず、記録も変えない）
# 結果: sudo journalctl -u vps-backup -n 40 --no-pager
#       /var/lib/vps-backup/ の last_ok（最後の成功）・last_error（失敗の理由）
#       同じ場所の vps-config.tar.gz.age が最新の控え（user で読める。月1回 Main に写す）
# 通知: ここからは送らない。07:20 の morning_check.sh が last_ok を見て、今日の成功がなければ知らせる。
# 注意: ・接続の情報は /root/.config/vps-backup（env・pass・rclone.conf）。Google Cloud のプロジェクトも
#         リポジトリも VPS 専用で、バックアップサーバーのもの（telcation-restic）は見えない。
#       ・DB の写しの平文は /run（メモリの上）にだけ置き、終わったら消す。
#       ・復号の鍵はこの機械に置かない（Main の %USERPROFILE%\.age）。
# 2026年12月30日 作成
# =============================================================
set -u -o pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8 HOME=/root
export GOGC=20      # restic・rclone のメモリを抑える（VPS は 960MiB）
MODE="${1:-}"
case "$MODE" in ""|--dry-run) ;; *) echo "使い方: $0 [--dry-run]" >&2; exit 2 ;; esac
[ "$(id -u)" = 0 ] || { echo "root で実行してください" >&2; exit 2; }
[ "$(hostname)" = vm-8e931c4f-12 ] || { echo "VPS ではありません（$(hostname)）" >&2; exit 2; }

RECIPIENT=age1jhmmhssyrn7jquxqu4l9pfhrawg75vcsfuqnhgahmxmpcdyp9cus5jq799   # 本番のバックアップと同じ公開鍵
TAG=vps-config
NAME=vps-config.tar.gz.age
CONF=/root/.config/vps-backup
STATE=/var/lib/vps-backup
WORK=/run/vps-backup
MIN_BYTES=5000000
MAX_BYTES=300000000
MAILDIRS=17         # 受信箱の数（info・user00〜user15）。これより少なければ失敗
RETRY_WAIT=300      # 送れなかったときに待つ秒数（あわせて3回まで）

# 控えに入れる場所（/ から見た名前）
TARGETS=(etc home root srv var/www var/mail var/lib/roundcube var/spool/cron usr/local run/vps-backup/db run/vps-backup/info)
# SQLite（動いているファイルは外し、写しを入れる）
SQLITE=(srv/photo-uploader/data/app.db srv/notification-service/data/notifications.db var/www/weather-warning/instance/warnings.db)
# 外すもの（作り直せるもの、控え自身）
SKIP=(root/.gradle home/user/apps/reversi/venv home/user/vps-backup-setup)
# 入っていなければ失敗にするもの
NEED=(
  etc/shadow etc/sudoers etc/sudoers.d/mail-reset etc/sudoers.d/ocr-deploy etc/ssh/sshd_config.d/10-local.conf
  etc/nginx/nginx.conf etc/postfix/main.cf etc/postfix/master.cf etc/dovecot/conf.d/99-local.conf
  etc/roundcube/config.inc.php etc/roundcube/debian-db.php
  etc/letsencrypt/live/telcation.com/privkey.pem etc/letsencrypt/live/mail.telcation.com/privkey.pem
  etc/systemd/system/ocr.service etc/systemd/system/notification-api.service etc/systemd/system/notification-worker.service
  etc/systemd/system/photo-uploader.service etc/systemd/system/weather-warning.service
  srv/notification-service/.env var/www/weather-warning/.env
  var/www/OCR/app.py var/www/OCR/ocr-project-460913-3f8f38b94d18.json
  home/user/.ssh/authorized_keys home/user/.config/monitor/line.env
  home/user/bin/monitor_telcation_com.sh home/user/bin/monitor_notify_worker.sh home/user/norikae-app/data/trains.json
  var/spool/cron/crontabs/user
  usr/local/bin/mail-gate usr/local/lib/notify/notify.sh usr/local/sbin/vps-deploy-gate usr/local/sbin/morning_check.sh
  usr/local/sbin/vps_backup.sh root/.config/vps-backup/env root/.config/vps-backup/pass root/.config/vps-backup/rclone.conf
  run/vps-backup/db/srv__photo-uploader__data__app.db run/vps-backup/db/srv__notification-service__data__notifications.db
  run/vps-backup/db/var__www__weather-warning__instance__warnings.db
  run/vps-backup/db/roundcube.sql run/vps-backup/db/mysql-grants.txt run/vps-backup/info/packages.txt
)

NEW="$STATE/new.age"; LIST="$STATE/new.list"
cleanup() { rm -rf "$NEW" "$LIST" "$WORK/db" "$WORK/info"; }
fail() {
  echo "ERROR $*"
  if [ "$MODE" = "" ]; then
    printf '%s %s\n' "$(date '+%F %T')" "$*" > "$STATE/last_error" && chmod 644 "$STATE/last_error"
  fi
  exit 1
}

echo "===== VPS の控え 開始 $(date '+%F %T') ${MODE} ====="
mkdir -p "$STATE" "$WORK" && chmod 755 "$STATE" && chmod 700 "$WORK" || exit 1
exec 9> "$WORK/lock" && flock -n 9 || { echo "ほかの控えが動いているので終わる"; exit 1; }
trap cleanup EXIT
trap 'fail "途中で止められた"' TERM INT
cleanup
mkdir "$WORK/db" "$WORK/info" || fail "作業の場所を作れない"

# ---- 1. DB の写し（サービスは止めない） ----
python3 - "$WORK/db" "${SQLITE[@]}" <<'PY' || fail "SQLite の写し"
import os, sqlite3, sys
for p in sys.argv[2:]:
    st = os.stat('/' + p)
    os.setegid(st.st_gid); os.seteuid(st.st_uid)     # 持ち主の権限で開く（root の持ち物のファイルを作らないため）
    src = sqlite3.connect('file:/' + p + '?mode=ro', uri=True, timeout=30)
    mem = sqlite3.connect(':memory:')
    src.backup(mem); src.close()
    ok = mem.execute('PRAGMA integrity_check').fetchone()[0]
    n = mem.execute("SELECT count(*) FROM sqlite_master WHERE type='table'").fetchone()[0]
    data = mem.serialize(); mem.close()
    os.seteuid(0); os.setegid(0)
    with open(os.path.join(sys.argv[1], p.replace('/', '__')), 'wb') as f: f.write(data)
    print('SQLite  ', os.path.basename(p), ok, '表', n, len(data), 'バイト')
    if ok != 'ok' or n == 0: sys.exit(1)
PY
mysqldump --single-transaction --routines --triggers --databases roundcube > "$WORK/db/roundcube.sql" || fail "MySQL の写し"
tail -n 1 "$WORK/db/roundcube.sql" | grep -q 'Dump completed' || fail "MySQL の写しが途中で終わった"
mysql -N -e "SELECT CONCAT(QUOTE(user),'@',QUOTE(host)) FROM mysql.user WHERE user NOT LIKE 'mysql.%'" > "$WORK/db/mysql-users.txt" || fail "MySQL の利用者の一覧"
while read -r u; do
  mysql -N -e "SET print_identified_with_as_hex=ON; SHOW CREATE USER $u; SHOW GRANTS FOR $u" < /dev/null || fail "MySQL の権限"
done < "$WORK/db/mysql-users.txt" > "$WORK/db/mysql-grants.txt"
echo "MySQL    表 $(grep -c '^CREATE TABLE' "$WORK/db/roundcube.sql")、$(stat -c %s "$WORK/db/roundcube.sql") バイト、利用者 $(wc -l < "$WORK/db/mysql-users.txt")"

# ---- 2. パッケージなどの一覧（作り直すときの手がかり） ----
dpkg --get-selections > "$WORK/info/packages.txt" || fail "パッケージの一覧"
apt-mark showmanual > "$WORK/info/packages-manual.txt" || fail "手で入れたパッケージの一覧"
systemctl list-unit-files --state=enabled --no-legend --no-pager > "$WORK/info/enabled-units.txt" || fail "有効なユニットの一覧"
find /srv /var/www /home/user -path '*/site-packages/*.dist-info' -prune -printf '%p\n' 2>/dev/null | sort > "$WORK/info/venv-packages.txt"

# ---- 3. 控えを作る ----
EX=()
for s in "${SKIP[@]}"; do EX+=("--exclude=$s"); done
for s in "${SQLITE[@]}"; do EX+=("--exclude=$s" "--exclude=$s-wal" "--exclude=$s-shm" "--exclude=$s-journal"); done
tar -C / --numeric-owner --acls --xattrs --warning=no-file-changed --warning=no-file-ignored \
    -cvzf - --index-file="$LIST" \
    --no-wildcards --no-anchored --exclude=.venv --exclude=.cache --anchored "${EX[@]}" \
    --wildcards '--exclude=home/user/vps-config-*' \
    "${TARGETS[@]}" | age -r "$RECIPIENT" -o "$NEW"
rc=("${PIPESTATUS[@]}")
# tar の 1 は「読んでいる間に書き足されたファイルがある」（ログなど）で、控えはできている。2 は失敗
[ "${rc[0]}" -le 1 ] && [ "${rc[1]}" = 0 ] || fail "控えを作れない（tar ${rc[0]}、age ${rc[1]}）"

# ---- 4. 中身を確かめる ----
size=$(stat -c %s "$NEW"); count=$(wc -l < "$LIST"); sum=$(sha256sum < "$NEW" | cut -d' ' -f1)
[ "$size" -ge "$MIN_BYTES" ] || fail "控えが小さすぎる（${size} バイト）"
[ "$size" -le "$MAX_BYTES" ] || fail "控えが大きすぎる（${size} バイト。大きなファイルが増えていないか）"
miss=""
for n in "${NEED[@]}"; do grep -qE "^$(sed 's/[.[\*^$+?(){}|]/\\&/g' <<< "$n")( -> .*)?\$" "$LIST" || miss="$miss /$n"; done
[ -z "$miss" ] || fail "必要なものが入っていない:$miss"
m=$(grep -cE '^home/[^/]+/Maildir/$' "$LIST")
[ "$m" -ge "$MAILDIRS" ] || fail "受信箱が少ない（${m} 個。${MAILDIRS} 個のはず）"
grep -qE '^etc/.*\.private$' "$LIST" || fail "必要なものが入っていない: DKIM の鍵"
for s in "${SKIP[@]}" "${SQLITE[@]}"; do
  ! grep -qE "^$s(/|\$)" "$LIST" || fail "外すはずのものが入っている: /$s"
done
echo "作成 OK  ${count} 件、${size} バイト、必要なもの ${#NEED[@]} 種類あり、受信箱 ${m}（tar ${rc[0]}、age ${rc[1]}）"
echo "SHA256   $sum"
if [ "$MODE" = --dry-run ]; then echo "===== --dry-run のため送らずに終了 ====="; exit 0; fi
rm -rf "$WORK/db" "$WORK/info"      # 平文の写しは、送る前に消す

# ---- 5. 送って、取り出して比べる ----
set -a; . "$CONF/env" || fail "接続の設定を読めない"; set +a
restic unlock --quiet || true       # 前の回が途中で止まったときに残る、古いロックだけを外す
id=""
for i in 1 2 3; do
  id=$(restic --retry-lock 10m backup --json --stdin --stdin-filename "/$NAME" --tag "$TAG" < "$NEW" |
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
back=$(restic --retry-lock 10m dump "$id" "/$NAME" | sha256sum | cut -d' ' -f1) || fail "Google Drive から取り出せない（世代 ${id:0:8}）"
[ "$back" = "$sum" ] || fail "取り出したもののハッシュが違う（世代 ${id:0:8}）"
echo "取り出し OK  ハッシュ一致"

# ---- 6. 世代の整理（日次7・週次4・月次12・年次3）と検査 ----
restic --retry-lock 10m forget --quiet --prune --tag "$TAG" --group-by tags \
  --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 3 || fail "世代の整理に失敗（今日の控えは送れている）"
restic --retry-lock 10m check --quiet || fail "リポジトリの検査に失敗（今日の控えは送れている）"
echo "整理・検査 OK"

# ---- 7. 記録 ----
chown root:user "$NEW" && chmod 640 "$NEW" && mv -f "$NEW" "$STATE/$NAME" || fail "最新の控えを置けない"
printf '%s 世代 %s %s バイト SHA256 %s\n' "$(date '+%F %T')" "${id:0:8}" "$size" "$sum" > "$STATE/last_ok" &&
  chmod 644 "$STATE/last_ok" || fail "成功の記録を書けない"
rm -f "$STATE/last_error"
echo "===== 完了 $(date '+%F %T') ====="
