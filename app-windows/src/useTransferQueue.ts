import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { useEffect, useRef, useState } from "react";
import { makeT } from "./L10n";
import type { HistoryEntry, TransferItem } from "./TransferFloat";
import { targetKey } from "./SftpBatch";

const HISTORY_KEY = "squall.transferHistory";

/// 窗口级传输队列（对齐 macOS TransferQueue）：串行执行、暂停=取消+记偏移、(sessionId, taskId) 双键归属
/// SFTP 面板只负责派发任务，队列与浮窗跨 tab 常驻
/// lang 由 App 显式传入：App 自身在 LanguageContext.Provider 之外，useT 只会读到默认 zh
export function useTransferQueue(lang: string) {
  const t = makeT(lang);
  const [items, setItems] = useState<TransferItem[]>([]);
  const [history, setHistory] = useState<HistoryEntry[]>([]);
  const queueRef = useRef<TransferItem[]>([]);
  const endedSessions = useRef<Set<number>>(new Set());
  const reserved = useRef(new Set<string>());
  const preparing = useRef(new Map<number, () => void>());

  function occupied(key: string) {
    return reserved.current.has(key) || queueRef.current.some((item) =>
      !item.finishedAt && targetKey(item.kind, item.sessionId, item.kind === "upload" ? item.remotePath : item.localPath) === key);
  }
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

  /// 完成回调只触发一次：先摘除再调用，避免重入/重复结算（外部编辑器下载等待用）
  function settle(id: string, ok: boolean) {
    const entry = queueRef.current.find((item) => item.id === id);
    if (!entry) return;
    const result = entry.batchResult;
    entry.batchResult = undefined;
    result?.(ok ? "done" : entry.state === "failed" ? "failed" : "cancelled", entry.message);
    if (!entry.onFinish) return;
    const callback = entry.onFinish;
    entry.onFinish = undefined;
    try {
      callback(ok);
    } catch {
      // 回调异常不拖垮队列
    }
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
    onFinish?: (ok: boolean) => void,
    displayName?: string,
    batchResult?: TransferItem["batchResult"],
  ) {
    if (endedSessions.current.has(sessionId)) {
      batchResult?.("cancelled", "");
      onFinish?.(false);
      return;
    }
    if (!batchResult && occupied(targetKey(kind, sessionId, kind === "upload" ? remotePathValue : localPathValue))) {
      onFinish?.(false);
      return;
    }
    const item: TransferItem = {
      id: crypto.randomUUID(),
      sessionId,
      taskId: undefined,
      kind,
      name: displayName ?? (kind === "upload" ? baseName(localPathValue) : baseName(remotePathValue)),
      localPath: localPathValue,
      remotePath: remotePathValue,
      total,
      offset,
      transferred: offset,
      speed: 0,
      state: "queued",
      message: "",
      onFinish,
      batchResult,
    };
    setQueue([...queueRef.current, item]);
    void pump();
  }

  async function pump() {
    if (queueRef.current.some((item) => item.state === "running")) return;
    // 跳过 taskId 尚未清空的条目（暂停取消回执未到时不得重复派发）
    const item = queueRef.current.find(
      (entry) => entry.state === "queued" && entry.taskId === undefined,
    );
    if (!item) return;
    patchQueue((entries) =>
      entries.map((entry) => (entry.id === item.id ? { ...entry, state: "running", creating: true } : entry)),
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
      if (!current) {
        await invoke("transfer_cancel", { sessionId: item.sessionId, taskId }).catch(() => {});
        return;
      }
      patchQueue((entries) =>
        entries.map((entry) => (entry.id === item.id ? { ...entry, taskId, creating: false } : entry)),
      );
      const cached = doneCache.current.get(`${item.sessionId}:${taskId}`);
      if (cached) {
        doneCache.current.delete(`${item.sessionId}:${taskId}`);
        finishTransfer(item.sessionId, taskId, cached.ok, cached.code, cached.message);
      } else if (current.state === "paused" || current.state === "cancelled") {
        await invoke("transfer_cancel", { sessionId: item.sessionId, taskId }).catch(() => {});
      }
    } catch (error) {
      const current = queueRef.current.find((entry) => entry.id === item.id);
      if (!current) return;
      if (current.state === "cancelled") {
        finishCancellation(current);
        return;
      }
      // 派发失败：不静默吞掉，进入 4 秒失败停留态让用户看见原因
      markFailed(item, String(error));
    }
  }

  /// 置失败停留态（4 秒后由清扫循环移除），并写历史
  function markFailed(item: TransferItem, text: string) {
    patchQueue((entries) =>
      entries.map((entry) =>
        entry.id === item.id
          ? {
              ...entry,
              state: "failed",
              creating: false,
              message: text,
              taskId: undefined,
              speed: 0,
              finishedAt: Date.now(),
            }
          : entry,
      ),
    );
    historyPush({ ...item, state: "failed", message: text }, false, text);
    settle(item.id, false);
    void pump();
  }

  function finishCancellation(item: TransferItem) {
    settle(item.id, false);
    patchQueue((entries) => entries.filter((entry) => entry.id !== item.id));
    historyPush(item, false, t("transfer.cancelledMsg"));
    void pump();
  }

  function finishTransfer(sessionId: number, taskId: number, ok: boolean, code?: number, message?: string) {
    const item = queueRef.current.find(
      (entry) => entry.taskId === taskId && entry.sessionId === sessionId,
    );
    if (!item) {
      // 条目已被其他路径移除：仍要驱动队列，避免停摆
      void pump();
      return;
    }
    if (item.state === "cancelled") {
      finishCancellation(item);
      return;
    }
    if (ok) {
      patchQueue((entries) =>
        entries.map((entry) =>
          entry.id === item.id
            ? {
                ...entry,
                state: "done",
                transferred: entry.total,
                taskId: undefined,
                speed: 0,
                finishedAt: Date.now(),
              }
            : entry,
        ),
      );
      historyPush({ ...item, transferred: item.total }, true, "");
      if (!item.batchResult) refreshHooks.current.get(sessionId)?.(item.kind);
      settle(item.id, true);
      void pump();
      return;
    }
    if (code === 4004 && item.state === "paused") {
      // 暂停触发的取消：保留偏移，等续传重新入队
      patchQueue((entries) =>
        entries.map((entry) =>
          entry.id === item.id
            ? { ...entry, taskId: undefined, pausedAt: undefined, stalled: false }
            : entry,
        ),
      );
      void pump();
      return;
    }
    if (code === 4004) {
      finishCancellation(item);
      return;
    }
    markFailed(item, message || t("transfer.failedMsg"));
  }

  async function pauseTransfer(item: TransferItem) {
    const current = queueRef.current.find((entry) => entry.id === item.id);
    if (current?.state !== "running") return;
    const taskId = current.taskId;
    // 保留 taskId 直到 4004 回执（对齐 macOS）：期间「继续」置灰，
    // 避免用户在取消回执到达前续传，两个任务同时 append 同一个本地文件
    patchQueue((entries) =>
      entries.map((entry) =>
        entry.id === item.id
          ? { ...entry, state: "paused", offset: entry.transferred, pausedAt: Date.now(), stalled: false }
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
    // 进度用上次已知值，核心核对实际残片后从正确位置续传。
    const current = queueRef.current.find((entry) => entry.id === item.id);
    if (current?.state !== "paused" || current.creating || current.taskId !== undefined) return;
    const offset = current.offset;
    patchQueue((entries) =>
      entries.map((entry) =>
        entry.id === item.id
          ? {
              ...entry,
              state: "queued",
              offset,
              transferred: offset,
              pausedAt: undefined,
              stalled: false,
            }
          : entry,
      ),
    );
    void pump();
  }

  async function cancelTransfer(item: TransferItem) {
    const current = queueRef.current.find((entry) => entry.id === item.id);
    if (!current || current.finishedAt !== undefined || current.state === "cancelled") return;
    if (current.creating || current.taskId !== undefined) {
      const callback = current.onFinish;
      patchQueue((entries) => entries.map((entry) => entry.id === item.id
        ? { ...entry, state: "cancelled", onFinish: undefined } : entry));
      callback?.(false);
      if (current.taskId !== undefined) {
        await invoke("transfer_cancel", { sessionId: current.sessionId, taskId: current.taskId }).catch(() => {});
      }
    } else {
      settle(item.id, false);
      patchQueue((entries) => entries.filter((entry) => entry.id !== item.id));
    }
    void pump();
  }


  /// 会话关闭/断线：移除该会话全部条目（含停留态），并继续驱动其他会话
  function dropSession(sessionId: number) {
    endedSessions.current.add(sessionId);
    preparing.current.get(sessionId)?.();
    preparing.current.delete(sessionId);
    refreshHooks.current.delete(sessionId);
    for (const key of doneCache.current.keys()) {
      if (key.startsWith(`${sessionId}:`)) doneCache.current.delete(key);
    }
    for (const entry of queueRef.current) {
      if (entry.sessionId === sessionId) settle(entry.id, false);
    }
    setQueue(queueRef.current.filter((entry) => entry.sessionId !== sessionId));
    void pump();
  }

  /// 一次性移除全部排队项（用户主动的可见操作，不弹确认）
  function cancelQueued() {
    for (const stop of [...preparing.current.values()]) stop();
    for (const entry of queueRef.current) {
      if (entry.state === "queued") settle(entry.id, false);
    }
    setQueue(queueRef.current.filter((entry) => entry.state !== "queued"));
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
          if (endedSessions.current.has(sessionId)) return;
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
            } else if (queueRef.current.some((entry) => entry.sessionId === sessionId && entry.creating)) {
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

  // 1 秒清扫：完成/失败停留 4 秒后移除；暂停超过 30 秒无回执置 stalled（只改文案，不清 taskId）
  useEffect(() => {
    const timer = window.setInterval(() => {
      const needsCleanup = queueRef.current.some((entry) => entry.finishedAt !== undefined);
      const needsStall = queueRef.current.some(
        (entry) => entry.state === "paused" && entry.taskId !== undefined && !entry.stalled,
      );
      if (!needsCleanup && !needsStall) return;
      const now = Date.now();
      const next = queueRef.current
        .filter((entry) => entry.finishedAt === undefined || now - entry.finishedAt < 4000)
        .map((entry) =>
          entry.state === "paused" &&
          entry.taskId !== undefined &&
          !entry.stalled &&
          entry.pausedAt !== undefined &&
          now - entry.pausedAt >= 30000
            ? { ...entry, stalled: true }
            : entry,
        );
      const changed =
        next.length !== queueRef.current.length ||
        next.some((entry, index) => entry !== queueRef.current[index]);
      if (changed) setQueue(next);
    }, 1000);
    return () => window.clearInterval(timer);
    // 仅挂载一次
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  return {
    items,
    /// 浮窗可见条目：活动三态（running/queued/paused）+ 停留期的完成/失败态
    visibleItems: items.filter((item) => item.state !== "cancelled"),
    reserved: reserved.current,
    preparing: preparing.current,
    occupied,
    history,
    enqueue,
    pauseTransfer,
    resumeTransfer,
    cancelTransfer,
    cancelQueued,
    dropSession,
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
