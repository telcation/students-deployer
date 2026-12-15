#!/bin/bash

set -euo pipefail
umask 077

BASE="/home/appuser"
PUBLIC_KEY="$BASE/backup-config/hp-backup.pub"
DEST_DIR="$BASE/backup-work/server_config"
DEST_FILE="$DEST_DIR/server_config.tar.gz.age"

TARGETS=(
    etc
    var/spool/cron/crontabs
    home/appuser/.ssh
    home/appuser/.config/systemd/user
    home/appuser/backup-scripts
    home/appuser/backup-config
    home/appuser/backup_to_local.sh
    home/appuser/backup_to_local_v2.sh
    home/appuser/monitor_telcation_f5si.sh
    home/appuser/monitor_dell.sh
    home/appuser/.config/monitor
    usr/local/sbin
    usr/local/lib/notify
)

echo "===== サーバー設定バックアップ開始 ====="

mkdir -p "$DEST_DIR"
chmod 700 "$DEST_DIR"

if [ ! -s "$PUBLIC_KEY" ]; then
    echo "ERROR: 公開鍵が存在しません" >&2
    exit 1
fi

for TARGET in "${TARGETS[@]}"
do
    if ! sudo -n /usr/local/sbin/backup-helper exists "/$TARGET"; then
        echo "ERROR: 対象が存在しません: /$TARGET" >&2
        exit 1
    fi

    echo "対象: /$TARGET"
done

if [ "${1:-}" = "--dry-run" ]; then
    echo "DRY RUN: 暗号化処理は実行していません"
    exit 0
fi

TEMP_FILE=$(mktemp "$DEST_DIR/.server-config.XXXXXX.age")

trap 'rm -f -- "$TEMP_FILE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

sudo -n /usr/local/sbin/backup-helper tar-config \
    --acls \
    --xattrs \
    --numeric-owner \
    -C / \
    -czf - \
    "${TARGETS[@]}" \
    > "$TEMP_FILE"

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

echo "===== サーバー設定バックアップ正常終了 ====="
