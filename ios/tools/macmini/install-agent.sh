#!/bin/bash
# 在 Mac mini 上装 LaunchAgent（只需一次）：请求文件一变就运行 deploy.sh；另外每 6 小时唤醒一次，
# 签名（个人团队 7 天过期）剩不到 2 天时自动重签重装。
set -euo pipefail
DIR="$HOME/SparkPhone"
LABEL=dev.spark.phone.deploy
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
mkdir -p "$DIR/.deploy" "$HOME/Library/LaunchAgents"
touch "$DIR/.deploy/request"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$DIR/tools/macmini/deploy.sh</string></array>
  <key>WatchPaths</key><array><string>$DIR/.deploy/request</string></array>
  <key>StartInterval</key><integer>21600</integer>
  <key>RunAtLoad</key><false/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$DIR/.deploy/agent.log</string>
  <key>StandardErrorPath</key><string>$DIR/.deploy/agent.log</string>
</dict>
</plist>
EOF
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
launchctl print "gui/$(id -u)/$LABEL" | grep -E 'state|path' | head -3
