#!/usr/bin/env bash
# 月次ランタイム更新（本番サーバー・バックアップサーバー共通）
#   - Python（deadsnakes）: 3.12以上の最新安定版が未導入なら導入（python3.X と python3.X-venv）
#   - Java LTS（Adoptium Temurin）: 17以上の最新LTSが未導入なら導入（17, 21, 25, 29 ... は4版ごと）
#   - 導入済みの python3.X / temurin-NN-jdk に更新があれば適用（パッチ更新）
#   - 既定（/usr/bin/python3、update-alternatives の java）は変更しない。切替は手動
#   - 結果をLINEに通知（NotificationAPI）
# 配置: /usr/local/sbin/runtime_update.sh（700 root）
# 設定: /etc/runtime-update/env（600 root）に NOTIFICATION_BASE_URL / NOTIFICATION_API_KEY / NOTIFY_LINE_TARGETS
# 使い方: runtime_update.sh [--dry-run]
set -euo pipefail
umask 022
export LC_ALL=C   # apt-cache の出力（Candidate: など）を英語に固定する

ENV_FILE=/etc/runtime-update/env
LOG=/var/log/runtime-update.log
PY_MIN_MINOR=12
JAVA_MIN_LTS=17

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

[ "$(id -u)" = 0 ] || { echo "ERROR: root で実行してください" >&2; exit 1; }

exec >>"$LOG" 2>&1
log() { printf '%s %s\n' "$(date -Is)" "$*"; }

if [ -f "$ENV_FILE" ] && [ "$(stat -c %a "$ENV_FILE")" = 600 ]; then
  # shellcheck disable=SC1090
  . "$ENV_FILE"
fi

notify() {
  [ -n "${NOTIFICATION_API_KEY:-}" ] || { log "WARN 通知未設定"; return 0; }
  local body code
  body=$(MSG="$1" TGT="${NOTIFY_LINE_TARGETS:-group}" python3 -c '
import json, os
print(json.dumps({"message": os.environ["MSG"][:5000], "line": True, "email": False,
                  "line_targets": os.environ["TGT"].split(",")}, ensure_ascii=False))')
  code=$(printf 'header = "X-API-Key: %s"\n' "$NOTIFICATION_API_KEY" |
    curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --config - \
      -H 'Content-Type: application/json' --data-binary "$body" \
      "${NOTIFICATION_BASE_URL:-https://telcation.com/notification}/api/notify") || code=000
  [ "$code" = 202 ] || log "WARN 通知失敗 HTTP $code"
}

HOST=$(hostname)
REPORT=()
FAILED=0
add() { REPORT+=("$1"); log "$1"; }

on_error() {
  trap - ERR
  log "ERROR 予期しない終了（行 $1）"
  notify "【ランタイム更新 失敗】$HOST 行 $1 で停止。/var/log/runtime-update.log を確認"
  exit 1
}
trap 'on_error $LINENO' ERR

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef)

is_installed() { [ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" = "install ok installed" ]; }
inst_ver()     { dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true; }
cand_ver()     { apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/{c=$2} END{print c}' || true; }
# Debianの版番号で「~」を含むものはプレリリース（a/b/rc）
is_stable()    { [ -n "$1" ] && [ "$1" != "(none)" ] && [[ "$1" != *"~"* ]]; }

install_pkgs() {
  if [ "$DRY_RUN" = 1 ]; then
    add "（dry-run）導入予定: $*"
    return 0
  fi
  if apt-get install -y "${APT_OPTS[@]}" "$@"; then
    add "導入: $*"
  else
    add "導入失敗: $*"
    FAILED=1
  fi
}

log "===== 開始 host=$HOST dry_run=$DRY_RUN"
apt-get update -qq "${APT_OPTS[@]}"

# ---- Python: 最新の安定版マイナーバージョン ----
PY_LATEST=""
PY_LATEST_MINOR=0
while read -r pkg; do
  minor=${pkg#python3.}
  [ "$minor" -ge "$PY_MIN_MINOR" ] || continue
  is_stable "$(cand_ver "$pkg")" || continue
  if [ "$minor" -gt "$PY_LATEST_MINOR" ]; then
    PY_LATEST_MINOR=$minor
    PY_LATEST=$pkg
  fi
done < <(apt-cache pkgnames python3. | grep -E '^python3\.[0-9]+$' | sort -u)

if [ -n "$PY_LATEST" ] && ! is_installed "$PY_LATEST"; then
  install_pkgs "$PY_LATEST" "${PY_LATEST}-venv"
fi

# ---- Java: 最新のLTS（17から4版ごと）----
JAVA_LATEST=""
JAVA_LATEST_N=0
while read -r pkg; do
  n=${pkg#temurin-}; n=${n%-jdk}
  [ "$n" -ge "$JAVA_MIN_LTS" ] || continue
  [ $(( (n - JAVA_MIN_LTS) % 4 )) -eq 0 ] || continue
  is_stable "$(cand_ver "$pkg")" || continue
  if [ "$n" -gt "$JAVA_LATEST_N" ]; then
    JAVA_LATEST_N=$n
    JAVA_LATEST=$pkg
  fi
done < <(apt-cache pkgnames temurin- | grep -E '^temurin-[0-9]+-jdk$' | sort -u)

if [ -n "$JAVA_LATEST" ] && ! is_installed "$JAVA_LATEST"; then
  install_pkgs "$JAVA_LATEST"
fi

# ---- 導入済みのパッケージのパッチ更新 ----
UPGRADES=()
while read -r pkg; do
  iv=$(inst_ver "$pkg"); cv=$(cand_ver "$pkg")
  if is_stable "$cv" && [ "$iv" != "$cv" ] && dpkg --compare-versions "$cv" gt "$iv"; then
    UPGRADES+=("$pkg")
    log "更新あり: $pkg $iv → $cv"
  fi
done < <(dpkg-query -W -f='${Package} ${Status}\n' 2>/dev/null \
          | awk '$NF=="installed"{print $1}' \
          | grep -E '^(python3\.[0-9]+(-venv|-dev|-minimal)?|libpython3\.[0-9]+(-minimal|-stdlib)?|temurin-[0-9]+-jdk)$' || true)

if [ "${#UPGRADES[@]}" -gt 0 ]; then
  if [ "$DRY_RUN" = 1 ]; then
    add "（dry-run）更新予定: ${UPGRADES[*]}"
  elif apt-get install -y --only-upgrade "${APT_OPTS[@]}" "${UPGRADES[@]}"; then
    add "更新: ${UPGRADES[*]}（動作中のアプリは次回の再起動で反映）"
  else
    add "更新失敗: ${UPGRADES[*]}"
    FAILED=1
  fi
fi

# ---- 現在の状態 ----
PYS=$(ls /usr/bin/python3.[0-9]* 2>/dev/null | grep -E 'python3\.[0-9]+$' | sed 's#/usr/bin/python##' | sort -V | tr '\n' ' ' || true)
JAVAS=$(dpkg-query -W -f='${Package}\n' 'temurin-*-jdk' 2>/dev/null | sed -E 's/temurin-([0-9]+)-jdk/\1/' | sort -n | tr '\n' ' ' || true)
JDEF=$(readlink -f /etc/alternatives/java 2>/dev/null | sed -E 's#.*/(temurin|java)-([0-9]+).*#\1 \2#' || true)

SUMMARY="Python: ${PYS:-なし}／Temurin: ${JAVAS:-なし}／Java既定: ${JDEF:-不明}"
log "$SUMMARY"

if [ "${#REPORT[@]}" -eq 0 ]; then
  BODY="変更なし"
else
  BODY=$(printf '%s\n' "${REPORT[@]}")
fi

if [ "$FAILED" = 1 ]; then
  TITLE="【ランタイム更新 一部失敗】$HOST"
else
  TITLE="【ランタイム更新】$HOST"
fi

notify "$TITLE
$BODY
$SUMMARY
※既定のPython・Javaは変更していません"

log "===== 終了 failed=$FAILED"
exit "$FAILED"
