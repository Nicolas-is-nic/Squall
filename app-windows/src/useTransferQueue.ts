import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { useEffect, useRef, useState } from "react";
import type { HistoryEntry, TransferItem } from "./TransferFloat";

const HISTORY_KEY = "squall.transferHistory";

/// 窗口级传输队列（对齐 macOS TransferQueue）：串行执行、暂停=取消+记偏移、(sessionId, taskId) 双键归属
/// SFTP 面板只负责派发任务，队列与浮窗跨 tab 常驻
export function useTransferQueue() {
  const [items, setItems] = useState<TransferItem[]>([]);
  const [history, setHistory] = useState<HistoryEntry[]>([]);
  const queueRef = useRef<TransferItem[]>([]);
  /// 完成事件早于 taskId 回填时的缓存
  const doneCache = useRef<Map<string, { ok: boolean; code?: number; message?: string }>>(new Map());
  /// 会话完成回调（SftpPanel 注册）：上传完成后刷新远程目录、下载完成后刷新本地目录
  const refreshHooks = useRef<Map<number, (kind: "upload" | "download") => void>>(new Map());

  function setQueue(next: TransferItem[]) {
    queueRef.current = next;
    setItems(next);
  }

  function patchQueue(fn: (entries: TransferItem[]) => TransferItem[]) {
    setQueue(fn(queueRef.current));
  }

  function historyPush(item: TransferItem, ok: boolean, message: string) {
    const entry: HistoryEntry = {
      kind: item.kind,
      name: item.name,
      size: item.total,
      ok,
      message,
      at: Math.floor(Date.now() / 1000),
    };
    setHistory((prev) => {
      const next = [entry, ...prev].slice(0, 200);
      try {
        localStorage.setItem(HISTORY_KEY, JSON.stringify(next));
      } catch {
        // 忽略存储失败
      }
      return next;
    });
  }

  /// 注册会话完成回调，返回注销函数
  function registerRefresh(sessionId: number, fn: (kind: "upload" | "download") => void) {
    refreshHooks.current.set(sessionId, fn);
    return () => {
      refreshHooks.current.delete(sessionId);
    };
  }

  function enqueue(
    sessionId: number,
    kind: "upload" | "download",
    localPathValue: string,
    remotePathValue: string,
    total: number,
    offset: number,
  ) {
    const item: TransferItem = {
      id: crypto.randomUUID(),
      sessionId,
      taskId: undefined,
      kind,
      name: kind === "upload" ? baseName(localPathValue) : baseName(remotePathValue),
      localPath: localPathValue,
      remotePath: remotePathValue,
      total,
      offset,
      transferred: offset,
      speed: 0,
      state: "queued",
      message: "",
    };
    setQueue([...queueRef.current, item]);
    void pump();
  }

  async function pump() {
    if (queueRef.current.some((item) => item.state === "running")) return;
    const item = queueRef.current.find((entry) => entry.state === "queued");
    if (!item) return;
    patchQueue((entries) =>
      entries.map((entry) => (entry.id === item.id ? { ...entry, state: "running" } : entry)),
    );
    try {
      const taskId = await invoke<number>("sftp_task_new", {
        sessionId: item.sessionId,
        taskJson: JSON.stringify({
          kind: item.kind,
          local: item.localPath,
          remote: item.remotePath,
          offset: item.offset,
        }),
      });
      // 任务受理期间用户已暂停/取消：立即撤销刚创建的任务
      const current = queueRef.current.find((entry) => entry.id === item.id);
      if (!current || current.state !== "running") {
        await invoke("transfer_cancel", { sessionId: item.sessionId, taskId }).catch(() => {});
        return;
      }
      patchQueue((entries) =>
        entries.map((entry) => (entry.id === item.id ? { ...entry, taskId } : entry)),
      );
      const cached = doneCache.current.get(`${item.sessionId}:${taskId}`);
      if (cached) {
        doneCache.current.delete(`${item.sessionId}:${taskId}`);
        finishTransfer(item.sessionId, taskId, cached.ok, cached.code, cached.message);
      }
    } catch (error) {
      const text = String(error);
      patchQueue((entries) => entries.filter((entry) => entry.id !== item.id));
      historyPush({ ...item, state: "failed", message: text }, false, text);
      void pump();
    }
  }

  function finishTransfer(sessionId: number, taskId: number, ok: boolean, code?: number, message?: string) {
    const item = queueRef.current.find(
      (entry) => entry.taskId === taskId && entry.sessionId === sessionId,
    );
    if (!item) return;
    if (ok) {
      patchQueue((entries) => entries.filter((entry) => entry.id !== item.id));
      historyPush(item, true, "");
      refreshHooks.current.get(sessionId)?.(item.kind);
      void pump();
      return;
    }
    if (code === 4004 && item.state === "paused") {
      // 暂停触发的取消：保留偏移，等续传重新入队
      patchQueue((entries) =>
        entries.map((entry) => (entry.id === item.id ? { ...entry, taskId: undefined } : entry)),
      );
      return;
    }
    if (code === 4004) {
      patchQueue((entries) => entries.filter((entry) => entry.id !== item.id));
      historyPush(item, false, "已取消");
      void pump();
      return;
    }
    const text = message || "传输失败";
    patchQueue((entries) => entries.filter((entry) => entry.id !== item.id));
    historyPush({ ...item, state: "failed", message: text }, false, text);
    void pump();
  }

  async function pauseTransfer(item: TransferItem) {
    const taskId = item.taskId;
    patchQueue((entries) =>
      entries.map((entry) =>
        entry.id === item.id
          ? { ...entry, state: "paused", offset: entry.transferred, taskId: undefined }
          : entry,
      ),
    );
    if (taskId !== undefined) {
      await invoke("transfer_cancel", { sessionId: item.sessionId, taskId }).catch(() => {});
    }
    // 暂停不阻塞队列：立即驱动下一个 queued 任务
    void pump();
  }

  async function resumeTransfer(item: TransferItem) {
    patchQueue((entries) =>
      entries.map((entry) => (entry.id === item.id ? { ...entry, state: "queued" } : entry)),
    );
    void pump();
  }

  async function cancelTransfer(item: TransferItem) {
    if (item.taskId !== undefined) {
      await invoke("transfer_cancel", { sessionId: item.sessionId, taskId: item.taskId }).catch(
        () => {},
      );
    }
    patchQueue((entries) => entries.filter((entry) => entry.id !== item.id));
    void pump();
  }

  function clearHistory() {
    setHistory([]);
    try {
      localStorage.removeItem(HISTORY_KEY);
    } catch {
      // 忽略存储失败
    }
  }

  // 事件泵：接收全部会话的进度与完成事件，按 (sessionId, taskId) 双键归属
  useEffect(() => {
    let unlisten: (() => void) | undefined;
    let disposed = false;
    void listen<{ session_id: number; client_key: string; event: string }>(
      "squall://event",
      (event) => {
        try {
          const envelope = JSON.parse(event.payload.event) as {
            type?: string;
            payload?: Record<string, unknown>;
          };
          const payload = envelope.payload ?? {};
          const sessionId = event.payload.session_id;
          if (envelope.type === "sftp_task_progress") {
            const taskId = payload.task_id as number | undefined;
            if (typeof taskId !== "number") return;
            patchQueue((entries) =>
              entries.map((entry) =>
                entry.taskId === taskId && entry.sessionId === sessionId
                  ? {
                      ...entry,
                      transferred: (payload.transferred as number) ?? entry.transferred,
                      total: Math.max(entry.total, (payload.total as number) ?? 0),
                      speed: (payload.speed_bps as number) ?? entry.speed,
                    }
                  : entry,
              ),
            );
          } else if (envelope.type === "sftp_task_done") {
            const taskId = payload.task_id as number | undefined;
            if (typeof taskId !== "number") return;
            const ok = payload.ok === true;
            const known = queueRef.current.some(
              (entry) => entry.taskId === taskId && entry.sessionId === sessionId,
            );
            if (known) {
              finishTransfer(
                sessionId,
                taskId,
                ok,
                payload.code as number | undefined,
                payload.message as string | undefined,
              );
            } else {
              // 缓存早到的完成事件；上限清理防取消任务无限堆积
              if (doneCache.current.size > 128) {
                const oldest = doneCache.current.keys().next().value;
                if (oldest !== undefined) doneCache.current.delete(oldest);
              }
              doneCache.current.set(`${sessionId}:${taskId}`, {
                ok,
                code: payload.code as number | undefined,
                message: payload.message as string | undefined,
              });
            }
          }
        } catch {
          // 事件格式异常时忽略
        }
      },
    ).then((fn) => {
      if (disposed) fn();
      else unlisten = fn;
    });
    return () => {
      disposed = true;
      unlisten?.();
    };
    // 仅挂载一次
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  // 历史装载
  useEffect(() => {
    try {
      const raw = localStorage.getItem(HISTORY_KEY);
      if (raw) setHistory(JSON.parse(raw) as HistoryEntry[]);
    } catch {
      // 忽略损坏的历史
    }
  }, []);

  return {
    items,
    history,
    enqueue,
    pauseTransfer,
    resumeTransfer,
    cancelTransfer,
    pushHistory: historyPush,
    registerRefresh,
    clearHistory,
  };
}

export type TransferQueueApi = ReturnType<typeof useTransferQueue>;

function baseName(path: string): string {
  const parts = path.split(/[\\/]/);
  return parts[parts.length - 1] || path;
}
