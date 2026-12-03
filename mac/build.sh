#!/bin/sh
# 在 Mac 上编译并打包成 Spark.app（ad-hoc 签名，只在本机运行）
set -e
cd "$(dirname "$0")"
swift build -c release 2>&1 | grep -E "error|warning: unre|Compiling|Build complete" | grep -v "^\[" || true
swift build -c release >/dev/null
APP=build/Spark.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Spark "$APP/Contents/MacOS/Spark"
cp Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign -s - --force --deep "$APP" >/dev/null 2>&1
echo "built $APP"
