#!/bin/bash

set -euo pipefail
umask 077

export PATH=/usr/local/bin:/usr/bin:/bin

BASE="/home/appuser"
SCRIPTS="$BASE/backup-scripts"
CONFIG="$BASE/backup-config"
WORK="$BASE/backup-work"
LOG="$BASE/backup_v2.log"

REMOTE="ksk@192.168.3.201"
DEST="/home/ksk/backups/telcation"
REMOTE_SCRIPTS="/home/ksk/scripts"

FILTER="$CONFIG/rsync-filter.txt"
PUBLIC_KEY="$CONFIG/hp-backup.pub"

KEY_HASH="e827c470806436d78802be6717f47653f7e87bdcf416fe39f906dd0929556cce"
LEGACY_HASH="2813f4648e0be63f06ad4a150bd16df33a898848814778076bdd5f542c817dca"

SSH_CMD="ssh -i $BASE/.ssh/id_backup"
SSH_CMD+=" -o BatchMode=yes"
SSH_CMD+=" -o StrictHostKeyChecking=yes"
SSH_CMD+=" -o ConnectTimeout=10"
SSH_CMD+=" -o ServerAliveInterval=15"
SSH_CMD+=" -o ServerAliveCountMax=3"

GENERATION="$(date +%Y%m%dT%H%M%S)-$(openssl rand -hex 6)"

H2_CACHE="$WORK/h2_weekly"
H2_TAKEN="$WORK/h2_weekly.taken_at"

STAGE="初期確認"
RUN_DIR=""
DRY_RUN=0
ALLOW_SERVICE_STOP=0
DAILY=0
MODE="未確定"

# --daily: サービスを停止しない日次モード（SQLiteは取得、H2は直近の週次コピーを使用）
[ "$#" -le 2 ] || { echo "ERROR: 引数が多すぎます"; exit 1; }

for ARG in "$@"
do
    case "$ARG" in
        --dry-run) DRY_RUN=1 ;;
        --allow-service-stop) ALLOW_SERVICE_STOP=1 ;;
        --daily) DAILY=1 ;;
        *) echo "ERROR: 不正な引数"; exit 1 ;;
    esac
done

[ "$DAILY" -eq 1 ] && [ "$ALLOW_SERVICE_STOP" -eq 1 ] \
    && { echo "ERROR: --daily と --allow-service-stop は併用不可"; exit 1; }

[ "$(whoami)" = "appuser" ] || exit 1
[ "$(hostname)" = "server" ] || exit 1

exec >> "$LOG" 2>&1

log() {
    printf '[%s] %s\n' \
        "$(date '+%F %T')" "$*"
}

fail() {
    log "ERROR: $*"
    exit 1
}

remote() {
    $SSH_CMD "$REMOTE" "$@"
}

exec 9>"$BASE/backup_v2.lock"

flock -n 9 || fail "バックアップ実行中"

# 日次モードはサービスを停止しないため時間帯の制限なし
if [ "$DRY_RUN" -eq 0 ] && [ "$ALLOW_SERVICE_STOP" -eq 0 ] && [ "$DAILY" -eq 0 ]; then
    [ "$(TZ=Asia/Tokyo date +%u-%H)" = "6-02" ] \
        || fail "定期バックアップ許可時間外"
fi

finish() {
    local RC=$?

    trap - EXIT
    set +e

    if [ -n "$RUN_DIR" ] \
        && [[ "$RUN_DIR" == "$WORK"/.generation.* ]] \
        && [ -d "$RUN_DIR" ] \
        && [ ! -L "$RUN_DIR" ]; then

        rm -rf -- "$RUN_DIR"

        if [ "$?" -ne 0 ]; then
            log "ERROR: 作業領域削除失敗"
            RC=1
        fi
    fi

    if [ "$RC" -eq 0 ]; then
        log "===== バックアップ正常終了 ====="
        SUBJECT="HPバックアップ成功"
    else
        log "===== バックアップ異常終了 ====="
        SUBJECT="HPバックアップ失敗"
    fi

    # 日次の成功は通知しない（失敗は通知する）
    if [ "$DRY_RUN" -eq 0 ] && ! { [ "$DAILY" -eq 1 ] && [ "$RC" -eq 0 ]; }; then
        python3 "$SCRIPTS/backup_notify.py" \
            --subject "$SUBJECT" \
            --message "世代: $GENERATION
モード: $MODE
工程: $STAGE
終了コード: $RC" \
            || log "WARNING: LINE通知要求失敗"
    fi

    exit "$RC"
}

trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$DAILY" -eq 1 ]; then
    MODE="日次"
else
    MODE="週次"
fi

log "===== バックアップ開始（$MODE） ====="
log "世代ID: $GENERATION"

# ----------------------------
# 1. 事前確認
# ----------------------------

STAGE="事前確認"

[ -f "$PUBLIC_KEY" ] && [ ! -L "$PUBLIC_KEY" ] \
    || fail "公開鍵異常"

ACTUAL_HASH=$(sha256sum < "$PUBLIC_KEY")
ACTUAL_HASH=${ACTUAL_HASH%% *}

[ "$ACTUAL_HASH" = "$KEY_HASH" ] \
    || fail "公開鍵SHA256不一致"

[ -f "$FILTER" ] && [ ! -L "$FILTER" ] \
    || fail "除外設定異常"

[ "$(stat -c '%a' "$FILTER")" = "600" ] \
    || fail "除外設定権限異常"

FILTER_HASH=$(sha256sum < "$FILTER")
FILTER_HASH=${FILTER_HASH%% *}

SRC_DIRS=(
    /srv/students
    "$BASE/students_deployer"
    /var/www
    /srv/flask
    "$BASE/apps"
)

DST_DIRS=(
    srv_students
    students_deployer
    www
    srv_flask
    apps
)

for DIR in "${SRC_DIRS[@]}"
do
    [ -d "$DIR" ] && [ ! -L "$DIR" ] \
        || fail "転送元異常: $DIR"
done

sudo -n /usr/local/sbin/backup-helper check || fail "sudo実行不可"

if [ "$DAILY" -eq 1 ]; then
    [ -d "$H2_CACHE" ] && [ ! -L "$H2_CACHE" ] \
        && [ "$(stat -c '%a' "$H2_CACHE")" = "700" ] \
        || fail "H2週次コピーなし（先に週次を実行）"
    [ -s "$H2_TAKEN" ] && [ ! -L "$H2_TAKEN" ] \
        || fail "H2週次コピーの取得日時なし"
    log "H2週次コピー: $(cat "$H2_TAKEN")"
fi

remote "$REMOTE_SCRIPTS/backup_precheck.sh" "$FILTER_HASH" "$LEGACY_HASH"

STAGE="DB・機密ファイル事前検査"
log "$STAGE"

python3 "$SCRIPTS/backup_preflight.py" \
    || fail "DB・機密ファイル事前検査失敗"

log "OK: 事前確認完了"

if [ "$DRY_RUN" -eq 1 ]; then
    STAGE="ドライラン完了"
    log "OK: ドライラン事前確認完了"
    exit 0
fi

# ----------------------------
# 2. DB世代別作業領域
# ----------------------------

STAGE="DB作業領域作成"

RUN_DIR=$(mktemp -d "$WORK/.generation.XXXXXX")

export BACKUP_DB_DIR="$RUN_DIR/database_backup"

mkdir -m 700 "$BACKUP_DB_DIR"

# ----------------------------
# 3. 個別バックアップ生成
# ----------------------------

STAGE="SQLiteバックアップ"
log "$STAGE"
python3 "$SCRIPTS/backup_sqlite.py"

if [ "$DAILY" -eq 1 ]; then
    # 日次: サービスを止めず、直近の週次で取得したH2コピーを使う
    STAGE="H2週次コピー読込"
    log "$STAGE"

    mkdir -m 700 "$BACKUP_DB_DIR/h2"
    cp -a -- "$H2_CACHE/." "$BACKUP_DB_DIR/h2/"

    [ "$(find "$BACKUP_DB_DIR/h2" -type f | wc -l)" -gt 0 ] \
        || fail "H2週次コピーが空"
else
    STAGE="H2停止許可時間確認"

    if [ "$ALLOW_SERVICE_STOP" -ne 1 ]; then
        [ "$(TZ=Asia/Tokyo date +%u-%H)" = "6-02" ] \
            || fail "H2サービス停止許可時間外"
    fi

    STAGE="H2バックアップ"
    log "$STAGE"
    python3 "$SCRIPTS/backup_h2.py"

    # 日次で使うH2コピーを更新（作業領域の外に保持。HP内のみ、700/600）
    STAGE="H2週次コピー更新"
    log "$STAGE"

    NEW_CACHE=$(mktemp -d "$WORK/.h2_weekly.XXXXXX")
    cp -a -- "$BACKUP_DB_DIR/h2/." "$NEW_CACHE/"

    if [ -d "$H2_CACHE" ] && [ ! -L "$H2_CACHE" ]; then
        rm -rf -- "$H2_CACHE"
    fi

    mv -T -- "$NEW_CACHE" "$H2_CACHE"
    TZ=Asia/Tokyo date -Is > "$H2_TAKEN"
    chmod 600 "$H2_TAKEN"
fi

STAGE="DB暗号化"
log "$STAGE"
bash "$SCRIPTS/backup_database_encrypt.sh"

STAGE="機密情報暗号化"
log "$STAGE"
python3 "$SCRIPTS/backup_secrets.py"

STAGE="Tomcatバックアップ"
log "$STAGE"
bash "$SCRIPTS/backup_tomcat.sh"

STAGE="サーバー設定暗号化"
log "$STAGE"
bash "$SCRIPTS/backup_server_config.sh"

STAGE="復旧用情報収集"
log "$STAGE"
bash "$SCRIPTS/backup_recovery_info.sh"

# 復元時にH2の取得日時が分かるよう記録する
install -m 600 -- "$H2_TAKEN" "$WORK/recovery_info/h2_snapshot_taken_at.txt"
printf '%s\n' "$MODE" > "$WORK/recovery_info/backup_mode.txt"
chmod 600 "$WORK/recovery_info/backup_mode.txt"

# ----------------------------
# 4. SHA256マニフェスト生成
# ----------------------------

STAGE="SHA256マニフェスト生成"

ARCHIVE_SRC=(
    "$WORK/database_encrypted/database_backup.tar.gz.age"
    "$WORK/secrets/secrets.tar.gz.age"
    "$WORK/server_config/server_config.tar.gz.age"
    "$WORK/tomcat_backup/tomcat_backup.tar.gz.age"
)

ARCHIVE_DST=(
    database_backup/database_backup.tar.gz.age
    secrets/secrets.tar.gz.age
    server_config/server_config.tar.gz.age
    tomcat_backup/tomcat_backup.tar.gz.age
)

MANIFEST="$RUN_DIR/sha256sum.txt"

: > "$MANIFEST"

for INDEX in "${!ARCHIVE_SRC[@]}"
do
    FILE="${ARCHIVE_SRC[$INDEX]}"

    [ -f "$FILE" ] && [ ! -L "$FILE" ] \
        && [ -s "$FILE" ] \
        || fail "暗号化ファイル異常: $FILE"

    [ "$(stat -c '%a' "$FILE")" = "600" ] \
        || fail "暗号化ファイル権限異常"

    HASH=$(sha256sum < "$FILE")
    HASH=${HASH%% *}

    if [ "$INDEX" -eq 3 ]; then
        printf '%s  %s\n' \
            "$LEGACY_HASH" \
            "legacy_encrypted/legacy_backup_20261129.tar.gz.age" \
            >> "$MANIFEST"
    fi

    printf '%s  %s\n' \
        "$HASH" "${ARCHIVE_DST[$INDEX]}" \
        >> "$MANIFEST"
done

cat "$MANIFEST"

# ----------------------------
# 5. Dell転送開始
# ----------------------------

STAGE="Dell転送開始登録"

remote "$REMOTE_SCRIPTS/backup_transaction.sh" \
    begin "$GENERATION"

RECEIVER="$REMOTE_SCRIPTS/backup_receive.sh $GENERATION"

# ----------------------------
# 6. 通常ファイル転送
# ----------------------------

for INDEX in "${!SRC_DIRS[@]}"
do
    STAGE="通常ファイル転送: ${DST_DIRS[$INDEX]}"

    log "$STAGE"

    # --delete: HP で消したファイルを Dell の一次からも消す（2026-12-15 から。それまでは残り続けていた）
    # --max-delete: 1回に200件を超えて消すことになったら止める（HP のフォルダーが誤って空になったときの歯止め）
    rsync -aH \
        --no-owner --no-group \
        --delete --max-delete=200 \
        --timeout=300 \
        --stats \
        --filter="merge $FILTER" \
        -e "$SSH_CMD" \
        --rsync-path="$RECEIVER" \
        "${SRC_DIRS[$INDEX]}/" \
        "$REMOTE:$DEST/${DST_DIRS[$INDEX]}/"
done

# ----------------------------
# 7. 暗号化ファイル転送
# ----------------------------

for INDEX in "${!ARCHIVE_SRC[@]}"
do
    STAGE="暗号化ファイル転送: ${ARCHIVE_DST[$INDEX]}"

    log "$STAGE"

    rsync -a \
        --no-owner --no-group \
        --chmod=F600 \
        --timeout=300 \
        -e "$SSH_CMD" \
        --rsync-path="$RECEIVER" \
        "${ARCHIVE_SRC[$INDEX]}" \
        "$REMOTE:$DEST/${ARCHIVE_DST[$INDEX]}"
done

# ----------------------------
# 8. 復旧用情報転送
# ----------------------------

STAGE="復旧用情報転送"

rsync -aH \
    --no-owner --no-group \
    --chmod=D700,F600 \
    --timeout=300 \
    -e "$SSH_CMD" \
    --rsync-path="$RECEIVER" \
    "$WORK/recovery_info/" \
    "$REMOTE:$DEST/recovery_info/"

# ----------------------------
# 9. Dell転送完了登録
# ----------------------------

STAGE="Dell転送完了・SHA256検証"

remote "$REMOTE_SCRIPTS/backup_transaction.sh" \
    finish "$GENERATION" < "$MANIFEST"

# ----------------------------
# 10. 外付けSSD複製
# ----------------------------

STAGE="外付けSSD複製事前確認"

remote "$REMOTE_SCRIPTS/backup_to_ssd_v2.sh" \
    --dry-run "$GENERATION"

STAGE="外付けSSD複製"

remote "$REMOTE_SCRIPTS/backup_to_ssd_v2.sh" \
    "$GENERATION"

# ----------------------------
# 11. 最終状態確認
# ----------------------------

STAGE="最終状態確認"

remote "$REMOTE_SCRIPTS/backup_final_check.sh" "$GENERATION"

STAGE="全工程完了"

exit 0
