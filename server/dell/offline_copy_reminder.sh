#!/bin/bash
# 毎月第1土曜の昼に、オフラインのコピーを LINE（講師通知）で知らせる
# 送り方: NotificationAPI 経由。API に届かないときだけ LINE に直接送る（/usr/local/lib/notify/notify.sh）。
# 12月13日: 通知を NotificationAPI 経由にした。
# cron: 45 11 1-7 * *（土曜の判定はこのスクリプトで行う）
# 試験: offline_copy_reminder.sh --test（日付を問わず【試験】付きで送る）
set -u
LOG=/home/ksk/logs/offline_copy_reminder.log
PREFIX=""
if [ "${1:-}" = "--test" ]; then
    PREFIX="【試験】"
else
    [ "$(date +%u)" = 6 ] || exit 0
    [ "$(date +%-d)" -le 7 ] || exit 0
fi
. /home/ksk/.config/monitor/line.env || exit 1
. /usr/local/lib/notify/notify.sh || exit 1
MSG="${PREFIX}【オフラインのコピー】今日の昼は毎月のオフラインのコピーの日です。
1. OFFLINE-BK をバックアップサーバー（Mac mini）の本体の空いている USB のポートにつなぐ（ハブにはつながない）
2. バックアップサーバー（ssh backup）で /home/ksk/scripts/offline_copy.sh を実行（途中で sudo のパスワード。バックアップや restic の最中なら終わるまで待つ）
3. 「===== 完了」と「SSD を取り外して大丈夫です。」が出たら、SSD を外してバックアップサーバーとは別の場所に保管
NG のときは /home/ksk/logs/offline_copy.log を確認（手順書02）"
if notify_send "$MSG"; then
    printf '%s %s送信 済み（%s、API %s）\n' "$(date '+%F %T')" "$PREFIX" "$NOTIFY_PATH" "${NOTIFY_API_CODE:-なし}" >> "$LOG"
    exit 0
fi
printf '%s %s送信 失敗（API %s、直接も失敗）\n' "$(date '+%F %T')" "$PREFIX" "${NOTIFY_API_CODE:-なし}" >> "$LOG"
exit 1
