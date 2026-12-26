import { useState } from "react";
import { useT } from "./L10n";

/// 传输条目状态
export type TransferState = "queued" | "running" | "done" | "failed" | "paused" | "cancelled";

/// 传输条目（窗口级队列成员；sessionId 用于多会话双键归属）
export type TransferItem = {
  id: string;
  sessionId: number;
  taskId?: number;
  kind: "upload" | "download";
  name: string;
  localPath: string;
  remotePath: string;
  total: number;
  offset: number;
  transferred: number;
  speed: number;
  state: TransferState;
  creating?: boolean;
  batchResult?: (state: "done" | "failed" | "cancelled", message: string) => void;
  message: string;
  /// 完成/失败时间戳（毫秒）：非空即处于 4 秒停留期，由队列清扫
  finishedAt?: number;
  /// 暂停时间戳：超过 30 秒未收到取消回执时置 stalled（只切文案，不清 taskId）
  pausedAt?: number;
  stalled?: boolean;
  /// 完成回调（外部编辑器下载等待用）：仅 finish/cancel/cancelQueued/dropSession/派发失败触发一次
  onFinish?: (ok: boolean) => void;
};

/// 传输历史记录（localStorage 持久化形态）
export type HistoryEntry = {
  kind: "upload" | "download";
  name: string;
  size: number;
  ok: boolean;
  message: string;
  at: number;
};

export function percent(item: TransferItem): number {
  if (!item.total) return 0;
  return Math.min(100, Math.floor((item.transferred / item.total) * 100));
}

export function formatSize(size: number): string {
  if (!size) return "0 B";
  const units = ["B", "KB", "MB", "GB", "TB"];
  let value = size;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit += 1;
  }
  return `${value >= 100 ? Math.round(value) : Math.round(value * 10) / 10} ${units[unit]}`;
}

type FloatProps = {
  items: TransferItem[];
  history: HistoryEntry[];
  onClearHistory?: () => void;
  onPause: (item: TransferItem) => void;
  onResume: (item: TransferItem) => void;
  onCancel: (item: TransferItem) => void;
  onCancelQueued: () => void;
};

/// 行显示优先级 running > paused > queued > done/failed，同组保持入队顺序
const STATE_RANK: Record<TransferState, number> = {
  running: 0,
  paused: 1,
  queued: 2,
  done: 3,
  failed: 3,
  cancelled: 4,
};

const MAX_ROWS = 3;

/// 传输浮窗（窗口级，对齐 macOS TransferFloatView 1.0.0）：表头计数 + 最多 3 行 + 排队汇总行
/// 串行调度，同一时刻只有一行 running；完成/失败停留 4 秒
export default function TransferFloat({
  items,
  history,
  onClearHistory,
  onPause,
  onResume,
  onCancel,
  onCancelQueued,
}: FloatProps) {
  const [expanded, setExpanded] = useState(false);
  const t = useT();

  // 无条目且历史面板收起时整体不渲染（历史展开时保留，方便回看）
  if (items.length === 0 && !expanded) return null;

  const running = items.filter((item) => item.state === "running").length;
  const queued = items.filter((item) => item.state === "queued").length;
  // 稳定排序：同组内保持队列顺序
  const ordered = items
    .map((item, index) => ({ item, index }))
    .sort((a, b) => STATE_RANK[a.item.state] - STATE_RANK[b.item.state] || a.index - b.index)
    .map((entry) => entry.item);
  const shown = ordered.slice(0, MAX_ROWS);
  const shownQueued = shown.filter((item) => item.state === "queued").length;
  const moreQueued = Math.max(0, queued - shownQueued);

  return (
    <div className="transfer-float">
      {expanded && (
        <div className="transfer-history">
          <div className="transfer-history-head">
            <span>{t("transfer.history")}</span>
            <span>
              {onClearHistory && history.length > 0 && (
                <button className="transfer-clear" onClick={onClearHistory}>
                  {t("transfer.clear")}
                </button>
              )}
            </span>
          </div>
          {history.length === 0 && <div className="sftp-hint">{t("transfer.empty")}</div>}
          {history.slice(0, 20).map((entry, index) => (
            <div className="transfer-history-row" key={`${entry.at}-${index}`}>
              <span>{entry.kind === "upload" ? "↑" : "↓"}</span>
              <span className="transfer-history-name">{entry.name}</span>
              <span className={entry.ok ? "ok" : "err"}>
                {entry.ok ? t("transfer.done") : entry.message || t("transfer.state.failed")}
              </span>
            </div>
          ))}
        </div>
      )}

      <div className="transfer-list">
        <div className="transfer-list-head">
          <span className="transfer-list-title">{t("transfer.list")}</span>
          <span className="transfer-counts">
            {running > 0 && t("transfer.count.running", running)}
            {running > 0 && queued > 0 && " · "}
            {queued > 0 && t("transfer.count.queued", queued)}
          </span>
          <button className="transfer-history-btn" onClick={() => setExpanded((value) => !value)}>
            {t("transfer.history")}
          </button>
        </div>

        {shown.map((item) => (
          <div className={`transfer-row ${item.state}`} key={item.id}>
            <div className="transfer-row-head">
              <span className="transfer-kind">{item.kind === "upload" ? "↑" : "↓"}</span>
              <span className="transfer-name" title={item.name}>
                {item.name}
              </span>
              <span className="transfer-percent">
                {item.state === "queued" ? "-" : `${percent(item)}%`}
              </span>
            </div>
            <div className="transfer-bar">
              <div style={{ width: item.state === "queued" ? 0 : `${percent(item)}%` }} />
            </div>
            <div className="transfer-row-foot">
              <span className={`transfer-state ${item.stalled ? "alert" : ""}`} title={item.message}>
                {stateText(item, t)}
              </span>
              {item.state === "running" && item.speed > 0 && (
                <span className="transfer-speed">{formatSize(item.speed)}/s</span>
              )}
              <span className="spacer" />
              {item.state === "running" && (
                <>
                  <button onClick={() => onPause(item)}>{t("transfer.pause")}</button>
                  <button className="danger-text" onClick={() => onCancel(item)}>
                    {t("transfer.cancel")}
                  </button>
                </>
              )}
              {item.state === "paused" && (
                <>
                  <button disabled={item.creating || item.taskId !== undefined} onClick={() => onResume(item)}>
                    {t("transfer.resume")}
                  </button>
                  <button className="danger-text" onClick={() => onCancel(item)}>
                    {t("transfer.cancel")}
                  </button>
                </>
              )}
              {item.state === "queued" && (
                <button className="danger-text" onClick={() => onCancel(item)}>
                  {t("transfer.cancel")}
                </button>
              )}
            </div>
          </div>
        ))}

        {moreQueued > 0 && (
          <div className="transfer-more">
            <span>{t("transfer.more", moreQueued)}</span>
            <button onClick={onCancelQueued}>{t("transfer.cancelQueued")}</button>
          </div>
        )}
      </div>
    </div>
  );
}

function stateText(item: TransferItem, t: ReturnType<typeof useT>): string {
  switch (item.state) {
    case "running":
      return t("transfer.state.running");
    case "paused":
      if (item.stalled) return t("transfer.state.pauseStalled");
      return item.creating || item.taskId !== undefined ? t("transfer.state.pausing") : t("transfer.state.paused");
    case "queued":
      return t("transfer.state.queued");
    case "done":
      return t("transfer.done");
    case "failed":
      return item.message ? `${t("transfer.state.failed")} · ${item.message}` : t("transfer.state.failed");
    default:
      return "";
  }
}
