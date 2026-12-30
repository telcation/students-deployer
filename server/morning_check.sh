#!/bin/bash
# =============================================================
# morning_check.sh — 朝の点検（本番サーバー・バックアップサーバー・VPS で同じものを置く）
# 置き場所: /usr/local/sbin/morning_check.sh（root:root 755）
# 実行: morning-check.timer（毎朝 07:20、root）
# 動き: 読むだけの点検をし、結果を journal に残す（見方: sudo journalctl -u morning-check -n 60）。
#       LINE（講師通知）へ送るのは次のときだけ。
#         ・要確認が見つかったとき（前の日と同じ内容なら送らない）
#         ・要確認がなくなったとき
#         ・月曜日（正常でも1通送る。届かなければ、点検そのものが止まっている）
# 使い方:
#   morning_check.sh            通常（timer から）
#   morning_check.sh --dry-run  点検して、送る文を表示するだけ（送らず、記録も変えない）
#   morning_check.sh --test     判定を問わず【試験】付きで1通送る（記録は変えない）
# 注意: 一般の利用者の持ち物（line.env、ログなど）は root で読み込まず、as_user で利用者に切り替えて扱う。
#       書き換えられたファイルが root で動くのを防ぐため。
# バックアップの完了は backup_freshness_check.sh、死活は各 monitor が見るので、ここでは重ねて見ない。
# VPS 自身の控え（vps_backup.sh、03:30）だけは、ここで見る（2026年12月30日。VPS が丸ごと止まったときは本番サーバーの監視が知らせる）。
# 2026年12月28日 作成
# =============================================================
set -u
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8
MODE="${1:-}"
case "$MODE" in ""|--dry-run|--test) ;; *) echo "使い方: $0 [--dry-run|--test]" >&2; exit 2 ;; esac
[ "$(id -u)" = 0 ] || { echo "root で実行してください" >&2; exit 1; }

# -------- 機械ごとの設定 --------
SMART=(); CERTS=no
case "$(hostname)" in
  server)
    ROLE=本番サーバー; U=appuser
    # 自作のアプリは /etc/standby-apps.conf の一覧から。読めないときは、下の点検で「動いていないサービス」に出る
    A=$(/usr/local/sbin/standby-manifest apps 2>/dev/null | xargs)
    SERVICES="nginx tomcat10 cron ${A:-自作のアプリの一覧が読めない}"
    MONITORS="/home/appuser/monitor_telcation.log /home/appuser/monitor_dell.log"
    DISKS="/"; CERTS=yes
    SMART=("33M1-251223001-00193|内蔵 SSD|5=0 197=0 198=0 199=0") ;;
  backup-server|backup-server-new)   # 古い名前は、名前を変える前（2026年12月29日）の控えから戻したとき用
    ROLE=バックアップサーバー; U=ksk
    SERVICES="smbd cups reminder-web cron"
    MONITORS="/var/log/monitor_main_server.log /home/ksk/logs/monitor_timemachine.log"
    DISKS="/ /mnt/backup-copy /mnt/timemachine"
    SMART=("2045E4C4543E|内蔵 SSD（一次）|5=0 187=0 197=1 198=0 199=1"
           "2020102406137|外付け SSD（二次）|5=0 197=0 198=0 199=0"
           "AB20191114A0103989|Time Machine の SSD|5=0 197=0 198=0 199=0") ;;
  vm-8e931c4f-12)
    ROLE=VPS; U=user
    SERVICES="nginx ocr photo-uploader weather-warning weather-warning-fetch.timer notification-api notification-worker postfix dovecot opendkim mysql fail2ban cron vps-backup.timer"
    MONITORS="/home/user/monitor_f5si.log /home/user/monitor_notify_worker.log"
    DISKS="/"; CERTS=yes ;;
  *) echo "この機械の設定がありません（$(hostname)）" >&2; exit 2 ;;
esac
LINE_ENV="/home/$U/.config/monitor/line.env"
STATE=/var/lib/morning-check
DISK_LIMIT=90      # 使用率（%）がこれ以上なら要確認
TEMP_LIMIT=85      # 温度（℃）がこれ以上なら要確認
CERT_DAYS=21       # 証明書の残りの日数がこれより少なければ要確認（ふだんは30日前に更新される）
TM_HOURS=48        # Mac の Time Machine がこの時間より長く動いていなければ要確認
# --------------------------------

NOW=$(date +%s)
KEYS=(); NG=()
ok() { echo "OK  $1"; }
ng() { KEYS+=("$1"); NG+=("$2"); echo "NG  $2"; }     # ng <見分ける名前> <文>
as_user() { runuser -u "$U" -- "$@"; }

echo "===== $ROLE 朝の点検 $(date '+%F %T') 起動 $(uptime -s) ====="

# 1. ユニット
f=$(systemctl list-units --failed --plain --no-legend --no-pager | awk '{print $1}' | sort | xargs)
[ -z "$f" ] && ok "失敗したユニットなし" || ng "failed:$f" "失敗したユニット: $f"
d=""
for s in $SERVICES; do [ "$(systemctl is-active "$s")" = active ] || d="$d $s"; done
[ -z "$d" ] && ok "サービス $(wc -w <<< "$SERVICES") 個 active" || ng "service:$d" "動いていないサービス:$d"

# 2. 再起動が必要か
if [ -e /run/reboot-required ]; then
  ng reboot "再起動が必要（$(sort -u /run/reboot-required.pkgs 2>/dev/null | xargs)）"
else ok "再起動は不要"; fi

# 3. ディスクの空き
for m in $DISKS; do
  if [ "$m" != / ] && ! mountpoint -q "$m"; then ng "mount:$m" "$m がマウントされていない"; continue; fi
  p=$(df --output=pcent "$m" | tail -n 1 | tr -dc 0-9)
  [ "${p:-100}" -lt "$DISK_LIMIT" ] && ok "$m 使用 ${p}%" || ng "disk:$m" "$m の使用率が ${p:-不明}%"
done

# 4. 監視が動いているか（最後の行が15分以内か。DOWN の通知は監視が自分で送る）
for l in $MONITORS; do
  x=$(as_user tail -n 1 "$l" 2>/dev/null)
  t=$(date -d "${x:0:19}" +%s 2>/dev/null || echo 0)
  if [ $((NOW - t)) -gt 900 ]; then ng "monitor:$l" "監視の記録が止まっている（$(basename "$l")、最後は ${x:0:19}）"
  elif [[ "$x" != *"[UP]"* ]]; then ng "monitor:$l" "監視が正常でない（$(basename "$l"): ${x:20:60}）"
  else ok "監視 $(basename "$l") [UP]"; fi
done

# 5. 温度
t=$(cat /sys/class/thermal/thermal_zone*/temp 2>/dev/null | sort -n | tail -n 1)
if [ -n "$t" ]; then
  t=$((t / 1000)); [ "$t" -lt "$TEMP_LIMIT" ] && ok "温度 ${t}℃" || ng temp "温度が高い（${t}℃）"
fi

# 6. ディスクの SMART（番号=許す最大の値。台帳05「機器と媒体の点検記録」の数字）
if [ ${#SMART[@]} -gt 0 ]; then
  declare -A DEV=()
  for b in /dev/sd?; do
    [ -b "$b" ] || continue
    s=$(smartctl -i -d sat "$b" | awk '/^Serial Number/{print $NF}')
    [ -n "$s" ] && DEV[$s]=$b
  done
  for e in "${SMART[@]}"; do
    IFS='|' read -r s n lim <<< "$e"
    if [ -z "${DEV[$s]:-}" ]; then ng "smart:$s" "$n が見つからない（シリアル $s）"; continue; fi
    a=$(smartctl -H -A -d sat "${DEV[$s]}"); bad=""; seen=0
    grep -q 'test result: PASSED' <<< "$a" || bad=" 総合判定が PASSED でない"
    for q in $lim; do
      v=$(awk -v i="${q%=*}" '$1==i {print $10; exit}' <<< "$a")
      [[ "$v" =~ ^[0-9]+$ ]] || continue
      seen=$((seen + 1))
      [ "$v" -le "${q#*=}" ] || bad="$bad ${q%=*}番=${v}（これまで${q#*=}）"
    done
    [ "$seen" -gt 0 ] || bad="$bad 値を読めない"
    [ -z "$bad" ] && ok "$n の SMART" || ng "smart:$s:$bad" "$n の SMART:$bad"
  done
fi

# 7. 証明書
if [ "$CERTS" = yes ]; then
  for c in /etc/letsencrypt/live/*/cert.pem; do
    e=$(openssl x509 -enddate -noout -in "$c" 2>/dev/null | cut -d= -f2)
    k=$(basename "$(dirname "$c")")
    if [ -z "$e" ]; then ng "cert:$k" "証明書を読めない（$k）"; continue; fi
    r=$(( ($(date -d "$e" +%s) - NOW) / 86400 ))
    [ "$r" -ge "$CERT_DAYS" ] && ok "証明書 $k 残り ${r}日" || ng "cert:$k" "証明書 $k の残りが ${r}日"
  done
fi

# 8. 機械ごとの点検
case "$ROLE" in
本番サーバー)
  n=0; d=""
  while read -r s; do
    [ -n "$s" ] || continue
    n=$((n + 1)); [ "$(systemctl is-active "$s")" = active ] || d="$d $s"
  done < <(systemctl list-unit-files 'flask_*' 'streamlit_*' 'spring_*' --state=enabled --plain --no-legend --no-pager | awk '{print $1}')
  [ -z "$d" ] && ok "受講者のアプリ $n 個 active" || ng "app:$d" "動いていない受講者のアプリ:$d"
  ;;
バックアップサーバー)
  # 両 SSD の SHA256（02「両SSDのSHA256確認」と同じ。ロックは最大20分待つ）
  o=$(as_user bash -s 2>&1 <<'EOF'
set -euo pipefail
S=/home/ksk/backup-state; M=/mnt/backup-copy
exec 8< /home/ksk/logs/backup_transaction.lock; flock -w 1200 8
exec 9< /home/ksk/logs/backup_to_ssd.lock; flock -w 1200 9
test "$(findmnt -n -o UUID --mountpoint "$M")" = 3b6044bd-7902-4686-96ef-3652585d88b8
test "$(cat "$S/ready")" = "$(cat "$S/replicated")"
for d in /home/ksk/backups/telcation "$M/telcation"; do (cd "$d" && sha256sum -c "$S/sha256sum.txt"); done
EOF
  ); r=$?
  c=$(grep -c ': OK$' <<< "$o" || true)
  if [ "$r" = 0 ] && [ "$c" -ge 2 ]; then ok "両 SSD の SHA256 $c 件"
  else ng sha256 "両 SSD の SHA256 の照合に失敗（終了コード ${r}、OK ${c}件）"; tail -n 5 <<< "$o"; fi
  # DDNS（毎日 00:00 の定期更新が成功しているか、警告が続いていないか）
  l=$(as_user tail -n 300 /home/ksk/logs/ddns_update.log 2>/dev/null)
  x=$(grep '応答: OK' <<< "$l" | tail -n 1 | cut -c1-19)
  t=$(date -d "${x/T/ }" +%s 2>/dev/null || echo 0); [ -n "$x" ] || t=0
  since=$(date -d '-24 hours' '+%FT%T')
  w=$(awk -v s="$since" 'substr($0,1,19) >= s && /WARN|ERROR|失敗/' <<< "$l" | wc -l)
  if [ $((NOW - t)) -gt 100800 ]; then ng ddns "DDNS の定期更新が28時間以上成功していない（最後は ${x:-不明}）"
  elif [ "$w" -ge 3 ]; then ng ddns-warn "DDNS の警告が24時間に ${w}件"
  else ok "DDNS 最後の成功 $x、警告 ${w}件"; fi
  # Mac の Time Machine（保存先の中の新しい更新時刻で見る）
  t=$(find /mnt/timemachine -maxdepth 2 -path '*.sparsebundle*' -printf '%T@\n' 2>/dev/null | sort -n | tail -n 1 | cut -d. -f1)
  h=$(( (NOW - ${t:-0}) / 3600 ))
  [ "$h" -lt "$TM_HOURS" ] && ok "Mac の Time Machine の最後の更新 ${h}時間前" || ng timemachine "Mac の Time Machine が ${TM_HOURS}時間以上動いていない"
  ;;
VPS)
  s=$(as_user env XDG_RUNTIME_DIR="/run/user/$(id -u "$U")" systemctl --user is-active norikae-app 2>/dev/null)
  [ "$s" = active ] && ok "norikae-app active" || ng norikae "norikae-app が動いていない（${s:-不明}）"
  d=""
  for p in 5000/OCR/ 5001/health 5002/health 5010/ 5011/; do
    c=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "http://127.0.0.1:$p"); [ "$c" = 200 ] || d="$d $p=$c"
  done
  [ -z "$d" ] && ok "アプリの応答 5つとも 200" || ng "http:$d" "アプリの応答が 200 でない:$d"
  a=$(awk '/^MemAvailable/{print int($2/1024)}' /proc/meminfo)
  s=$(awk '/^some/{sub("avg300=","",$4); print int($4)}' /proc/pressure/memory)
  if [ "$a" -lt 100 ] && [ "$s" -ge 5 ]; then ng memory "メモリが足りない（available ${a}MiB、PSI ${s}%）"
  else ok "メモリ available ${a}MiB、PSI ${s}%"; fi
  # VPS 自身の控え（今日の分が Google Drive に送れたか）
  x=$(cat /var/lib/vps-backup/last_ok 2>/dev/null)
  if [ "${x:0:10}" = "$(date +%F)" ]; then ok "VPS の控え ${x:0:16}"
  else
    e=$(head -c 300 /var/lib/vps-backup/last_error 2>/dev/null | head -n 1)
    ng vps-backup "VPS の控えが今日はまだ終わっていない（最後の成功は $([ -n "$x" ] && echo "${x:0:16}" || echo なし)、失敗の記録: ${e:-なし}）"
  fi
  ;;
esac

# -------- 送るかを決める --------
CUR=$(printf '%s\n' ${KEYS[@]+"${KEYS[@]}"} | sort | sha256sum | cut -c1-16)
[ ${#NG[@]} -gt 0 ] || CUR=OK
PREV=$(cat "$STATE/last" 2>/dev/null || echo OK)
HOW="詳しく見る: sudo journalctl -u morning-check -n 60"
if [ ${#NG[@]} -gt 0 ]; then
  MSG="【朝の点検】${ROLE}：要確認 ${#NG[@]}件
$(printf '・%s\n' "${NG[@]}")
${HOW}"
else
  MSG="【朝の点検】${ROLE}：正常"
  [ "$PREV" = OK ] || MSG="${MSG}（要確認はなくなりました）"
fi
SEND=no
if [ "$CUR" != "$PREV" ]; then SEND="yes（前の日から変わった）"; elif [ "$(date +%u)" = 1 ]; then SEND="yes（月曜日）"; fi
echo "===== 要確認 ${#NG[@]}件、通知 ${SEND} ====="

if [ "$MODE" = --dry-run ]; then printf -- '--- 送る文（--dry-run のため送らない）---\n%s\n' "$MSG"; exit 0; fi
if [ "$MODE" = --test ]; then MSG="【試験】$MSG"; elif [ "$SEND" = no ]; then exit 0; fi

# 送る（利用者に切り替えて line.env を読む。失敗したら5分おきに、あわせて3回まで）
for i in 1 2 3; do
  if p=$(as_user bash -c '. "$1" && . /usr/local/lib/notify/notify.sh && notify_send "$2" && echo "$NOTIFY_PATH"' _ "$LINE_ENV" "$MSG"); then
    echo "送信 済み（${p}）"
    [ "$MODE" = --test ] || { mkdir -p "$STATE" && echo "$CUR" > "$STATE/last"; }
    exit 0
  fi
  echo "送信 失敗 ${i}回目"; [ "$i" = 3 ] || sleep 300
done
exit 1
