#!/bin/bash
# 本番サーバーの backup_to_local_v2.sh から呼ばれる、バックアップサーバーの事前確認
# （以前は bash -s で本番サーバーから送っていた内容を、固定のスクリプトにしたもの）
set -euo pipefail

[ "$#" -eq 2 ] || { echo "ERROR: 引数の数が違う" >&2; exit 1; }
[[ "$1" =~ ^[0-9a-f]{64}$ ]] || { echo "ERROR: ハッシュ1の形が違う" >&2; exit 1; }
[[ "$2" =~ ^[0-9a-f]{64}$ ]] || { echo "ERROR: ハッシュ2の形が違う" >&2; exit 1; }

# 名前は 2026年12月29日に backup-server-new から backup-server に変えた。古い名前も通すのは、
# 変更の前の控えから戻した機械でも動くようにするため
case "$(hostname)" in backup-server|backup-server-new) ;; *) echo "ERROR: バックアップサーバーではない（$(hostname)）" >&2; exit 1 ;; esac
test "$(whoami)" = "ksk"

STATE="$HOME/backup-state"
DEST="$HOME/backups/telcation"

exec 8>"$HOME/logs/backup_transaction.lock"
flock -n 8

test -d "$STATE"
test ! -L "$STATE"

for NAME in incoming replicating
do
    test ! -e "$STATE/$NAME"
    test ! -L "$STATE/$NAME"
done

test -d "$DEST"
test ! -L "$DEST"
test "$(stat -c '%a' "$DEST")" = "700"

HASH=$(sha256sum < "$HOME/backup-config/rsync-filter.txt")
test "${HASH%% *}" = "$1"

HASH=$(sha256sum < "$DEST/legacy_encrypted/legacy_backup_20261129.tar.gz.age")
test "${HASH%% *}" = "$2"

UUID=$(findmnt -n -o UUID --mountpoint /mnt/backup-copy)

test "$UUID" = "3b6044bd-7902-4686-96ef-3652585d88b8"

test -x "$HOME/scripts/backup_transaction.sh"
test -x "$HOME/scripts/backup_receive.sh"
test -x "$HOME/scripts/backup_to_ssd_v2.sh"
test -x "$HOME/scripts/backup_final_check.sh"

echo "OK: バックアップサーバー事前確認"
