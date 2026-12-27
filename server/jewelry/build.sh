#!/bin/bash
# Tomcat 用の war を、java -jar だけで動く app.jar にする。
# 使い方: bash build.sh <元の war> <作る app.jar>
# 必要なもの（Ubuntu 24.04）: README.md の「1. 部品を入れる」
set -euo pipefail

if [ $# -ne 2 ]; then echo "使い方: bash build.sh <元の war> <作る app.jar>" >&2; exit 1; fi
WAR=$(realpath -- "$1"); OUT=$(realpath -m -- "$2"); HERE=$(cd "$(dirname "$0")" && pwd)
J=/usr/share/java
JARS=("$J/tomcat10-embed-core.jar" "$J/tomcat10-embed-el.jar" "$J/tomcat10-embed-jasper.jar"
      "$J/tomcat10-annotations-api.jar" "$J/eclipse-jdt-core.jar" "$J/h2.jar")

for f in "$WAR" "${JARS[@]}"; do
  [ -f "$f" ] || { echo "ファイルがありません: $f" >&2; exit 1; }
done
[ ! -e "$OUT" ] || { echo "すでにあります（上書きしません）: $OUT" >&2; exit 1; }

BUILD=$(mktemp -d); trap 'rm -rf "$BUILD"' EXIT
javac --release 17 -encoding UTF-8 -d "$BUILD" -cp "${JARS[0]}:${JARS[5]}" "$HERE/Main.java"
python3 -I "$HERE/make_jar.py" "$OUT" "$WAR" "$BUILD" "${JARS[@]}"
echo "できました: $OUT"
