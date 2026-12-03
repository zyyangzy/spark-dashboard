#!/bin/sh
# 隔离编译：用 git HEAD 的代码 + 工作区里指定功能目录的最新代码，同步到 Mac 的独立目录编译、打包、启动、截图。
# 多个功能并行开发时互不干扰（各自的 Mac 目录、可执行文件名、bundle id）。
#
# 用法：tools/devbuild.sh <name> [功能目录...] [-- 截图: <page> <等待秒数> <输出.png>]
#   tools/devbuild.sh agents Features/Agents
#   tools/devbuild.sh agents Features/Agents -- agents 6 /tmp/agents.png   # 编译后启动到 Agents 页并截图（本地文件）
# 只编译不截图时省略 "-- ..."。截图保存到 Spark 本机的 <输出.png>。
set -e
NAME=$1; shift
ROOT=$(cd "$(dirname "$0")/.." && pwd)          # .../mac
REPO=$(cd "$ROOT/.." && pwd)
FEATS=""
while [ $# -gt 0 ] && [ "$1" != "--" ]; do FEATS="$FEATS $1"; shift; done
[ "$1" = "--" ] && shift
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
(cd "$REPO" && git archive HEAD mac | tar -x -C "$TMP")
for f in $FEATS; do
  rm -rf "$TMP/mac/Sources/Spark/$f"; mkdir -p "$TMP/mac/Sources/Spark/$f"
  cp -R "$ROOT/Sources/Spark/$f/." "$TMP/mac/Sources/Spark/$f/"
done
EXE="Spark-$NAME"
sed -i "s|<string>Spark</string>\(</dict>\)*|&|; s|<key>CFBundleExecutable</key><string>Spark</string>|<key>CFBundleExecutable</key><string>$EXE</string>|; s|<string>dev.spark.mac</string>|<string>dev.spark.mac.$NAME</string>|; s|<key>CFBundleName</key><string>Spark</string>|<key>CFBundleName</key><string>$EXE</string>|; s|<key>CFBundleDisplayName</key><string>Spark</string>|<key>CFBundleDisplayName</key><string>$EXE</string>|" "$TMP/mac/Info.plist"
DIR="Projects/SparkMac-$NAME"
ssh mac "mkdir -p $DIR"
rsync -a --delete --exclude .build --exclude build "$TMP/mac/" "mac:$DIR/"
ssh mac "cd $DIR && swift build -c release 2>&1 | grep -E 'error|warning:' | grep -v '^\[' | head -60; swift build -c release >/dev/null 2>&1 || { echo BUILD FAILED; exit 1; }
  APP=build/$EXE.app; rm -rf \$APP; mkdir -p \$APP/Contents/MacOS \$APP/Contents/Resources
  cp .build/release/Spark \$APP/Contents/MacOS/$EXE; cp Info.plist \$APP/Contents/; [ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns \$APP/Contents/Resources/
  codesign -s - --force --deep \$APP >/dev/null 2>&1; echo BUILD OK"
if [ $# -ge 3 ]; then
  PAGE=$1; WAIT=$2; OUT=$3
  URL=$(ssh mac "defaults read dev.spark.mac sparkURL")
  ssh mac "cd $DIR && pkill -x $EXE; while pgrep -x $EXE >/dev/null; do :; done
    [ -x ~/Projects/SparkMac/tools/winshot ] || swiftc -O ~/Projects/SparkMac/tools/winshot.swift -o ~/Projects/SparkMac/tools/winshot
    open build/$EXE.app --args -startPage $PAGE -sparkURL $URL
    for i in \$(seq 1 300); do ~/Projects/SparkMac/tools/winshot $EXE /tmp/$EXE.png >/dev/null 2>&1 && break; done
    perl -e 'select(undef,undef,undef,$WAIT)'
    ~/Projects/SparkMac/tools/winshot $EXE /tmp/$EXE.png"
  scp -q "mac:/tmp/$EXE.png" "$OUT" && echo "screenshot $OUT"
  echo "(app 仍在运行；用完后：ssh mac pkill -x $EXE)"
fi
