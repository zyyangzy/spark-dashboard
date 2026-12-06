#!/bin/sh
# iPhone App：同步到 Mac（ios/ + Mac 端共享的源码），编译到 iPhone Duo 模拟器，安装、启动、可选截图。
#   ios/tools/build.sh                    只编译
#   ios/tools/build.sh run [截图.png] [等待秒数] [-- 启动参数...]   编译 + 装进模拟器 + 启动（+ 截图，存到本机）
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$HERE/.." && pwd)
DIR=Projects/SparkPhone
ssh mac "mkdir -p $DIR/Spark/Shared"
rsync -a --delete --exclude build --exclude Spark/Shared "$HERE/" "mac:$DIR/"
# 共享源码：每次整体替换 Shared/
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
while read -r f; do [ -n "$f" ] && cp "$REPO/mac/Sources/Spark/$f" "$TMP/"; done < "$HERE/tools/shared.txt"
rsync -a --delete "$TMP/" "mac:$DIR/Spark/Shared/"
ssh mac "cd $DIR && { [ -f Spark/Assets.xcassets/AppIcon.appiconset/icon.png ] || { sips -s format png ~/Projects/SparkMac/Resources/AppIcon.icns --out /tmp/sparkicon.png >/dev/null && sips -z 1024 1024 /tmp/sparkicon.png --out Spark/Assets.xcassets/AppIcon.appiconset/icon.png >/dev/null; }; }
  xcodebuild -project Spark.xcodeproj -scheme Spark -configuration Debug -destination 'platform=iOS Simulator,name=iPhone Duo' -derivedDataPath build CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E 'error:|warning: unre|BUILD (SUCCEEDED|FAILED)' | grep -v '^ld:' | sort -u | head -80"
[ "$1" = "run" ] || exit 0
shift
OUT=${1:-}; WAIT=${2:-6}; [ $# -ge 2 ] && shift 2 || shift $#
[ "$1" = "--" ] && shift
ARGS="$*"
ssh mac "cd $DIR && xcrun simctl boot 'iPhone Duo' 2>/dev/null; xcrun simctl bootstatus 'iPhone Duo' >/dev/null
  xcrun simctl install 'iPhone Duo' build/Build/Products/Debug-iphonesimulator/Spark.app
  xcrun simctl terminate 'iPhone Duo' dev.spark.phone 2>/dev/null; xcrun simctl launch 'iPhone Duo' dev.spark.phone -sparkURL \"\$(defaults read dev.spark.mac sparkURL)\" $ARGS >/dev/null
  sleep $WAIT; [ -n '$OUT' ] && xcrun simctl io 'iPhone Duo' screenshot --display=1 /tmp/phone.png >/dev/null 2>&1; true"
[ -n "$OUT" ] && scp -q mac:/tmp/phone.png "$OUT" && echo "screenshot $OUT"
