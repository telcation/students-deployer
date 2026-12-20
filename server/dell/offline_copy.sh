#!/bin/bash
# offline_copy.sh
# バックアップサーバー（backup-server-new）で ksk が手で実行する。月に1回ほど。
# M.2 の外付け SSD（ラベル OFFLINE-BK）に、今の世代（一次データ・世代状態・設定スナップショット）を写し、
# 新しい KEEP 世代（既定 8）を残す。終わったらマウントを外すので、SSD を外してバックアップサーバーとは別の場所に保管する。
# 配置: /home/ksk/scripts/offline_copy.sh（700 ksk:ksk）
# 使い方: /home/ksk/scripts/offline_copy.sh
set -euo pipefail
umask 077

OFF_UUID="bb3059e8-981c-42ee-a918-87e956622f73"
DEV="/dev/disk/by-uuid/$OFF_UUID"
MNT=/mnt/offline-backup
BASE="$MNT/telcation-offline"
P=/home/ksk/backups/telcation
S=/home/ksk/backup-state
SNAP=/home/ksk/backups/server-config-snapshots
KEEP="${KEEP:-8}"
LOG=/home/ksk/logs/offline_copy.log
GEN_RE='^[0-9]{8}T[0-9]{6}-[0-9a-f]{12}$'

log()  { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
fail() { trap - ERR; log "NG: $*"; exit 1; }

MOUNTED_BY_ME=0
cleanup() {
    sync
    if [ "$MOUNTED_BY_ME" = 1 ] && findmnt -n --mountpoint "$MNT" > /dev/null; then
        sudo umount "$MNT" && log "マウントを外しました。SSD を取り外して大丈夫です。"
    fi
}
trap cleanup EXIT
trap 'fail "予期しない終了（行 $LINENO）"' ERR

log "===== 開始"
[ -b "$DEV" ] || fail "OFFLINE-BK（$OFF_UUID）がつながっていません"
sudo -v

# ---- マウント（UUID で確かめる。実行ファイルとして扱わない） ----
sudo mkdir -p "$MNT"
if ! findmnt -n --mountpoint "$MNT" > /dev/null; then
    sudo mount -o noatime,nodev,nosuid,noexec "$DEV" "$MNT"
    MOUNTED_BY_ME=1
fi
[ "$(findmnt -n -o UUID --mountpoint "$MNT")" = "$OFF_UUID" ] || fail "マウント先の UUID が違います"
[ -d "$BASE" ] || sudo install -d -m 700 -o ksk -g ksk "$BASE"
[ -O "$BASE" ] && [ ! -L "$BASE" ] || fail "$BASE の持ち主が ksk ではありません"

# ---- 排他（restic の保存と同じ順序: transaction → ssd）。バックアップ中なら最大2時間待つ ----
exec 8< /home/ksk/logs/backup_transaction.lock
flock -w 7200 8 || fail "transaction ロックの待ち時間を超えました"
exec 9< /home/ksk/logs/backup_to_ssd.lock
flock -w 7200 9 || fail "ssd ロックの待ち時間を超えました"

# ---- 世代の状態と一次データの照合（restic の保存と同じ条件） ----
for f in incoming replicating; do
    [ ! -e "$S/$f" ] && [ ! -L "$S/$f" ] || fail "途中の印が残っています: $f"
done
for f in ready replicated sha256sum.txt; do
    [ -s "$S/$f" ] && [ ! -L "$S/$f" ] || fail "状態ファイルが不正です: $f"
done
GEN=$(cat "$S/ready")
[[ "$GEN" =~ $GEN_RE ]] || fail "世代 ID の形が不正です"
[ "$GEN" = "$(cat "$S/replicated")" ] || fail "ready と replicated が一致しません"
(cd "$P" && sha256sum --quiet -c "$S/sha256sum.txt") || fail "一次データの SHA256 が一致しません"
log "世代 $GEN 一次データの照合 OK"

# ---- 写す（作業用のフォルダに写し、照合が通ってから世代の名前に付け替える） ----
DEST="$BASE/$GEN"
if [ -d "$DEST" ]; then
    (cd "$DEST/telcation" && sha256sum --quiet -c ../backup-state/sha256sum.txt) || fail "写し済みの世代 $GEN の照合に失敗しました"
    log "世代 $GEN は写し済み（照合 OK）"
else
    TMP="$BASE/.tmp-$GEN"
    [ -e "$TMP" ] && rm -rf --one-file-system -- "$TMP"
    NEED=$(du -scb "$P" "$S" "$SNAP" | tail -n 1 | cut -f1)
    AVAIL=$(df --output=avail -B1 "$MNT" | tail -n 1 | tr -d ' ')
    [ "$AVAIL" -gt $((NEED + NEED / 10)) ] || fail "空きが足りません（必要 $NEED / 空き $AVAIL バイト）"
    mkdir -p "$TMP"
    rsync -a "$P/" "$TMP/telcation/"
    rsync -a "$S/" "$TMP/backup-state/"
    rsync -a "$SNAP/" "$TMP/server-config-snapshots/"
    sync
    (cd "$TMP/telcation" && sha256sum --quiet -c ../backup-state/sha256sum.txt) || fail "写した先の SHA256 が一致しません"
    mv -- "$TMP" "$DEST"
    sync
    log "世代 $GEN を写しました（照合 OK、$(du -sh "$DEST" | cut -f1)）"
fi

# ---- 古い世代を消して、新しい KEEP 世代を残す ----
mapfile -t GENS < <(find "$BASE" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -E "$GEN_RE" | sort)
if [ "${#GENS[@]}" -gt "$KEEP" ]; then
    for g in "${GENS[@]:0:$((${#GENS[@]} - KEEP))}"; do
        rm -rf --one-file-system -- "${BASE:?}/$g"
        log "古い世代を消しました: $g"
    done
fi

log "保存している世代: $(find "$BASE" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -cE "$GEN_RE") 件（最新 $GEN）"
log "空き: $(df -h --output=avail "$MNT" | tail -n 1 | tr -d ' ')"
log "===== 完了"
