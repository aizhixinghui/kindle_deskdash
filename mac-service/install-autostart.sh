#!/bin/bash
set -e
PROJECT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$PROJECT/mac-service/com.kindle.deskdash.plist"
DST="$HOME/Library/LaunchAgents/com.kindle.deskdash.plist"
sed "s|__PROJECT__|$PROJECT|g" "$SRC" > "$DST"
launchctl bootout "gui/$(id -u)/com.kindle.deskdash" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$DST"
echo "DeskDash 服务已设为登录后自启。"
echo "检查：launchctl list com.kindle.deskdash"
echo "编辑待办：open http://127.0.0.1:8787/"
