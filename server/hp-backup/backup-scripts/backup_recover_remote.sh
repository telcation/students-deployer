#!/usr/bin/env bash

set -euo pipefail
umask 077

BASE="/home/appuser"
REMOTE="ksk@192.168.3.201"
SCRIPT="/home/ksk/scripts/backup_recover.sh"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

[ "$(whoami)" = "appuser" ] \
    || fail "実行ユーザー異常"

[ "$(hostname)" = "server" ] \
    || fail "実行ホスト異常"

ACTION="${1:-}"
GENERATION="${2:-}"

case "$ACTION" in
    status)
        [ "$#" -eq 1 ] \
            || fail "引数異常"
        ;;

    reset-incoming|reset-replicating)
        [ "$#" -eq 2 ] \
            || fail "世代IDが必要"

        [[ "$GENERATION" =~ ^[0-9]{8}T[0-9]{6}-[a-zA-Z0-9]+$ ]] \
            || fail "世代ID形式異常"
        ;;

    *)
        fail "未対応の操作: $ACTION"
        ;;
esac

exec 9>"$BASE/backup_v2.lock"

flock -n 9 \
    || fail "HPバックアップ処理中"

echo "OK: HP排他ロック取得"

SSH=(
    ssh
    -i "$BASE/.ssh/id_backup"
    -o BatchMode=yes
    -o StrictHostKeyChecking=yes
    -o ConnectTimeout=10
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=3
)

if [ "$ACTION" = "status" ]; then

    "${SSH[@]}" "$REMOTE" "$SCRIPT" status

else

    echo "操作: $ACTION"
    echo "対象世代: $GENERATION"

    "${SSH[@]}" "$REMOTE" \
        "$SCRIPT" "$ACTION" "$GENERATION"

fi

echo "OK: Dell側操作正常終了"

