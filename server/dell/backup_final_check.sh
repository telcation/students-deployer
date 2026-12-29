#!/bin/bash
# 本番サーバーの backup_to_local_v2.sh から呼ばれる、バックアップサーバーの最終確認
# （以前は bash -s で本番サーバーから送っていた内容を、固定のスクリプトにしたもの）
set -euo pipefail

[ "$#" -eq 1 ] || { echo "ERROR: 引数の数が違う" >&2; exit 1; }
[[ "$1" =~ ^[0-9]{8}T[0-9]{6}-[0-9a-f]{12}$ ]] || { echo "ERROR: 世代IDの形が違う" >&2; exit 1; }

STATE="$HOME/backup-state"

exec 8>"$HOME/logs/backup_transaction.lock"
flock -n 8

test ! -e "$STATE/incoming"
test ! -e "$STATE/replicating"

test "$(cat "$STATE/ready")" = "$1"
test "$(cat "$STATE/replicated")" = "$1"

echo "OK: 内蔵SSD・外付けSSDの世代一致"
