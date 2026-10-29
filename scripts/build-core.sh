#!/bin/bash
# 构建 Rust 核心并打包为 xcframework（app/Libs/SquallCoreLib.xcframework）
# 用法: scripts/build-core.sh [--debug]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROFILE="release"
if [[ "${1:-}" == "--debug" ]]; then
  PROFILE="dev"
fi

cd "$ROOT/rust"
cargo build --profile "$PROFILE" 2>/dev/null || cargo build

if [[ "$PROFILE" == "release" ]]; then
  ARTIFACT="target/release/libsquall_core.a"
else
  ARTIFACT="target/debug/libsquall_core.a"
fi

DIST="$ROOT/app/Libs/SquallCoreLib.xcframework"
rm -rf "$DIST" 2>/dev/null || true

STAGE="$ROOT/agent_scripts/tmp/xcfw-stage"
mkdir -p "$STAGE/include"
cp "$ARTIFACT" "$STAGE/libsquall_core.a"
cp "$ROOT/rust/crates/core/include/squall_core.h" "$STAGE/include/squall_core.h"

cat > "$STAGE/include/module.modulemap" <<'EOF'
module SquallCoreLib {
    header "squall_core.h"
    export *
    link "squall_core"
}
EOF

xcodebuild -create-xcframework \
  -library "$STAGE/libsquall_core.a" \
  -headers "$STAGE/include" \
  -output "$DIST" >/dev/null

echo "已产出: $DIST"
