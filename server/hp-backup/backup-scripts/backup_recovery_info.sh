#!/bin/bash

set -euo pipefail
umask 077

BASE="/home/appuser/backup-work"
DEST="$BASE/recovery_info"
WORK=$(mktemp -d "$BASE/.recovery-info.XXXXXX")

trap 'rm -rf -- "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "===== 復旧用環境情報の取得開始 ====="

date --iso-8601=seconds > "$WORK/backup_date.txt"

{
    cat /etc/os-release
    echo
    uname -a
} > "$WORK/os_info.txt"

{
    lscpu
    echo
    free -h
} > "$WORK/hardware_info.txt"

lsblk -o NAME,SIZE,TYPE,FSTYPE,UUID,MOUNTPOINTS \
    > "$WORK/disk_info.txt"

dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' \
    > "$WORK/apt_packages.tsv"

apt-mark showmanual > "$WORK/apt_manual.txt"

snap list > "$WORK/snap_packages.txt"

{
    for CMD in python3 python3.12 python3.13 python3.14
    do
        if command -v "$CMD" >/dev/null 2>&1; then
            command -v "$CMD"
            "$CMD" --version
        fi
    done
} > "$WORK/python_versions.txt" 2>&1

{
    java -version
    echo
    update-alternatives --list java
    echo
    ls -l /usr/lib/jvm/
} > "$WORK/java_versions.txt" 2>&1

systemctl list-unit-files \
    --type=service --no-pager \
    > "$WORK/systemd_services.txt"

systemctl list-units \
    --type=service --state=running --no-pager \
    > "$WORK/running_services.txt"

sudo -n /usr/local/sbin/backup-helper ports > "$WORK/listening_ports.txt"

id appuser > "$WORK/user_info.txt"

{
    ip -br address
    echo
    ip route
} > "$WORK/network_info.txt"

mkdir -p "$DEST"
chmod 700 "$DEST"

for FILE in "$WORK"/*
do
    chmod 600 "$FILE"
    mv -f -- "$FILE" "$DEST/"
done

sync -f "$DEST"

echo "保存先: $DEST"
ls -lh "$DEST"

echo "===== 復旧用環境情報の取得完了 ====="
