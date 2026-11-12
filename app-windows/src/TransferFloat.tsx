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
  message: string;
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
};

/// 传输浮窗（窗口级，对齐 macOS TransferFloatView）：切 tab / 回终端仍常驻
export default function TransferFloat({ items, history, onClearHistory, onPause, onResume, onCancel }: FloatProps) {
  const [expanded, setExpanded] = useState(false);
  const t = useT();
  // 先展示进行中的任务；全部暂停时才展示首个暂停项
  const active =
    items.find((item) => item.state === "running") ?? items.find((item) => item.state === "paused");
  const queued = items.filter((item) => item.state === "queued").length;
  if (!active && !expanded && queued === 0) return null;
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
              <button onClick={() => setExpanded(false)}></button>
            </span>
          </div>
          {history.length === 0 && <div className="sftp-hint">{t("transfer.empty")}</div>}
          {history.slice(0, 20).map((entry, index) => (
            <div className="transfer-history-row" key={`${entry.at}-${index}`}>
              <span>{entry.kind === "upload" ? "↑" : "↓"}</span>
              <span className="transfer-history-name">{entry.name}</span>
              <span className={entry.ok ? "ok" : "err"}>{entry.ok ? t("transfer.done") : entry.message || t("xfer.zmodem.failed")}</span>
            </div>
          ))}
        </div>
      )}
      {active ? (
        <div className="transfer-card">
          <div className="transfer-card-head">
            <span className="transfer-kind">{active.kind === "upload" ? "↑" : "↓"}</span>
            <span className="transfer-name">{active.name}</span>
            <span className="transfer-percent">{percent(active)}%</span>
          </div>
          <div className="transfer-bar">
            <div style={{ width: `${percent(active)}%` }} />
          </div>
          <div className="transfer-card-foot">
            <button onClick={() => (active.state === "paused" ? onResume(active) : onPause(active))}>
              {active.state === "paused" ? t("transfer.resume") : t("transfer.pause")}
            </button>
            <button className="danger-text" onClick={() => onCancel(active)}>
              取消
            </button>
            <span className="transfer-meta">
              {formatSize(active.transferred)} / {formatSize(active.total)}
              {active.speed > 0 ? ` · ${formatSize(active.speed)}/s` : ""}
            </span>
            <button className="transfer-expand" onClick={() => setExpanded((value) => !value)}>
              {expanded ? "-" : t("transfer.history")}
            </button>
          </div>
        </div>
      ) : (
        <button className="transfer-idle" onClick={() => setExpanded((value) => !value)}>
          传输列表（{queued}）
        </button>
      )}
    </div>
  );
}
