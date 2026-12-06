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
# 装到真机：ios/tools/build.sh device   （签名团队存在 Mac 的 ~/Projects/.sparkphone-team，不进仓库）
if [ "$1" = "device" ]; then
  # 注意：SSH 会话拿不到登录钥匙串里的签名私钥（errSecInternalComponent）——
  # 签不上时提示去 Xcode 里选 iPhone 按 ⌘R；签上了（比如钥匙串在这个会话里已解锁）就直接装。
  ssh mac "cd $DIR && TEAM=\$(cat ~/Projects/.sparkphone-team) && UDID=\$(xcrun devicectl list devices 2>/dev/null | grep physical | grep iPhone | grep -oE '[0-9A-F]{8}-[0-9A-F]{16}' | head -1) &&
    xcodebuild -project Spark.xcodeproj -scheme Spark -configuration Release -destination id=\$UDID -derivedDataPath build-device -allowProvisioningUpdates DEVELOPMENT_TEAM=\$TEAM build > /tmp/sparkphone-device.log 2>&1;
    grep -E 'error:|BUILD (SUCCEEDED|FAILED)' /tmp/sparkphone-device.log | sort -u | head -20;
    if codesign -v build-device/Build/Products/Release-iphoneos/Spark.app 2>/dev/null; then
      xcrun devicectl device install app --device \$UDID build-device/Build/Products/Release-iphoneos/Spark.app 2>&1 | grep -iE 'installed|error|bundle' | head -5
    else
      echo '签名失败（SSH 拿不到钥匙串）：在 Mac 的 Xcode 里选 iPhone，按 ⌘R 安装'
    fi"
  exit 0
fi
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
