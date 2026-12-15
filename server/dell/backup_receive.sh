#!/bin/bash

set -euo pipefail
umask 077

STATE="$HOME/backup-state"
LOCK="$HOME/logs/backup_transaction.lock"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

GENERATION="${1:-}"

[[ "$GENERATION" =~ ^[0-9]{8}T[0-9]{6}-[a-zA-Z0-9]+$ ]] \
    || fail "世代ID異常"

shift

[ "${1:-}" = "--server" ] \
    || fail "rsyncサーバーモードではありません"

for ARG in "$@"
do
    [ "$ARG" != "--sender" ] \
        || fail "送信モードは禁止"
done

exec 8>"$LOCK"

flock -n 8 || fail "共通ロック取得失敗"

[ -f "$STATE/incoming" ] \
    && [ ! -L "$STATE/incoming" ] \
    || fail "転送中マーカーなし"

[ "$(cat "$STATE/incoming")" = "$GENERATION" ] \
    || fail "世代ID不一致"

BASE="/home/ksk/backups/telcation"

[ -d "$BASE" ] && [ ! -L "$BASE" ] \
    || fail "バックアップ保存先異常"

[ "$(stat -c '%a' "$BASE")" = "700" ] \
    || fail "バックアップ保存先権限異常"

TARGET="${@: -1}"

case "$TARGET" in
    "$BASE/srv_students/"|\
    "$BASE/students_deployer/"|\
    "$BASE/www/"|\
    "$BASE/srv_flask/"|\
    "$BASE/apps/"|\
    "$BASE/recovery_info/"|\
    "$BASE/database_backup/database_backup.tar.gz.age"|\
    "$BASE/secrets/secrets.tar.gz.age"|\
    "$BASE/server_config/server_config.tar.gz.age"|\
    "$BASE/tomcat_backup/tomcat_backup.tar.gz.age")
        ;;
    *)
        fail "許可されていない転送先"
        ;;
esac

RELATIVE="${TARGET#"$BASE/"}"
TOP="${RELATIVE%%/*}"

[ ! -L "$BASE/$TOP" ] \
    || fail "転送先ディレクトリがシンボリックリンク"

if [ -e "$BASE/$TOP" ]; then
    [ -d "$BASE/$TOP" ] \
        || fail "転送先ディレクトリ異常"
fi

[ ! -L "${TARGET%/}" ] \
    || fail "転送先がシンボリックリンク"

/usr/bin/rsync "$@"
