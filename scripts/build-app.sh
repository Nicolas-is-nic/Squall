#!/bin/bash
# 打包 Squall.app（release 构建 + 组装 bundle 到 app/dist/）
# 用法: scripts/build-app.sh   产出 app/dist/Squall.app，可双击或 open 启动
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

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
mkdir -p "$ROOT/app/dist" "$ROOT/agent_scripts/tmp"
STAGE="$(mktemp -d "$ROOT/agent_scripts/tmp/app-stage.XXXXXX")"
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
    <string>2.1.1</string>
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
FINAL="$ROOT/app/dist/Squall.app"
if [[ -e "$FINAL" ]]; then
    mv "$FINAL" "$STAGE/previous.app"
fi
if ! mv "$DIST" "$FINAL"; then
    if [[ -e "$STAGE/previous.app" ]]; then
        mv "$STAGE/previous.app" "$FINAL"
    fi
    exit 1
fi
if command -v trash >/dev/null; then
    trash "$STAGE" || echo "暂存目录保留在 $STAGE" >&2
else
    echo "暂存目录保留在 $STAGE"
fi
DIST="$FINAL"
echo "签名和身份核验通过"

# 安装到 /Applications（存在即覆盖）：启动台/Spotlight 可见，可拖程序坞固定，免去命令行启动
if [[ -w /Applications ]]; then
    rm -rf /Applications/Squall.app
    cp -R "$DIST" /Applications/Squall.app
    echo "已安装: /Applications/Squall.app"
else
    echo "跳过安装: /Applications 不可写，可手动执行 cp -R $DIST /Applications/"
fi
