#!/bin/bash
# 用法：./build.sh            编译并打包到 build/QuickTranslate.app
#       ./build.sh install    另外安装到 /Applications 并启动（推荐：固定路径，权限更稳定）
# 签名：若钥匙串里有名为 "QuickTranslate Dev" 的代码签名证书（见 make-cert.sh）就用它，
#       否则 ad-hoc 签名（每次重编译后可能需要重新授权辅助功能）。
set -euo pipefail
cd "$(dirname "$0")"

APP=QuickTranslate
BUNDLE="build/$APP.app"
SIGN_ID="${SIGN_ID:-QuickTranslate Dev}"

# 有完整 Xcode 时优先用它的工具链（CLT 缺少 SwiftUI 宏插件，且 SwiftPM 6.x 默认后端在 CLT 下会报
# "Unknown error parsing property list"）。只有 CLT 时退回 --build-system native。
SPM=(swift build -c release --arch "$(uname -m)")
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
if [[ "${DEVELOPER_DIR:-$(xcode-select -p)}" == *CommandLineTools* ]]; then   # 按实际生效的工具链判断
  SPM+=(--build-system native)
fi
echo "工具链：${DEVELOPER_DIR:-$(xcode-select -p)}"
"${SPM[@]}"
BIN="$("${SPM[@]}" --show-bin-path 2>/dev/null)/$APP"
[[ -x "$BIN" ]] || { echo "找不到编译产物 $BIN"; exit 1; }

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
cp "$BIN" "$BUNDLE/Contents/MacOS/$APP"
cp Resources/Info.plist "$BUNDLE/Contents/Info.plist"

if security find-identity -v -p codesigning | grep -q "\"$SIGN_ID\""; then
  echo "签名身份：$SIGN_ID"
  codesign --force --options runtime --timestamp=none -s "$SIGN_ID" "$BUNDLE"
else
  echo "未找到证书 \"$SIGN_ID\"，使用 ad-hoc 签名"
  codesign --force -s - "$BUNDLE"
fi
codesign -dv "$BUNDLE" 2>&1 | grep -E 'Identifier|Signature|Authority' || true
echo "已生成 $BUNDLE"

if [[ "${1:-}" == "install" ]]; then
  pkill -x "$APP" 2>/dev/null && sleep 0.5 || true
  rm -rf "/Applications/$APP.app"
  cp -R "$BUNDLE" "/Applications/$APP.app"
  open "/Applications/$APP.app"
  echo "已安装并启动 /Applications/$APP.app"
fi
