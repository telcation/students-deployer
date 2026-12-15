#!/bin/bash

set -euo pipefail
umask 077

BASE="/home/appuser"

PUBLIC_KEY="$BASE/backup-config/hp-backup.pub"

EXPECTED_KEY_HASH="e827c470806436d78802be6717f47653f7e87bdcf416fe39f906dd0929556cce"

DEST_DIR="$BASE/backup-work/tomcat_backup"
DEST_FILE="$DEST_DIR/tomcat_backup.tar.gz.age"

DEV_DB="$BASE/Jewelry-Production-Management/data/jewelry_db.mv.db"

TARGETS=(
    var/lib/tomcat10
    home/appuser/Jewelry-Production-Management
    home/appuser/war_build
)

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

check_unused() {
    local RESULT=0
    local OUTPUT

    OUTPUT=$(sudo -n /usr/local/sbin/backup-helper fuser "$DEV_DB" 2>&1) || RESULT=$?

    if [ "$RESULT" -ne 1 ] || [ -n "$OUTPUT" ]; then
        fail "開発環境DBの未使用状態を確認できません"
    fi
}

case "${1:-}" in
    --dry-run) DRY_RUN=1 ;;
    "") DRY_RUN=0 ;;
    *) exit 64 ;;
esac

echo "===== Tomcat関連バックアップ ====="

# 公開鍵確認
[ -s "$PUBLIC_KEY" ] || fail "公開鍵なし"

ACTUAL_KEY_HASH=$(sha256sum < "$PUBLIC_KEY")
ACTUAL_KEY_HASH=${ACTUAL_KEY_HASH%% *}

[ "$ACTUAL_KEY_HASH" = "$EXPECTED_KEY_HASH" ] \
    || fail "公開鍵SHA256不一致"

# バックアップ対象確認
for TARGET in "${TARGETS[@]}"
do
    sudo -n /usr/local/sbin/backup-helper isdir "/$TARGET" \
        || fail "対象なし: /$TARGET"

    echo "対象: /$TARGET"
done

[ -f "$DEV_DB" ] && [ ! -L "$DEV_DB" ] \
    || fail "開発環境DB異常"

check_runtime_data() {
    local UNEXPECTED

    UNEXPECTED=$(sudo -n /usr/local/sbin/backup-helper find-tomcat-data \
        -mindepth 1 \
        ! -path '/var/lib/tomcat10/data/jewelry_db.mv.db' \
        -print)

    [ -z "$UNEXPECTED" ] \
        || fail "Tomcatに未登録データがあります"

    sudo -n /usr/local/sbin/backup-helper isfile /var/lib/tomcat10/data/jewelry_db.mv.db \
        || fail "Tomcat稼働環境DBなし"

    sudo -n /usr/local/sbin/backup-helper notlink /var/lib/tomcat10/data/jewelry_db.mv.db \
        || fail "Tomcat稼働環境DBがシンボリックリンク"

    echo "OK: Tomcat稼働環境データ確認"
}

check_runtime_data

check_unused

HASH_BEFORE=$(sha256sum < "$DEV_DB")

echo "OK: 開発環境DB未使用"

echo "除外: Tomcat稼働環境のdataディレクトリ"
echo "除外: Tomcatのlogs・workリンク"

if [ "$DRY_RUN" -eq 1 ]; then
    echo "OK: ドライラン完了"
    exit 0
fi

install -d -m 700 "$DEST_DIR"

TEMP_FILE=$(mktemp "$DEST_DIR/.tomcat.XXXXXX.age")

trap 'rm -f -- "$TEMP_FILE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 暗号化アーカイブ作成
sudo -n /usr/local/sbin/backup-helper tar-tomcat \
    --acls \
    --xattrs \
    --numeric-owner \
    --exclude='var/lib/tomcat10/data' \
    --exclude='var/lib/tomcat10/logs' \
    --exclude='var/lib/tomcat10/work' \
    --exclude='*.lock.db' \
    -C / \
    -czf - \
    "${TARGETS[@]}" \
    > "$TEMP_FILE"

[ -s "$TEMP_FILE" ] \
    || fail "暗号化ファイルが空です"

# 開発環境DBの再確認
check_runtime_data
check_unused

HASH_AFTER=$(sha256sum < "$DEV_DB")

[ "$HASH_BEFORE" = "$HASH_AFTER" ] \
    || fail "バックアップ中に開発環境DBが変化しました"

chmod 600 "$TEMP_FILE"

sync -f "$TEMP_FILE"

mv -f "$TEMP_FILE" "$DEST_FILE"

sync -f "$DEST_DIR"

echo "===== 作成結果 ====="

ls -lh "$DEST_FILE"

sha256sum "$DEST_FILE"

echo "OK: Tomcat関連暗号化バックアップ完了"

exit 0
