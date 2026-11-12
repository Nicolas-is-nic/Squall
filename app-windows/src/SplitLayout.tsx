import { useEffect, useRef, useState } from "react";
import type { PointerEvent as ReactPointerEvent, ReactNode } from "react";
import type { SplitAxis, SplitNode } from "./types";

type Rect = { x: number; y: number; w: number; h: number };

type PaneItem = { index: number; rect: Rect };
type DividerItem = {
  path: string;
  axis: SplitAxis;
  rect: Rect;
  /// 分隔条轴向坐标（拖动基准）
  base: number;
  containerStart: number;
  containerSize: number;
};

type Props = {
  node: SplitNode;
  /// 窗格稳定键（传窗格 id）：增删窗格时其余窗格视图身份不变，不重建终端
  paneKey: (index: number) => string;
  /// 窗格内容渲染（index 对应 panes 下标）
  renderPane: (index: number) => ReactNode;
  /// 拖动结束提交新比例（path 定位 split 节点）
  onRatio: (path: string, ratio: number) => void;
};

/// 布局树 → 窗格矩形列表（对齐 macOS SplitLayoutView 的扁平化渲染：
/// 窗格按矩形 absolute 摆放，布局树形变不重建终端组件）
export function layoutPanes(node: SplitNode, container: Rect): PaneItem[] {
  const out: PaneItem[] = [];
  walk(node, container);
  return out;

  function walk(current: SplitNode, rect: Rect) {
    if (current.kind === "pane") {
      out.push({ index: current.index, rect });
      return;
    }
    const first: Rect =
      current.axis === "horizontal"
        ? { ...rect, w: rect.w * current.ratio }
        : { ...rect, h: rect.h * current.ratio };
    const second: Rect =
      current.axis === "horizontal"
        ? { x: rect.x + rect.w * current.ratio, y: rect.y, w: rect.w * (1 - current.ratio), h: rect.h }
        : { x: rect.x, y: rect.y + rect.h * current.ratio, w: rect.w, h: rect.h * (1 - current.ratio) };
    walk(current.top, first);
    walk(current.bottom, second);
  }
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
export default function SplitLayout({ node, paneKey, renderPane, onRatio }: Props) {
  const hostRef = useRef<HTMLDivElement | null>(null);
  const [size, setSize] = useState({ w: 0, h: 0 });
  const [drag, setDrag] = useState<{ path: string; axis: SplitAxis; base: number; delta: number } | null>(
    null,
  );

  useEffect(() => {
    const host = hostRef.current;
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

  const container: Rect = { x: 0, y: 0, w: size.w, h: size.h };
  const panes = layoutPanes(node, container);
  const dividers = collectDividers(node, container);

  function onPointerMove(event: ReactPointerEvent) {
    if (!drag) return;
    const pos = drag.axis === "horizontal" ? event.clientX : event.clientY;
    setDrag({ ...drag, delta: pos - drag.base });
  }

  function onPointerUp() {
    if (!drag) return;
    const divider = dividers.find((item) => item.path === drag.path);
    if (divider && divider.containerSize > 0) {
      const raw = (divider.base + drag.delta - divider.containerStart) / divider.containerSize;
      const ratio = Math.min(0.85, Math.max(0.15, raw));
      onRatio(drag.path, ratio);
    }
    setDrag(null);
  }

  return (
    <div className="split-host" ref={hostRef} onPointerMove={onPointerMove} onPointerUp={onPointerUp}>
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
        const delta = drag?.path === divider.path ? drag.delta : 0;
        const rect = { ...divider.rect };
        if (divider.axis === "horizontal") rect.x += delta;
        else rect.y += delta;
        return (
          <div
            key={divider.path}
            className={`split-divider ${divider.axis} ${drag?.path === divider.path ? "active" : ""}`}
            style={{ position: "absolute", left: rect.x, top: rect.y, width: rect.w, height: rect.h }}
            onPointerDown={(event) => {
              event.preventDefault();
              // 捕获指针：宿主外松手也能收到 pointerup，避免拖动态滞留
              event.currentTarget.setPointerCapture(event.pointerId);
              setDrag({ path: divider.path, axis: divider.axis, base: divider.base, delta: 0 });
            }}
          />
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
    const axis = current.axis;
    if (axis === "horizontal") {
      const x = rect.x + rect.w * current.ratio;
      out.push({
        path,
        axis,
        rect: { x: x - 2, y: rect.y, w: 4, h: rect.h },
        base: x,
        containerStart: rect.x,
        containerSize: rect.w,
      });
    } else {
      const y = rect.y + rect.h * current.ratio;
      out.push({
        path,
        axis,
        rect: { x: rect.x, y: y - 2, w: rect.w, h: 4 },
        base: y,
        containerStart: rect.y,
        containerSize: rect.h,
      });
    }
    const first: Rect =
      axis === "horizontal"
        ? { ...rect, w: rect.w * current.ratio }
        : { ...rect, h: rect.h * current.ratio };
    const second: Rect =
      axis === "horizontal"
        ? { x: rect.x + rect.w * current.ratio, y: rect.y, w: rect.w * (1 - current.ratio), h: rect.h }
        : { x: rect.x, y: rect.y + rect.h * current.ratio, w: rect.w, h: rect.h * (1 - current.ratio) };
    walk(current.top, first, `${path}t`);
    walk(current.bottom, second, `${path}b`);
  }
}
