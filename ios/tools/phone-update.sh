#!/bin/sh
# 更新 iPhone 上的 App：同步代码到 Mac mini，让它（在登录会话里）编译、签名、通过 Wi-Fi 装到手机。不用开 Xcode。
#   ios/tools/phone-update.sh          同步 + 安装，等结果
#   ios/tools/phone-update.sh status   只看上次的结果
# Mac mini 的 SSH 别名是 macmini（~/.ssh/config）；第一次用前在 Mac mini 上跑一次 tools/macmini/install-agent.sh。
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$HERE/.." && pwd)
H=macmini
DIR=SparkPhone
if [ "${1:-}" = status ]; then ssh $H "cat $DIR/.deploy/status; tail -5 $DIR/.deploy/last.log"; exit 0; fi
ssh $H "mkdir -p $DIR/Spark/Shared $DIR/.deploy"
rsync -a --delete --exclude build --exclude build-device --exclude .deploy --exclude Spark/Shared \
  --exclude Spark/Assets.xcassets/AppIcon.appiconset/icon.png "$HERE/" "$H:$DIR/"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
while read -r f; do [ -n "$f" ] && cp "$REPO/mac/Sources/Spark/$f" "$TMP/"; done < "$HERE/tools/shared.txt"
rsync -a --delete "$TMP/" "$H:$DIR/Spark/Shared/"
# App 图标：从 Mac 版图标生成（仓库里只有 icns）
ssh $H "cd $DIR && [ -f Spark/Assets.xcassets/AppIcon.appiconset/icon.png ]" || {
  scp -q "$REPO/mac/Resources/AppIcon.icns" "$H:/tmp/sparkicon.icns" &&
  ssh $H "sips -s format png /tmp/sparkicon.icns --out /tmp/sparkicon.png >/dev/null && sips -z 1024 1024 /tmp/sparkicon.png --out $DIR/Spark/Assets.xcassets/AppIcon.appiconset/icon.png >/dev/null"
}
# 触发 LaunchAgent，等它跑完
ssh $H "echo queued > $DIR/.deploy/status; date > $DIR/.deploy/request"
echo "已交给 Mac mini：编译、签名、安装…"
for i in $(seq 1 120); do
  sleep 5
  S=$(ssh $H "cat $DIR/.deploy/status 2>/dev/null")
  case "$S" in ok*|failed*) break ;; esac
done
ssh $H "cat $DIR/.deploy/last.log"
echo "结果：$S"
case "$S" in ok*) exit 0 ;; *) exit 1 ;; esac
