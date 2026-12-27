#!/bin/bash
# 打包可分发的 dmg（Apple Silicon / arm64；Apple Development 签名、未公证）
# 用法: scripts/build-dmg.sh
#
# 分发说明（转给接收方）：
#   1) 双击 dmg，把 Squall 拖进 Applications
#   2) 首次打开若提示「无法验证开发者」：右键点 Squall → 打开 → 再点「打开」
#      （或到 系统设置 → 隐私与安全性 → 仍要打开）
# 未做公证是刻意选择（免费开发者账号不提供 Developer ID），放行一次后不再提示。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# 复用正式打包链路：release 构建 + 组装 bundle + 签名 + 装 /Applications
"$ROOT/scripts/build-app.sh"

APP="/Applications/Squall.app"
[[ -d "$APP" ]] || { echo "错误: 未找到 $APP"; exit 1; }

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")"
mkdir -p "$ROOT/app/dist"
DMG="$ROOT/app/dist/Squall-$VERSION-arm64.dmg"

# 暂存目录：只放 app 与 Applications 软链（拖拽安装布局）
STAGE="$(mktemp -d "$ROOT/agent_scripts/tmp/dmg-stage.XXXXXX")"
trap 'trash "$STAGE" || echo "暂存目录保留在 $STAGE" >&2' EXIT
cp -R "$APP" "$STAGE/"
codesign --verify --strict --deep "$STAGE/Squall.app"
ln -s /Applications "$STAGE/Applications"

echo "[dmg] 生成 $DMG ..."
hdiutil create \
    -volname "Squall $VERSION" \
    -srcfolder "$STAGE" \
    -ov \
    -format UDZO \
    "$DMG" > /dev/null

echo "已产出: $DMG"
ls -lh "$DMG" | awk '{print "大小:", $5}'
echo "SHA256: $(shasum -a 256 "$DMG" | awk '{print $1}')"
