#!/bin/bash

set -euo pipefail
umask 077

SOURCE="/home/ksk/backups/telcation"
MOUNT="/mnt/backup-copy"
DEST="$MOUNT/telcation"
EXPECTED_UUID="3b6044bd-7902-4686-96ef-3652585d88b8"

LOG_DIR="/home/ksk/logs"
LOG_FILE="$LOG_DIR/backup_to_ssd.log"
LOCK_FILE="$LOG_DIR/backup_to_ssd.lock"
COMMON_LOCK="$LOG_DIR/backup_transaction.lock"
STATE="$HOME/backup-state"
FILTER="$HOME/backup-config/rsync-filter.txt"
MANIFEST="$STATE/sha256sum.txt"

DRY_RUN=0

if [ "${1:-}" = "--dry-run" ]; then
    DRY_RUN=1
    shift
fi

[ "$#" -eq 1 ] || exit 64

REQUESTED_GENERATION="$1"

[[ "$REQUESTED_GENERATION" =~ ^[0-9]{8}T[0-9]{6}-[a-zA-Z0-9]+$ ]] \
    || exit 64

mkdir -p "$LOG_DIR"

exec >> "$LOG_FILE" 2>&1

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

fail() {
    log "ERROR: $*"
    exit 1
}

exec 8>"$COMMON_LOCK"

flock -n 8 || fail "共通バックアップロック取得失敗"

exec 9>"$LOCK_FILE"

flock -n 9 || fail "バックアップ実行中"

log "===== SSD複製開始 ====="

[ -d "$STATE" ] && [ ! -L "$STATE" ] \
    || fail "状態管理ディレクトリ異常"

[ ! -e "$STATE/incoming" ] && [ ! -L "$STATE/incoming" ] \
    || fail "HPからの転送が未完了"

[ -f "$STATE/ready" ] && [ ! -L "$STATE/ready" ] \
    || fail "転送完了マーカーなし"

GENERATION=$(cat "$STATE/ready")

[[ "$GENERATION" =~ ^[0-9]{8}T[0-9]{6}-[a-zA-Z0-9]+$ ]] \
    || fail "世代ID異常"

[ "$GENERATION" = "$REQUESTED_GENERATION" ] \
    || fail "要求世代と転送完了世代が不一致"

log "対象世代: $GENERATION"

[ -f "$FILTER" ] && [ ! -L "$FILTER" ] \
    || fail "rsync除外設定なし"

[ "$(stat -c '%a' "$FILTER")" = "600" ] \
    || fail "rsync除外設定権限異常"

ACTUAL_UUID=$(findmnt -n -o UUID \
    --mountpoint "$MOUNT") \
    || fail "外付けSSD未マウント"

[ "$ACTUAL_UUID" = "$EXPECTED_UUID" ] \
    || fail "外付けSSDのUUID不一致"

for DIR in "$SOURCE" "$DEST"
do
    [ -d "$DIR" ] && [ ! -L "$DIR" ] \
        || fail "保存先異常: $DIR"

    [ "$(stat -c '%a' "$DIR")" = "700" ] \
        || fail "保存先権限異常: $DIR"
done

REQUIRED_DIRS=(
    srv_students
    students_deployer
    www
    srv_flask
    apps
    database_backup
    secrets
    server_config
    recovery_info
    legacy_encrypted
    tomcat_backup
)

REQUIRED_FILES=(
    database_backup/database_backup.tar.gz.age
    secrets/secrets.tar.gz.age
    server_config/server_config.tar.gz.age
    legacy_encrypted/legacy_backup_20261129.tar.gz.age
    tomcat_backup/tomcat_backup.tar.gz.age
)

for DIR in "${REQUIRED_DIRS[@]}"
do
    [ -d "$SOURCE/$DIR" ] && [ ! -L "$SOURCE/$DIR" ] \
        || fail "必要ディレクトリなし: $DIR"
done

for FILE in "${REQUIRED_FILES[@]}"
do
    PATHNAME="$SOURCE/$FILE"

    [ -f "$PATHNAME" ] \
        && [ ! -L "$PATHNAME" ] \
        && [ -s "$PATHNAME" ] \
        || fail "暗号化ファイル異常: $FILE"

    [ "$(stat -c '%a' "$PATHNAME")" = "600" ] \
        || fail "暗号化ファイル権限異常: $FILE"
done

log "===== 転送元マニフェスト検証 ====="

[ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] \
    || fail "SHA256マニフェストなし"

EXPECTED_MANIFEST=$(mktemp "$STATE/.manifest-check.XXXXXX")

trap 'rm -f -- "$EXPECTED_MANIFEST"' EXIT

(
    cd "$SOURCE"
    sha256sum -- "${REQUIRED_FILES[@]}"
) > "$EXPECTED_MANIFEST"

cmp -s "$EXPECTED_MANIFEST" "$MANIFEST" \
    || fail "SHA256マニフェスト不一致"

log "OK: 転送元SHA256検証完了"

[ ! -e "$STATE/replicating" ] \
    && [ ! -L "$STATE/replicating" ] \
    || fail "前回のSSD複製が未完了"

if [ "$DRY_RUN" -eq 1 ]; then
    log "OK: ドライラン事前確認完了"
    exit 0
fi

log "===== SSD複製中マーカー作成 ====="

(
    set -o noclobber
    printf '%s\n' "$GENERATION" > "$STATE/replicating"
) || fail "複製中マーカー作成失敗"

chmod 600 "$STATE/replicating"

sync -f "$STATE"

# 前回の複製完了情報を無効化
rm -f -- "$STATE/replicated"

sync -f "$STATE"

log "OK: 旧複製完了マーカー無効化"

for DIR in "${REQUIRED_DIRS[@]}"
do
    log "複製開始: $DIR"

    [ ! -L "$DEST/$DIR" ] \
        || fail "複製先シンボリックリンク異常: $DIR"

    OPTIONS=(-aH --stats)

    case "$DIR" in
        srv_students|students_deployer|www|srv_flask|apps)
            # --delete: 一次で消えたものを二次からも消す（2026-12-15 から）。--max-delete は歯止め
            OPTIONS+=(--filter="merge $FILTER" --delete --max-delete=200)
            ;;
    esac

    rsync "${OPTIONS[@]}" \
        "$SOURCE/$DIR/" \
        "$DEST/$DIR/" \
        || fail "rsync失敗: $DIR"
done

log "===== 暗号化ファイル照合 ====="

for FILE in "${REQUIRED_FILES[@]}"
do
    SRC_HASH=$(sha256sum < "$SOURCE/$FILE")
    DST_HASH=$(sha256sum < "$DEST/$FILE")

    [ "$SRC_HASH" = "$DST_HASH" ] \
        || fail "SHA256不一致: $FILE"

    [ "$(stat -c '%a' "$DEST/$FILE")" = "600" ] \
        || fail "複製先ファイル権限異常: $FILE"

    log "SHA256 OK: $FILE"
done

[ "$(findmnt -n -o UUID --mountpoint "$MOUNT")" \
    = "$EXPECTED_UUID" ] \
    || fail "複製後のマウント異常"

sync -f "$DEST" || fail "ディスク同期失敗"

MARKER=$(mktemp "$STATE/.replicated.XXXXXX")

printf '%s\n' "$GENERATION" > "$MARKER"

chmod 600 "$MARKER"

sync -f "$MARKER"

mv -f "$MARKER" "$STATE/replicated"

sync -f "$STATE"

rm -- "$STATE/replicating"

sync -f "$STATE"

log "複製完了世代: $GENERATION"

log "SSD複製正常終了"

df -h "$MOUNT"

log "===== SSD複製完了 ====="

exit 0
