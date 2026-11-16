import { useMemo } from "react";
import { useT } from "./L10n";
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

/// 预设顺序：3 列 x 3 行，预览与选择器共用
export const PRESET_KEYS: SplitPresetKey[] = [
  "single",
  "twoColumns",
  "twoRows",
  "threeColumns",
  "threeRows",
  "twoTopOneBottom",
  "oneTopTwoBottom",
];

/// 当前布局判定：只比结构（轴向与窗格索引），忽略 ratio。
/// 用户拖过分隔条后 ratio 变化，直接深比较会误判「不是当前预设」
export function presetMatches(preset: SplitPresetKey, node: SplitNode): boolean {
  return structureEquals(presetNode(preset), node);
}

function structureEquals(a: SplitNode, b: SplitNode): boolean {
  if (a.kind === "pane" && b.kind === "pane") return a.index === b.index;
  if (a.kind === "split" && b.kind === "split") {
    return (
      a.axis === b.axis &&
      structureEquals(a.top, b.top) &&
      structureEquals(a.bottom, b.bottom)
    );
  }
  return false;
}

/// 图示预设选择器：3 列 x 3 行磁贴，缩略图由同一份布局算法生成
export function SplitPresetPicker({
  currentLayout,
  onPick,
  onClose,
}: {
  currentLayout: SplitNode;
  onPick: (preset: SplitPresetKey) => void;
  onClose: () => void;
}) {
  const t = useT();
  const current = useMemo(
    () => PRESET_KEYS.find((preset) => presetMatches(preset, currentLayout)) ?? null,
    [currentLayout],
  );
  return (
    <>
      <div className="split-menu-backdrop" onClick={onClose} />
      <div className="split-preset-picker">
        <div className="split-preset-cap">{t("tab.split")}</div>
        <div className="split-preset-grid">
          {PRESET_KEYS.map((preset) => {
            const label = t(`split.${preset}`);
            const active = preset === current;
            // 缩略图用 2px 缝隙：22px 高时 6px 会把「三行」压成 1px 细线
            const blocks = layoutPanes(presetNode(preset), { x: 0, y: 0, w: 64, h: 22 }, 2);
            return (
              <button
                key={preset}
                type="button"
                className={`split-preset-tile ${active ? "current" : ""}`}
                title={label}
                onClick={() => onPick(preset)}
              >
                <span className="split-preset-thumb">
                  {blocks.map((block) => (
                    <span
                      key={block.index}
                      className="split-preset-block"
                      style={{
                        left: block.rect.x + 1,
                        top: block.rect.y + 1,
                        width: Math.max(1, block.rect.w - 2),
                        height: Math.max(1, block.rect.h - 2),
                      }}
                    />
                  ))}
                </span>
                <span className="split-preset-label">{label}</span>
              </button>
            );
          })}
        </div>
      </div>
    </>
  );
}

/// 窗格标记层：夹在遮罩之上、确认卡片之下（收缩确认与克隆确认共用）。
/// 标记范围严格等于 applySplitPresetNow 的 panes.slice(0, count) 尾部。
/// 颜色/文案/斜线参数化：红+斜线=删除警示（收缩），绿无斜线=克隆（signal 语义，勿混用）
export function SplitCloseMarks({
  layout,
  closing,
  area,
  markColor = "var(--alert)",
  markLabel,
  hatched = true,
}: {
  layout: SplitNode;
  closing: number[];
  area: SplitArea;
  markColor?: string;
  markLabel: string;
  hatched?: boolean;
}) {
  const panes = layoutPanes(layout, { x: 0, y: 0, w: area.w, h: area.h });
  return (
    <div
      className="split-close-marks"
      style={{
        left: area.x,
        top: area.y,
        width: area.w,
        height: area.h,
        // 标记色经 CSS 变量下发（描边/填充/斜线/角标统一）
        ["--mark-color" as string]: markColor,
      }}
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
            {hatched && <div className="split-close-mark-hatch" />}
            <span className="split-close-mark-pill">{markLabel}</span>
          </div>
        ))}
    </div>
  );
}
