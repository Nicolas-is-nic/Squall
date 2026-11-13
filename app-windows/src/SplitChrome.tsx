import { layoutPanes } from "./SplitLayout";
import type { SplitNode, SplitPresetKey } from "./types";

/// 视图区矩形（视口坐标）：收缩标记按此定位
export type SplitArea = { x: number; y: number; w: number; h: number };

/// 七种预设 → 布局树（对齐 macOS SplitPreset.build）
export function presetNode(preset: SplitPresetKey): SplitNode {
  switch (preset) {
    case "single":
      return { kind: "pane", index: 0 };
    case "twoColumns":
      return {
        kind: "split",
        axis: "horizontal",
        ratio: 0.5,
        top: { kind: "pane", index: 0 },
        bottom: { kind: "pane", index: 1 },
      };
    case "twoRows":
      return {
        kind: "split",
        axis: "vertical",
        ratio: 0.5,
        top: { kind: "pane", index: 0 },
        bottom: { kind: "pane", index: 1 },
      };
    case "threeColumns":
      return {
        kind: "split",
        axis: "horizontal",
        ratio: 0.666,
        top: { kind: "pane", index: 0 },
        bottom: {
          kind: "split",
          axis: "horizontal",
          ratio: 0.5,
          top: { kind: "pane", index: 1 },
          bottom: { kind: "pane", index: 2 },
        },
      };
    case "threeRows":
      return {
        kind: "split",
        axis: "vertical",
        ratio: 0.666,
        top: { kind: "pane", index: 0 },
        bottom: {
          kind: "split",
          axis: "vertical",
          ratio: 0.5,
          top: { kind: "pane", index: 1 },
          bottom: { kind: "pane", index: 2 },
        },
      };
    case "twoTopOneBottom":
      return {
        kind: "split",
        axis: "vertical",
        ratio: 0.5,
        top: {
          kind: "split",
          axis: "horizontal",
          ratio: 0.5,
          top: { kind: "pane", index: 0 },
          bottom: { kind: "pane", index: 1 },
        },
        bottom: { kind: "pane", index: 2 },
      };
    case "oneTopTwoBottom":
      return {
        kind: "split",
        axis: "vertical",
        ratio: 0.5,
        top: { kind: "pane", index: 0 },
        bottom: {
          kind: "split",
          axis: "horizontal",
          ratio: 0.5,
          top: { kind: "pane", index: 1 },
          bottom: { kind: "pane", index: 2 },
        },
      };
  }
}

/// 预设窗格数
export function presetCount(preset: SplitPresetKey): number {
  return preset === "single"
    ? 1
    : preset === "twoColumns" || preset === "twoRows"
      ? 2
      : 3;
}

/// 被关闭窗格的红色标记层：夹在遮罩之上、确认卡片之下。
/// 标记范围严格等于 applySplitPresetNow 的 panes.slice(0, count) 尾部
export function SplitCloseMarks({
  layout,
  closing,
  area,
  label,
}: {
  layout: SplitNode;
  closing: number[];
  area: SplitArea;
  label: string;
}) {
  const panes = layoutPanes(layout, { x: 0, y: 0, w: area.w, h: area.h });
  return (
    <div
      className="split-close-marks"
      style={{ left: area.x, top: area.y, width: area.w, height: area.h }}
    >
      {panes
        .filter((pane) => closing.includes(pane.index))
        .map((pane) => (
          <div
            key={pane.index}
            className="split-close-mark"
            style={{
              left: pane.rect.x,
              top: pane.rect.y,
              width: pane.rect.w,
              height: pane.rect.h,
            }}
          >
            <div className="split-close-mark-fill" />
            <div className="split-close-mark-hatch" />
            <span className="split-close-mark-pill">{label}</span>
          </div>
        ))}
    </div>
  );
}
