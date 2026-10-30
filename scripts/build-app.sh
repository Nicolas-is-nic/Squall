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

echo "[2/3] 组装 .app bundle..."
DIST="$ROOT/app/dist/Squall.app"
rm -rf "$DIST"
mkdir -p "$DIST/Contents/MacOS" "$DIST/Contents/Resources"

cp "$BIN" "$DIST/Contents/MacOS/Squall"

# SPM 资源 bundle（字体等）：运行时 Bundle.module 按主 bundle Resources 查找
for bundle in "$ROOT/app/.build/release/"*.bundle; do
    [[ -d "$bundle" ]] && cp -R "$bundle" "$DIST/Contents/Resources/"
done

cat > "$DIST/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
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
    <string>0.1.0</string>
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

echo "[3/3] 完成: $DIST"
echo "启动: open $DIST"
