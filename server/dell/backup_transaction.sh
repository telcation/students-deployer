#!/bin/bash

set -euo pipefail
umask 077

STATE="$HOME/backup-state"
SOURCE="$HOME/backups/telcation"
LOCK="$HOME/logs/backup_transaction.lock"

ACTION="${1:-}"
GENERATION="${2:-}"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

[[ "$GENERATION" =~ ^[0-9]{8}T[0-9]{6}-[a-zA-Z0-9]+$ ]] \
    || fail "世代ID異常"

[ -d "$STATE" ] && [ ! -L "$STATE" ] \
    || fail "状態管理領域異常"

[ "$(stat -c '%a' "$STATE")" = "700" ] \
    || fail "状態管理領域権限異常"

exec 8>"$LOCK"

flock -n 8 || fail "共通ロック取得失敗"

write_marker() {
    local NAME="$1"
    local TEMP

    TEMP=$(mktemp "$STATE/.marker.XXXXXX")

    printf '%s\n' "$GENERATION" > "$TEMP"

    chmod 600 "$TEMP"

    sync -f "$TEMP"

    mv -fT -- "$TEMP" "$STATE/$NAME"

    sync -f "$STATE"
}

case "$ACTION" in

    begin)

        for NAME in incoming replicating
        do
            [ ! -e "$STATE/$NAME" ] \
                && [ ! -L "$STATE/$NAME" ] \
                || fail "未完了処理あり: $NAME"
        done

        write_marker incoming

        echo "OK: 転送開始 $GENERATION"
        ;;

    finish)

        [ -f "$STATE/incoming" ] \
            && [ ! -L "$STATE/incoming" ] \
            || fail "転送中マーカーなし"

        [ "$(cat "$STATE/incoming")" = "$GENERATION" ] \
            || fail "世代ID不一致"

        REQUIRED_FILES=(
            database_backup/database_backup.tar.gz.age
            secrets/secrets.tar.gz.age
            server_config/server_config.tar.gz.age
            legacy_encrypted/legacy_backup_20261129.tar.gz.age
            tomcat_backup/tomcat_backup.tar.gz.age
        )

        for FILE in "${REQUIRED_FILES[@]}"
        do
            [ -f "$SOURCE/$FILE" ] \
                && [ ! -L "$SOURCE/$FILE" ] \
                && [ -s "$SOURCE/$FILE" ] \
                || fail "暗号化ファイル異常: $FILE"

            [ "$(stat -c '%a' "$SOURCE/$FILE")" = "600" ] \
                || fail "ファイル権限異常: $FILE"
        done

        EXPECTED=$(mktemp "$STATE/.expected.XXXXXX")
        ACTUAL=$(mktemp "$STATE/.actual.XXXXXX")

        trap 'rm -f -- "$EXPECTED" "$ACTUAL"' EXIT

        cat > "$EXPECTED"

        (
            cd "$SOURCE"
            sha256sum -- "${REQUIRED_FILES[@]}"
        ) > "$ACTUAL"

        cmp -s "$EXPECTED" "$ACTUAL" \
            || fail "SHA256マニフェスト不一致"

        sync -f "$SOURCE"

        chmod 600 "$EXPECTED"

        sync -f "$EXPECTED"

        mv -fT -- "$EXPECTED" "$STATE/sha256sum.txt"

        write_marker ready

        rm -- "$STATE/incoming"

        sync -f "$STATE"

        echo "OK: 転送完了 $GENERATION"
        ;;

    *)

        fail "使用方法: $0 begin|finish 世代ID"
        ;;

esac
