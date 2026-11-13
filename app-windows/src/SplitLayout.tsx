import { useEffect, useRef, useState } from "react";
import type { PointerEvent as ReactPointerEvent, ReactNode, RefObject } from "react";
import type { SplitAxis, SplitNode } from "./types";

type Rect = { x: number; y: number; w: number; h: number };

type PaneItem = { index: number; rect: Rect };
type DividerItem = {
  path: string;
  axis: SplitAxis;
  ratio: number;
  /// 本分隔条所属的容器矩形
  container: Rect;
  /// 分隔条自身矩形（厚度 = SPLIT_THICKNESS）
  rect: Rect;
};

type Props = {
  node: SplitNode;
  /// 窗格稳定键（传窗格 id）：增删窗格时其余窗格视图身份不变，不重建终端
  paneKey: (index: number) => string;
  /// 窗格内容渲染（index 对应 panes 下标）
  renderPane: (index: number) => ReactNode;
  /// 拖动结束提交新比例（path 定位 split 节点）
  onRatio: (path: string, ratio: number) => void;
  /// 外部可选的宿主元素引用（收缩确认层用它测量真实分屏矩形）
  hostRef?: RefObject<HTMLDivElement | null>;
};

/// 分隔条几何厚度（视觉缝隙宽度；拖拽热区另由视图放大）
export const SPLIT_THICKNESS = 6;

/// 拖拽热区宽度：视觉缝隙 6px，热区 10px，两侧各吃进 2px 窗格
const HOTSPOT = 10;

/// 布局树 → 窗格矩形列表（对齐 macOS SplitLayoutMath.panes）：
/// 真实布局、收缩标记、预设缩略图三处共用同一份算法
export function layoutPanes(
  node: SplitNode,
  container: Rect,
  thickness = SPLIT_THICKNESS,
): PaneItem[] {
  const out: PaneItem[] = [];
  walk(node, container);
  return out;

  function walk(current: SplitNode, rect: Rect) {
    if (current.kind === "pane") {
      out.push({ index: current.index, rect });
      return;
    }
    const [first, second] = childRects(rect, current.axis, current.ratio, thickness);
    walk(current.top, first);
    walk(current.bottom, second);
  }
}

/// 由容器矩形与分割比例推导两半矩形（扣 SPLIT_THICKNESS 缝隙）。
/// 单一来源：分隔条矩形、拖动换算、缩略图都从这里取值
function childRects(
  rect: Rect,
  axis: SplitAxis,
  ratio: number,
  thickness: number,
): [Rect, Rect] {
  if (axis === "horizontal") {
    const avail = Math.max(0, rect.w - thickness);
    const head = avail * ratio;
    return [
      { x: rect.x, y: rect.y, w: head, h: rect.h },
      {
        x: rect.x + head + thickness,
        y: rect.y,
        w: Math.max(0, rect.w - head - thickness),
        h: rect.h,
      },
    ];
  }
  const avail = Math.max(0, rect.h - thickness);
  const head = avail * ratio;
  return [
    { x: rect.x, y: rect.y, w: rect.w, h: head },
    {
      x: rect.x,
      y: rect.y + head + thickness,
      w: rect.w,
      h: Math.max(0, rect.h - head - thickness),
    },
  ];
}

/// 按路径更新布局树中的比例（不可变更新）
export function updateRatio(node: SplitNode, path: string, ratio: number): SplitNode {
  if (path === "") {
    return node.kind === "split" ? { ...node, ratio } : node;
  }
  if (node.kind === "pane") return node;
  const head = path[0];
  const rest = path.slice(1);
  if (head === "t") return { ...node, top: updateRatio(node.top, rest, ratio) };
  return { ...node, bottom: updateRatio(node.bottom, rest, ratio) };
}

/// 分屏容器：按布局树渲染窗格与分隔条；拖动只动指示线，松手才提交比例
export default function SplitLayout({ node, paneKey, renderPane, onRatio, hostRef }: Props) {
  const hostElRef = useRef<HTMLDivElement | null>(null);
  const [size, setSize] = useState({ w: 0, h: 0 });
  /// 拖动中只记录预览比例；命中区固定，指示线按比例偏移
  const [drag, setDrag] = useState<{ path: string; ratio: number } | null>(null);
  const dragRef = useRef<{
    path: string;
    axis: SplitAxis;
    /// 容器起点（视口坐标）：指针也用视口坐标，避免局部坐标混用
    containerStart: number;
    avail: number;
    /// 按下点与线中心的偏移：首帧不把线硬拉到指针正下方
    grabOffset: number;
    lastRatio: number;
    moved: boolean;
  } | null>(null);

  useEffect(() => {
    const host = hostElRef.current;
    if (!host) return;
    const observer = new ResizeObserver(() => {
      const rect = host.getBoundingClientRect();
      setSize((prev) =>
        Math.abs(prev.w - rect.width) > 0.5 || Math.abs(prev.h - rect.height) > 0.5
          ? { w: rect.width, h: rect.height }
          : prev,
      );
    });
    observer.observe(host);
    return () => observer.disconnect();
  }, []);

  function resetDrag() {
    dragRef.current = null;
    setDrag(null);
  }

  // 切窗口/系统手势打断时不触发 pointerup，主动清理，避免下次拖动首帧跳变
  useEffect(() => {
    window.addEventListener("blur", resetDrag);
    return () => window.removeEventListener("blur", resetDrag);
  }, []);

  const container: Rect = { x: 0, y: 0, w: size.w, h: size.h };
  const panes = layoutPanes(node, container);
  const dividers = collectDividers(node, container);

  function beginDrag(event: ReactPointerEvent<HTMLDivElement>, divider: DividerItem) {
    if (event.button !== 0) return;
    const host = hostElRef.current;
    if (!host) return;
    event.preventDefault();
    event.currentTarget.setPointerCapture(event.pointerId);
    const hostRect = host.getBoundingClientRect();
    const horizontal = divider.axis === "horizontal";
    const containerStart =
      (horizontal ? hostRect.left : hostRect.top) +
      (horizontal ? divider.container.x : divider.container.y);
    const extent = horizontal ? divider.container.w : divider.container.h;
    const avail = Math.max(1, extent - SPLIT_THICKNESS);
    const pointer = horizontal ? event.clientX : event.clientY;
    // 线中心 = 缝隙起点 + 缝隙厚度一半
    const lineCenter =
      containerStart + divider.ratio * avail + SPLIT_THICKNESS / 2;
    dragRef.current = {
      path: divider.path,
      axis: divider.axis,
      containerStart,
      avail,
      grabOffset: pointer - lineCenter,
      lastRatio: divider.ratio,
      moved: false,
    };
    setDrag({ path: divider.path, ratio: divider.ratio });
  }

  function moveDrag(event: ReactPointerEvent<HTMLDivElement>) {
    const session = dragRef.current;
    if (!session) return;
    const pointer =
      (session.axis === "horizontal" ? event.clientX : event.clientY) -
      session.grabOffset;
    const ratio = Math.min(
      0.9,
      Math.max(0.1, (pointer - session.containerStart) / session.avail),
    );
    if (Math.abs(ratio - session.lastRatio) > 0.0005) session.moved = true;
    session.lastRatio = ratio;
    setDrag({ path: session.path, ratio });
  }

  function endDrag() {
    const session = dragRef.current;
    if (!session) return;
    // 纯点击不写回比例，省一次布局刷新
    if (session.moved) onRatio(session.path, session.lastRatio);
    resetDrag();
  }

  return (
    <div
      className="split-host"
      ref={(el) => {
        hostElRef.current = el;
        if (hostRef) hostRef.current = el;
      }}
      onPointerMove={moveDrag}
      onPointerUp={endDrag}
      onPointerCancel={resetDrag}
    >
      {panes.map((pane) => (
        <div
          key={paneKey(pane.index)}
          className="split-pane"
          style={{
            position: "absolute",
            left: pane.rect.x,
            top: pane.rect.y,
            width: pane.rect.w,
            height: pane.rect.h,
          }}
        >
          {renderPane(pane.index)}
        </div>
      ))}
      {dividers.map((divider) => {
        const horizontal = divider.axis === "horizontal";
        const active = drag?.path === divider.path;
        const extent = horizontal ? divider.container.w : divider.container.h;
        const avail = Math.max(1, extent - SPLIT_THICKNESS);
        const offset = active && drag ? (drag.ratio - divider.ratio) * avail : 0;
        return (
          <div
            key={divider.path}
            className={`split-divider ${divider.axis} ${active ? "active" : ""}`}
            style={{
              position: "absolute",
              left: horizontal
                ? divider.rect.x - (HOTSPOT - SPLIT_THICKNESS) / 2
                : divider.rect.x,
              top: horizontal
                ? divider.rect.y
                : divider.rect.y - (HOTSPOT - SPLIT_THICKNESS) / 2,
              width: horizontal ? HOTSPOT : divider.rect.w,
              height: horizontal ? divider.rect.h : HOTSPOT,
            }}
            onPointerDown={(event) => beginDrag(event, divider)}
          >
            <div
              className="split-divider-line"
              style={
                horizontal
                  ? { transform: `translate(-50%, 0) translateX(${offset}px)` }
                  : { transform: `translate(0, -50%) translateY(${offset}px)` }
              }
            />
          </div>
        );
      })}
    </div>
  );
}

/// 分隔条收集（带路径：t=上半/左半，b=下半/右半）
function collectDividers(node: SplitNode, container: Rect): DividerItem[] {
  const out: DividerItem[] = [];
  walk(node, container, "");
  return out;

  function walk(current: SplitNode, rect: Rect, path: string) {
    if (current.kind === "pane") return;
    const [first, second] = childRects(rect, current.axis, current.ratio, SPLIT_THICKNESS);
    const horizontal = current.axis === "horizontal";
    out.push({
      path,
      axis: current.axis,
      ratio: current.ratio,
      container: rect,
      rect: horizontal
        ? { x: first.x + first.w, y: rect.y, w: SPLIT_THICKNESS, h: rect.h }
        : { x: rect.x, y: first.y + first.h, w: rect.w, h: SPLIT_THICKNESS },
    });
    walk(current.top, first, `${path}t`);
    walk(current.bottom, second, `${path}b`);
  }
}
