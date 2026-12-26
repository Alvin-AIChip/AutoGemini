#!/bin/zsh
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
pkill -9 -x GeminiAutoApprover 2>/dev/null || true
pkill -9 -x GeminiAX 2>/dev/null || true
sleep 0.4

SOURCE_APP=""
if [ -d "$SCRIPT_DIR/dist/AutoGemini.app" ]; then
  SOURCE_APP="$SCRIPT_DIR/dist/AutoGemini.app"
elif [ -d "$SCRIPT_DIR/.build/AutoGemini.app" ]; then
  SOURCE_APP="$SCRIPT_DIR/.build/AutoGemini.app"
elif [ -d "$SCRIPT_DIR/AutoGemini.app" ]; then
  SOURCE_APP="$SCRIPT_DIR/AutoGemini.app"
else
  echo "正在从源码编译最新 Release 包…"
  (cd "$SCRIPT_DIR" && ./scripts/build_app.sh)
  SOURCE_APP="$SCRIPT_DIR/.build/AutoGemini.app"
fi

TARGET_APP="/Applications/AutoGemini.app"
if [ -d "$SOURCE_APP" ]; then
  rm -rf "$TARGET_APP"
  cp -R "$SOURCE_APP" "$TARGET_APP"
fi

tccutil reset Accessibility com.alvinaichip.AutoGemini
open "$TARGET_APP"
sleep 0.8
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
echo ""
echo "✅ AutoGemini v0.4.13 已安装启动！"
echo "👉 请在弹出的系统提示中点「打开系统设置」，将 AutoGemini 开关拨开，按 ⌃⇧⌘A 开启监听。"
