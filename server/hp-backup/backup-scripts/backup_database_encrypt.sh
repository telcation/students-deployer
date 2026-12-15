#!/bin/bash

set -euo pipefail
umask 077

BASE="/home/appuser"
SOURCE="${BACKUP_DB_DIR:-$BASE/backup-work/database_backup}"
PUBLIC_KEY="$BASE/backup-config/hp-backup.pub"
DEST_DIR="$BASE/backup-work/database_encrypted"
DEST_FILE="$DEST_DIR/database_backup.tar.gz.age"

echo "===== DBバックアップ暗号化開始 ====="

if [ ! -s "$PUBLIC_KEY" ]; then
    echo "ERROR: 公開鍵が存在しません" >&2
    exit 1
fi

for TYPE in sqlite h2
do
    if [ ! -d "$SOURCE/$TYPE" ]; then
        echo "ERROR: $TYPE ディレクトリが存在しません" >&2
        exit 1
    fi
done

SQLITE_COUNT=$(find "$SOURCE/sqlite" -type f | wc -l)
H2_COUNT=$(find "$SOURCE/h2" -type f | wc -l)
TOTAL=$((SQLITE_COUNT + H2_COUNT))

echo "SQLite: $SQLITE_COUNT 件"
echo "H2: $H2_COUNT 件"
echo "合計: $TOTAL 件"

if [ "$TOTAL" -eq 0 ]; then
    echo "ERROR: DBバックアップが存在しません" >&2
    exit 1
fi

INVALID=$(find "$SOURCE" \
    ! -type d ! -type f -print -quit)

if [ -n "$INVALID" ]; then
    echo "ERROR: 不正なファイル形式: $INVALID" >&2
    exit 1
fi

INVALID=$(find "$SOURCE" \
    -type f ! -perm 0600 -print -quit)

if [ -n "$INVALID" ]; then
    echo "ERROR: ファイル権限異常: $INVALID" >&2
    exit 1
fi

INVALID=$(find "$SOURCE" \
    -type d ! -perm 0700 -print -quit)

if [ -n "$INVALID" ]; then
    echo "ERROR: ディレクトリ権限異常: $INVALID" >&2
    exit 1
fi

INVALID=$(find "$SOURCE" \
    ! -user appuser -print -quit)

if [ -n "$INVALID" ]; then
    echo "ERROR: 所有者異常: $INVALID" >&2
    exit 1
fi

if [ "${1:-}" = "--dry-run" ]; then
    echo "DRY RUN: 暗号化処理は実行していません"
    exit 0
fi

mkdir -p "$DEST_DIR"
chmod 700 "$DEST_DIR"

TEMP_FILE=$(mktemp "$DEST_DIR/.database.XXXXXX.age")

trap 'rm -f -- "$TEMP_FILE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

tar -C "$SOURCE" -czf - sqlite h2 \
    | age -R "$PUBLIC_KEY" > "$TEMP_FILE"

if [ ! -s "$TEMP_FILE" ]; then
    echo "ERROR: 暗号化ファイルが空です" >&2
    exit 1
fi

chmod 600 "$TEMP_FILE"

sync -f "$TEMP_FILE"

mv -f -- "$TEMP_FILE" "$DEST_FILE"

sync -f "$DEST_DIR"

echo "保存先: $DEST_FILE"

ls -lh "$DEST_FILE"

sha256sum "$DEST_FILE"

echo "===== DBバックアップ暗号化正常終了 ====="
