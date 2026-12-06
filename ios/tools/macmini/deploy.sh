#!/bin/bash
# 在 Mac mini 的登录会话里运行（由 LaunchAgent 启动，能用钥匙串里的签名证书）：
# 编译 Release、自动签名（个人团队 7 天有效），通过 Wi-Fi / 数据线装到配对过的 iPhone。
#   触发：touch ~/SparkPhone/.deploy/request（phone-update.sh 会做）→ 立即编译安装；
#   另外每 6 小时被定时唤醒一次：只有手机上的签名剩不到 2 天时才重签重装（没装上就下次再试）
#   结果：~/SparkPhone/.deploy/status（running / ok / failed: 原因）和 last.log
# 团队 ID 存在 ~/.sparkphone-team（不进仓库）。
set -uo pipefail
DIR="$HOME/SparkPhone"
ST="$DIR/.deploy"
mkdir -p "$ST"
# 同一时间只跑一个
if ! mkdir "$ST/lock" 2>/dev/null; then
  # 锁超过 1 小时视为上次异常退出留下的
  if [ -n "$(find "$ST/lock" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then rm -rf "$ST/lock"; mkdir "$ST/lock"; else exit 0; fi
fi
trap 'rm -rf "$ST/lock"' EXIT

# 定时唤醒（不是新的请求）：签名还够用就什么都不做，不覆盖上次的日志
if [ -f "$ST/handled" ] && [ ! "$ST/request" -nt "$ST/handled" ]; then
  EXP=$(cat "$ST/expires" 2>/dev/null)
  if [ -n "$EXP" ] && [ "$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$EXP" +%s 2>/dev/null || echo 0)" -gt $(( $(date +%s) + 172800 )) ]; then exit 0; fi
fi
touch "$ST/handled"
exec >"$ST/last.log" 2>&1
fail() { echo "failed: $1" > "$ST/status"; echo "FAILED: $1"; exit 1; }
echo running > "$ST/status"
echo "== $(date '+%F %T') 开始"
TEAM=$(cat "$HOME/.sparkphone-team" 2>/dev/null) || fail "缺少 ~/.sparkphone-team"
cd "$DIR" || fail "没有 $DIR"

# 找配对过的 iPhone（数据线或同一局域网）
UDID=$(xcrun devicectl list devices 2>/dev/null | grep -i physical | grep -i iphone | grep -oE '[0-9A-F]{8}-[0-9A-F]{16}' | head -1)
[ -n "$UDID" ] || fail "找不到配对过的 iPhone"
STATE=$(xcrun devicectl list devices 2>/dev/null | grep "$UDID" | grep -oE 'connected|available|unavailable' | head -1)
echo "== iPhone: $STATE"

echo "== 编译 + 签名"
xcodebuild -project Spark.xcodeproj -scheme Spark -configuration Release \
  -destination "generic/platform=iOS" -derivedDataPath build-device \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM" build > "$ST/xcodebuild.log" 2>&1
CODE=$?
grep -E 'error:|BUILD (SUCCEEDED|FAILED)' "$ST/xcodebuild.log" | sort -u | head -30
[ $CODE -eq 0 ] || fail "编译失败（见 .deploy/xcodebuild.log）"
APP=build-device/Build/Products/Release-iphoneos/Spark.app
codesign -v "$APP" 2>/dev/null || fail "签名失败"

echo "== 安装"
OUT=$(xcrun devicectl device install app --device "$UDID" "$APP" 2>&1)
echo "$OUT" | grep -viE 'bundleID|databaseUUID|installationURL|^\s*$' | tail -8
echo "$OUT" | grep -qiE 'App installed|installed' || fail "安装失败（手机解锁、和 Mac mini 在同一网络或插着线？）"

# 记录描述文件到期时间
PROF="$APP/embedded.mobileprovision"
EXP=$(security cms -D -i "$PROF" 2>/dev/null | plutil -extract ExpirationDate raw -o - - 2>/dev/null)
[ -n "$EXP" ] && echo "$EXP" > "$ST/expires"
echo "ok $(date '+%F %T')${EXP:+ · 签名到期 $EXP}" > "$ST/status"
echo "== 完成"
