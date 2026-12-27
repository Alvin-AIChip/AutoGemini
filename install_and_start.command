#!/bin/zsh
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Detect whether the current macOS session prefers Chinese or English.
IS_ZH=0
PRIMARY_LANG="$(defaults read -g AppleLanguages 2>/dev/null | awk -F'"' 'NF>=2 {print $2; exit}')"
if [[ "${AUTOGEMINI_LANG:-}" == zh* ]] || [[ -z "${AUTOGEMINI_LANG:-}" && ( "$PRIMARY_LANG" == zh* || "${LANG:-}" == zh* ) ]]; then
  IS_ZH=1
fi
if [[ "${AUTOGEMINI_LANG:-}" == en* ]]; then
  IS_ZH=0
fi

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
  if [ "$IS_ZH" -eq 1 ]; then
    echo "正在从源码编译最新 Release 包…"
  else
    echo "Building latest Release bundle from source…"
  fi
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
if [ "$IS_ZH" -eq 1 ]; then
  echo "✅ AutoGemini v0.4.14 已安装启动！（菜单栏支持 English / 中文 一键切换）"
  echo "👉 请在弹出的系统提示中点「打开系统设置」，将 AutoGemini 开关拨开，按 ⌃⇧⌘A 开启监听。"
else
  echo "✅ AutoGemini v0.4.14 installed and launched! (Menu bar supports live English / 中文 switching)"
  echo "👉 Click \"Open System Settings\" in the macOS prompt, enable AutoGemini under Accessibility, and press ⌃⇧⌘A to start monitoring."
fi
