#!/bin/bash
# 从 1024x1024 源图生成 macOS .icns 图标
# 用法: scripts/make-icon.sh <源png> [输出icns路径]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${1:?用法: scripts/make-icon.sh <1024x1024源png> [输出icns路径]}"
OUT="${2:-$ROOT/app/Assets/AppIcon.icns}"

[[ -f "$SRC" ]] || { echo "错误: 源图不存在 $SRC"; exit 1; }

# 中间产物目录（项目临时区，勿入 /tmp）
ICONSET="$ROOT/agent_scripts/tmp/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
# 规范化：1024 画布中图标主体缩至 824（Apple 官方占比，否则比其他 app 大一圈），
# 圆角遮罩裁掉源图四角背景（如 GPT 生成图的白底），贴入透明画布
NORM="$ICONSET/icon-normalized.png"
python3 - "$SRC" "$NORM" <<'PY'
import sys
from PIL import Image, ImageDraw
src, dst = sys.argv[1], sys.argv[2]
img = Image.open(src).convert("RGB")
# 四边自动检测白边并裁除（GPT 生成图常见单边白条；裁后主体再进缩放）
w, h = img.size
def near_white(px): return min(px) > 225
def edge_white(axis, fixed, forward):
    # 沿边逐行/列采样中段多点，全白才算白边行
    n = 0
    rng = range(0, w if axis == "x" else h)
    rng = rng if forward else reversed(rng)
    for i in rng:
        pts = [0.3, 0.5, 0.7]
        pxs = [img.getpixel((i, int(fixed * t)) if axis == "x" else (int(fixed * t), i)) for t in pts]
        if all(near_white(p) for p in pxs):
            n += 1
        else:
            break
    return n
left = edge_white("x", h, True)
right = edge_white("x", h, False)
top = edge_white("y", w, True)
bottom = edge_white("y", w, False)
if left or right or top or bottom:
    print(f"检测到白边: 左{left} 右{right} 上{top} 下{bottom} px，已裁除")
img = img.crop((left, top, w - right, h - bottom))
# 主体放大到 836 再中心裁 824：再吃掉贴边残留 1-2px
body = img.resize((836, 836), Image.LANCZOS).crop((6, 6, 830, 830))
mask = Image.new("L", (824, 824), 0)
ImageDraw.Draw(mask).rounded_rectangle([0, 0, 824, 824], radius=186, fill=255)
out = Image.new("RGBA", (1024, 1024), (0, 0, 0, 0))
out.paste(body, (100, 100), mask)
out.save(dst)
PY

# 标准 iconset 全尺寸（含 @2x），全部从规范化图生成
sips -z 16 16     "$NORM" --out "$ICONSET/icon_16x16.png"      >/dev/null
sips -z 32 32     "$NORM" --out "$ICONSET/icon_16x16@2x.png"   >/dev/null
sips -z 32 32     "$NORM" --out "$ICONSET/icon_32x32.png"      >/dev/null
sips -z 64 64     "$NORM" --out "$ICONSET/icon_32x32@2x.png"   >/dev/null
sips -z 128 128   "$NORM" --out "$ICONSET/icon_128x128.png"    >/dev/null
sips -z 256 256   "$NORM" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "$NORM" --out "$ICONSET/icon_256x256.png"    >/dev/null
sips -z 512 512   "$NORM" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "$NORM" --out "$ICONSET/icon_512x512.png"    >/dev/null
sips -z 1024 1024 "$NORM" --out "$ICONSET/icon_512x512@2x.png" >/dev/null

mkdir -p "$(dirname "$OUT")"
iconutil -c icns "$ICONSET" -o "$OUT"
rm -rf "$ICONSET"

echo "已生成: $OUT"
