#!/bin/bash
# 构建并签名后直接安装到 /Applications，避免搜索到多份应用。
# 用法: scripts/build-app.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FINAL="/Applications/Squall.app"
[[ -w /Applications ]] || { echo "错误：无法写入 /Applications，已停止安装" >&2; exit 1; }
command -v trash >/dev/null || { echo "错误：缺少 trash，无法回收暂存目录" >&2; exit 1; }

echo "[1/3] Swift release 构建..."
cd "$ROOT/app"
swift build -c release

BIN="$ROOT/app/.build/release/Squall"
[[ -f "$BIN" ]] || { echo "错误: 未找到 release 二进制 $BIN"; exit 1; }

# 签名身份运行时动态获取（固定串会把账号邮箱写进仓库）：取本机第一个 Apple Development 证书 hash；
# ad-hoc 签名每次打包都变，会丢 Keychain/TCC 授权，故必须用固定证书
IDENTITY="$(security find-identity -v -p codesigning | awk '/Apple Development/ && !found {print toupper($2); found=1}')"
[[ -n "$IDENTITY" ]] || { echo "错误: 未找到 Apple Development 签名身份（钥匙串里需已导入）"; exit 1; }

echo "[2/3] 组装 .app bundle..."
mkdir -p "$ROOT/agent_scripts/tmp"
STAGE="$(mktemp -d "$ROOT/agent_scripts/tmp/app-stage.XXXXXX")"
cleanup_app_stage() {
    if [[ -d "$STAGE/previous.app" && ! -e "$FINAL" ]]; then
        mv "$STAGE/previous.app" "$FINAL" || {
            echo "恢复失败，旧版保留在 $STAGE/previous.app" >&2
            return 1
        }
    fi
    trash "$STAGE" || echo "暂存目录保留在 $STAGE" >&2
}
trap cleanup_app_stage EXIT
DIST="$STAGE/Squall.app"
mkdir -p "$DIST/Contents/MacOS" "$DIST/Contents/Resources"
cp "$BIN" "$DIST/Contents/MacOS/Squall"

# 应用图标（scripts/make-icon.sh 产出）
ICNS="$ROOT/app/Assets/AppIcon.icns"
[[ -f "$ICNS" ]] && cp "$ICNS" "$DIST/Contents/Resources/AppIcon.icns"
# SPM 资源 bundle（字体等）：运行时 Bundle.module 按主 bundle Resources 查找
for bundle in "$ROOT/app/.build/release/"*.bundle; do
    [[ -d "$bundle" ]] && cp -R "$bundle" "$DIST/Contents/Resources/"
done

cat > "$DIST/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleName</key>
    <string>Squall</string>
    <key>CFBundleDisplayName</key>
    <string>Squall</string>
    <key>CFBundleExecutable</key>
    <string>Squall</string>
    <key>CFBundleIdentifier</key>
    <string>com.yangming.squall</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.4.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

# 固定身份签名：DR 稳定 → Keychain ACL / 系统授权不因重打包失效
codesign --force --sign "$IDENTITY" --identifier com.yangming.squall "$DIST"
codesign --verify --strict --deep "$DIST"
codesign --display --extract-certificates="$STAGE/cert" "$DIST"
ACTUAL="$(shasum -a 1 "$STAGE/cert0" | awk '{print toupper($1)}')"
[[ "$ACTUAL" == "$IDENTITY" ]] || { echo "错误：签名证书与选定身份不一致" >&2; exit 1; }
echo "签名和身份核验通过"

echo "[3/3] 安装到 $FINAL ..."
if [[ -e "$FINAL" ]]; then
    mv "$FINAL" "$STAGE/previous.app"
fi
mv "$DIST" "$FINAL"
echo "已安装：$FINAL"
