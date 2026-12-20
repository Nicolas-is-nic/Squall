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
cargo build --locked --profile "$PROFILE"

OUTPUT=release
if [[ "$PROFILE" == dev ]]; then
  OUTPUT=debug
fi
ARTIFACT="${CARGO_TARGET_DIR:-target}/$OUTPUT/libsquall_core.a"
DIST="$ROOT/app/Libs/SquallCoreLib.xcframework"
mkdir -p "$ROOT/agent_scripts/tmp" "$ROOT/app/Libs"
STAGE="$(mktemp -d "$ROOT/agent_scripts/tmp/xcfw-stage.XXXXXX")"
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
  -output "$STAGE/SquallCoreLib.xcframework"

# 新框架组装成功后才替换旧框架。
if [[ -e "$DIST" ]]; then
  mv "$DIST" "$STAGE/previous.xcframework"
fi
if ! mv "$STAGE/SquallCoreLib.xcframework" "$DIST"; then
  if [[ -e "$STAGE/previous.xcframework" ]]; then
    mv "$STAGE/previous.xcframework" "$DIST"
  fi
  exit 1
fi
if command -v trash >/dev/null; then
  trash "$STAGE" || echo "暂存目录保留在 $STAGE" >&2
else
  echo "暂存目录保留在 $STAGE"
fi
echo "已产出 $DIST"
