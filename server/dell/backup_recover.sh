#!/bin/bash

set -euo pipefail
umask 077

STATE="$HOME/backup-state"
SOURCE="$HOME/backups/telcation"
LOG_DIR="$HOME/logs"
MANIFEST="$STATE/sha256sum.txt"

ACTION="${1:-}"
GENERATION="${2:-}"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

log() {
    printf '[%s] %s\n' \
        "$(date '+%F %T')" "$*" \
        | tee -a "$LOG_DIR/backup_recover.log"
}

[ "$(whoami)" = "ksk" ] || exit 1
# 名前は 2026年12月29日に backup-server-new から backup-server に変えた。古い名前も通すのは、
# 変更の前の控えから戻した機械でも動くようにするため
case "$(hostname)" in backup-server|backup-server-new) ;; *) exit 1 ;; esac

[ -d "$STATE" ] && [ ! -L "$STATE" ] \
    || fail "状態管理領域異常"

[ "$(stat -c '%a' "$STATE")" = "700" ] \
    || fail "状態管理領域権限異常"

exec 8>"$LOG_DIR/backup_transaction.lock"

flock -n 8 \
    || fail "共通バックアップロック取得失敗"

exec 9>"$LOG_DIR/backup_to_ssd.lock"

flock -n 9 \
    || fail "SSD複製ロック取得失敗"

exists() {
    [ -e "$STATE/$1" ] || [ -L "$STATE/$1" ]
}

check_marker() {
    local NAME="$1"

    [ -f "$STATE/$NAME" ] \
        && [ ! -L "$STATE/$NAME" ] \
        || fail "マーカー異常: $NAME"

    [ "$(stat -c '%a' "$STATE/$NAME")" = "600" ] \
        || fail "マーカー権限異常: $NAME"

    [ "$(cat "$STATE/$NAME")" = "$GENERATION" ] \
        || fail "世代ID不一致: $NAME"
}

check_generation() {
    [ "$#" -eq 2 ] \
        || fail "世代IDを指定してください"

    [[ "$GENERATION" =~ ^[0-9]{8}T[0-9]{6}-[a-zA-Z0-9]+$ ]] \
        || fail "世代ID異常"
}

check_manifest() {

    [ -d "$SOURCE" ] && [ ! -L "$SOURCE" ] \
        || fail "バックアップ保存先異常"

    [ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] \
        || fail "マニフェスト異常"

    [ "$(stat -c '%a' "$MANIFEST")" = "600" ] \
        || fail "マニフェスト権限異常"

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
        [ -d "$SOURCE/$DIR" ] \
            && [ ! -L "$SOURCE/$DIR" ] \
            || fail "必要ディレクトリ異常: $DIR"
    done

    for FILE in "${REQUIRED_FILES[@]}"
    do
        [ -f "$SOURCE/$FILE" ] \
            && [ ! -L "$SOURCE/$FILE" ] \
            && [ -s "$SOURCE/$FILE" ] \
            || fail "暗号化ファイル異常: $FILE"

        [ "$(stat -c '%a' "$SOURCE/$FILE")" = "600" ] \
            || fail "暗号化ファイル権限異常: $FILE"
    done

    TEMP=$(mktemp "$STATE/.recovery-check.XXXXXX")

    trap 'rm -f -- "$TEMP"' EXIT

    (
        cd "$SOURCE"
        sha256sum -- "${REQUIRED_FILES[@]}"
    ) > "$TEMP"

    cmp -s "$TEMP" "$MANIFEST" \
        || fail "SHA256マニフェスト不一致"

    rm -- "$TEMP"

    trap - EXIT

    log "OK: 一次バックアップSHA256検証完了"
}

case "$ACTION" in

    status)

        [ "$#" -eq 1 ] || fail "引数異常"

        echo "===== バックアップ状態 ====="

        for NAME in incoming ready replicating replicated
        do
            if exists "$NAME"; then
                [ -f "$STATE/$NAME" ] \
                    && [ ! -L "$STATE/$NAME" ] \
                    || fail "マーカー異常: $NAME"

                [ "$(stat -c '%a' "$STATE/$NAME")" = "600" ] \
                    || fail "マーカー権限異常: $NAME"

                VALUE=$(cat "$STATE/$NAME")

                [[ "$VALUE" =~ ^[0-9]{8}T[0-9]{6}-[a-zA-Z0-9]+$ ]] \
                    || fail "マーカー世代ID異常: $NAME"

                printf '%-15s %s\n' \
                    "$NAME" "$VALUE"
            else
                printf '%-15s %s\n' \
                    "$NAME" "なし"
            fi
        done

        if exists sha256sum.txt; then
            [ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] \
                || fail "マニフェスト異常"

            [ "$(stat -c '%a' "$MANIFEST")" = "600" ] \
                || fail "マニフェスト権限異常"

            echo "SHA256マニフェスト: あり"
        else
            echo "SHA256マニフェスト: なし"
        fi

        echo "===== 判定 ====="

        if exists incoming && exists replicating; then
            echo "異常: 転送中・複製中が混在"
        elif exists incoming; then
            echo "転送未完了"
        elif exists replicating; then
            echo "SSD複製未完了"
        elif exists ready && exists replicated; then
            if [ "$(cat "$STATE/ready")" \
                = "$(cat "$STATE/replicated")" ] \
                && [ -f "$MANIFEST" ] \
                && [ ! -L "$MANIFEST" ]; then
                echo "マーカー上は複製完了"
            else
                echo "世代不一致またはマニフェスト異常"
            fi
        elif exists ready; then
            echo "一次バックアップ完了・複製未確認"
        elif exists replicated || exists sha256sum.txt; then
            echo "状態管理情報不整合"
        else
            echo "完了登録なし"
        fi
        ;;

    reset-incoming)

        check_generation "$@"

        check_marker incoming

        if exists replicating; then
            fail "SSD複製中マーカーあり"
        fi

        log "転送異常状態解除開始: $GENERATION"

        # 不完全な一次バックアップの完了情報を無効化
        rm -f -- \
            "$STATE/ready" \
            "$STATE/replicated" \
            "$STATE/sha256sum.txt"

        sync -f "$STATE"

        # 最後に転送中マーカーを解除
        rm -- "$STATE/incoming"

        sync -f "$STATE"

        log "OK: 転送異常状態解除完了"
        log "HP側からバックアップを再実行してください"
        ;;

    reset-replicating)

        check_generation "$@"

        check_marker replicating
        check_marker ready

        if exists incoming; then
            fail "HPからの転送中マーカーあり"
        fi

        UUID=$(findmnt -n -o UUID --mountpoint /mnt/backup-copy) \
            || fail "外付けSSD未マウント"

        [ "$UUID" = "3b6044bd-7902-4686-96ef-3652585d88b8" ] \
            || fail "外付けSSDのUUID不一致"

        log "SSD複製異常状態解除開始: $GENERATION"

        check_manifest

        rm -f -- "$STATE/replicated"

        sync -f "$STATE"

        rm -- "$STATE/replicating"

        sync -f "$STATE"

        log "OK: SSD複製異常状態解除完了"

        echo "再実行コマンド:"
        echo "$HOME/scripts/backup_to_ssd_v2.sh $GENERATION"
        ;;

    *)

        echo "使用方法:"
        echo "$0 status"
        echo "$0 reset-incoming 世代ID"
        echo "$0 reset-replicating 世代ID"
        exit 64
        ;;

esac
