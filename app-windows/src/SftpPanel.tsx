import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { useEffect, useMemo, useRef, useState } from "react";
import type { AppSettings, LocalEntry } from "./types";

type Entry = LocalEntry;

type PaneSide = "local" | "remote";

type TransferState = "queued" | "running" | "done" | "failed" | "paused" | "cancelled";

type TransferItem = {
  id: string;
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

type ConflictDecision =
  | { type: "merge" }
  | { type: "overwrite" }
  | { type: "skip" }
  | { type: "rename"; name: string };

type ConflictRequest = {
  id: string;
  name: string;
  isUpload: boolean;
  sourceSize: number;
  destSize: number;
  resolve: (decision: ConflictDecision) => void;
};

type HistoryEntry = {
  kind: "upload" | "download";
  name: string;
  size: number;
  ok: boolean;
  message: string;
  at: number;
};

type RenameTarget = { side: PaneSide; entry: Entry; name: string };
type PermTarget = { entry: Entry };

type Props = {
  sessionId: number;
  clientKey: string;
  visible: boolean;
  settings: AppSettings;
  onToast: (kind: "ok" | "err", text: string) => void;
};

const HISTORY_KEY = "squall.transferHistory";
const DRAG_TYPE = "application/x-squall-entry";

/// SFTP 双栏面板（对齐 macOS SftpPanelView）：左本地右远程，导航/表头/右键/拖拽/冲突/传输浮窗
export default function SftpPanel({ sessionId, clientKey, visible, settings, onToast }: Props) {
  const [remotePath, setRemotePath] = useState("");
  const [remoteEntries, setRemoteEntries] = useState<Entry[]>([]);
  const [remoteLoading, setRemoteLoading] = useState(false);
  const [remoteError, setRemoteError] = useState("");
  const [localPath, setLocalPath] = useState("");
  const [localEntries, setLocalEntries] = useState<Entry[]>([]);
  const [localError, setLocalError] = useState("");
  const [showHiddenLocal, setShowHiddenLocal] = useState(settings.sftpShowHidden);
  const [showHiddenRemote, setShowHiddenRemote] = useState(settings.sftpShowHidden);
  const [selection, setSelection] = useState<{ side: PaneSide; name: string } | null>(null);
  const [transfers, setTransfers] = useState<TransferItem[]>([]);
  const [conflict, setConflict] = useState<ConflictRequest | null>(null);
  const [history, setHistory] = useState<HistoryEntry[]>([]);
  const [floatExpanded, setFloatExpanded] = useState(false);
  const [renameTarget, setRenameTarget] = useState<RenameTarget | null>(null);
  const [newFolderSide, setNewFolderSide] = useState<PaneSide | null>(null);
  const [permTarget, setPermTarget] = useState<PermTarget | null>(null);
  const [menu, setMenu] = useState<{
    x: number;
    y: number;
    side: PaneSide;
    entry: Entry;
  } | null>(null);

  const remoteBackRef = useRef<string[]>([]);
  const localBackRef = useRef<string[]>([]);
  const queueRef = useRef<TransferItem[]>([]);
  const listWaiters = useRef<Map<number, { resolve: (e: Entry[]) => void; reject: (e: unknown) => void }>>(
    new Map(),
  );
  const earlyDone = useRef<Map<number, { ok: boolean; data?: Entry[]; message?: string }>>(new Map());
  const batchDecision = useRef<ConflictDecision | null>(null);
  /// 完成事件早于 taskId 回填时的缓存
  const doneCache = useRef<Map<number, { ok: boolean; code?: number; message?: string }>>(new Map());
  const settingsRef = useRef(settings);
  settingsRef.current = settings;

  function setQueue(next: TransferItem[]) {
    queueRef.current = next;
    setTransfers(next);
  }

  function patchQueue(fn: (items: TransferItem[]) => TransferItem[]) {
    setQueue(fn(queueRef.current));
  }

  // MARK: 初始装载

  useEffect(() => {
    let disposed = false;
    void (async () => {
      try {
        const home = await invoke<string>("local_home");
        const start = settings.startDirectoryLocal.trim() || home;
        if (disposed) return;
        setLocalPath(start);
        await refreshLocal(start);
      } catch (error) {
        if (!disposed) setLocalError(String(error));
      }
      try {
        const out = await remoteCall({ op: "realpath", path: "." });
        const home = typeof out.path === "string" ? out.path : "/";
        if (disposed) return;
        setRemotePath(home);
        await refreshRemote(home);
      } catch (error) {
        if (!disposed) {
          setRemoteError(String(error));
          setRemotePath("/");
          await refreshRemote("/").catch(() => {});
        }
      }
    })();
    return () => {
      disposed = true;
    };
    // 仅首次挂载
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  // 切到 SFTP 面板时按设置自动刷新
  useEffect(() => {
    if (!visible || !settings.sftpAutoRefresh) return;
    if (remotePath) void refreshRemote(remotePath);
    if (localPath) void refreshLocal(localPath);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [visible]);

  // 事件泵
  useEffect(() => {
    let unlisten: (() => void) | undefined;
    let disposed = false;
    void listen<{ session_id: number; client_key: string; event: string }>(
      "squall://event",
      (event) => {
        if (event.payload.client_key !== clientKey) return;
        try {
          const envelope = JSON.parse(event.payload.event) as {
            type?: string;
            payload?: Record<string, unknown>;
          };
          const payload = envelope.payload ?? {};
          if (envelope.type === "sftp_task_progress") {
            const taskId = payload.task_id as number | undefined;
            if (typeof taskId !== "number") return;
            patchQueue((items) =>
              items.map((item) =>
                item.taskId === taskId
                  ? {
                      ...item,
                      transferred: (payload.transferred as number) ?? item.transferred,
                      total: Math.max(item.total, (payload.total as number) ?? 0),
                      speed: (payload.speed_bps as number) ?? item.speed,
                    }
                  : item,
              ),
            );
          } else if (envelope.type === "sftp_task_done") {
            const taskId = payload.task_id as number | undefined;
            if (typeof taskId !== "number") return;
            const ok = payload.ok === true;
            const data = payload.data as
              | { path?: string; entries?: Array<Record<string, unknown>> }
              | undefined;
            const waiter = listWaiters.current.get(taskId);
            const entries = data?.entries?.map(mapEntry);
            if (waiter) {
              listWaiters.current.delete(taskId);
              if (ok && entries) waiter.resolve(entries);
              else waiter.reject(new Error((payload.message as string) || "列目录失败"));
            } else if (entries) {
              earlyDone.current.set(taskId, {
                ok,
                data: entries,
                message: payload.message as string | undefined,
              });
            } else {
              const known = queueRef.current.some((item) => item.taskId === taskId);
              const code = payload.code as number | undefined;
              const message = payload.message as string | undefined;
              if (known) {
                finishTransfer(taskId, ok, code, message);
              } else {
                // 缓存早到的完成事件；上限清理防取消任务无限堆积
                if (doneCache.current.size > 128) {
                  const oldest = doneCache.current.keys().next().value;
                  if (oldest !== undefined) doneCache.current.delete(oldest);
                }
                doneCache.current.set(taskId, { ok, code, message });
              }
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
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [clientKey]);

  // 历史持久化
  useEffect(() => {
    try {
      const raw = localStorage.getItem(HISTORY_KEY);
      if (raw) setHistory(JSON.parse(raw) as HistoryEntry[]);
    } catch {
      // 忽略损坏的历史
    }
  }, []);

  // MARK: 远程调用与列目录

  async function remoteCall(op: Record<string, unknown>): Promise<Record<string, unknown>> {
    const raw = await invoke<string>("sftp_call", {
      sessionId,
      opJson: JSON.stringify(op),
    });
    return JSON.parse(raw) as Record<string, unknown>;
  }

  function listRemote(path: string): Promise<Entry[]> {
    return new Promise((resolve, reject) => {
      void (async () => {
        try {
          const taskId = await invoke<number>("sftp_task_new", {
            sessionId,
            taskJson: JSON.stringify({ kind: "list", path }),
          });
          const early = earlyDone.current.get(taskId);
          if (early) {
            earlyDone.current.delete(taskId);
            if (early.ok && early.data) resolve(early.data);
            else reject(new Error(early.message || "列目录失败"));
            return;
          }
          const failed = doneCache.current.get(taskId);
          if (failed) {
            doneCache.current.delete(taskId);
            reject(new Error(failed.message || "列目录失败"));
            return;
          }
          listWaiters.current.set(taskId, { resolve, reject });
          window.setTimeout(() => {
            if (listWaiters.current.delete(taskId)) {
              earlyDone.current.delete(taskId);
              reject(new Error("列目录超时"));
            }
          }, 60000);
        } catch (error) {
          reject(error);
        }
      })();
    });
  }

  async function refreshRemote(path: string) {
    if (!path) return;
    setRemoteLoading(true);
    try {
      const entries = await listRemote(path);
      setRemoteEntries(sortEntries(entries));
      setRemotePath(path);
      setRemoteError("");
    } catch (error) {
      setRemoteError(String(error));
      setRemoteEntries([]);
    } finally {
      setRemoteLoading(false);
    }
  }

  async function refreshLocal(path: string) {
    if (!path) return;
    try {
      const entries = await invoke<Entry[]>("local_list", { path });
      setLocalEntries(entries);
      setLocalPath(path);
      setLocalError("");
    } catch (error) {
      setLocalError(String(error));
      setLocalEntries([]);
    }
  }

  function openRemote(target: string) {
    remoteBackRef.current.push(remotePath);
    void refreshRemote(target);
  }

  async function goRemoteHome() {
    try {
      const out = await remoteCall({ op: "realpath", path: "." });
      const home = typeof out.path === "string" ? out.path : "/";
      remoteBackRef.current = [];
      await refreshRemote(home);
    } catch (error) {
      setRemoteError(String(error));
    }
  }

  function backRemote() {
    const last = remoteBackRef.current.pop();
    if (last) void refreshRemote(last);
  }

  function openLocal(target: string) {
    localBackRef.current.push(localPath);
    void refreshLocal(target);
  }

  function backLocal() {
    const last = localBackRef.current.pop();
    if (last) void refreshLocal(last);
  }

  async function localAction(action: "mkdir" | "rename" | "remove", payload: Record<string, unknown>) {
    const command =
      action === "mkdir" ? "local_mkdir" : action === "rename" ? "local_rename" : "local_remove";
    await invoke(command, payload);
    await refreshLocal(localPath);
  }

  // MARK: 传输队列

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

  function enqueue(
    kind: "upload" | "download",
    localPathValue: string,
    remotePathValue: string,
    total: number,
    offset: number,
  ) {
    const item: TransferItem = {
      id: crypto.randomUUID(),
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
    patchQueue((items) =>
      items.map((entry) => (entry.id === item.id ? { ...entry, state: "running" } : entry)),
    );
    try {
      const taskId = await invoke<number>("sftp_task_new", {
        sessionId,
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
        await invoke("transfer_cancel", { sessionId, taskId }).catch(() => {});
        return;
      }
      patchQueue((items) =>
        items.map((entry) => (entry.id === item.id ? { ...entry, taskId } : entry)),
      );
      const cached = doneCache.current.get(taskId);
      if (cached) {
        doneCache.current.delete(taskId);
        finishTransfer(taskId, cached.ok, cached.code, cached.message);
      }
    } catch (error) {
      patchQueue((items) => items.filter((entry) => entry.id !== item.id));
      onToast("err", `传输失败：${String(error)}`);
      void pump();
    }
  }

  function finishTransfer(taskId: number, ok: boolean, code?: number, message?: string) {
    const item = queueRef.current.find((entry) => entry.taskId === taskId);
    if (!item) return;
    if (ok) {
      patchQueue((items) =>
        items.filter((entry) => entry.id !== item.id),
      );
      historyPush(item, true, "");
      if (item.kind === "upload" && remotePath) void refreshRemote(remotePath);
      if (item.kind === "download" && localPath) void refreshLocal(localPath);
      void pump();
      return;
    }
    if (code === 4004 && item.state === "paused") {
      patchQueue((items) =>
        items.map((entry) =>
          entry.id === item.id ? { ...entry, taskId: undefined } : entry,
        ),
      );
      return;
    }
    if (code === 4004) {
      patchQueue((items) => items.filter((entry) => entry.id !== item.id));
      historyPush(item, false, "已取消");
      void pump();
      return;
    }
    const text = message || "传输失败";
    patchQueue((items) => items.filter((entry) => entry.id !== item.id));
    historyPush({ ...item, state: "failed", message: text }, false, text);
    onToast("err", `传输失败：${item.name} · ${text}`);
    void pump();
  }

  async function pauseTransfer(item: TransferItem) {
    const taskId = item.taskId;
    patchQueue((items) =>
      items.map((entry) =>
        entry.id === item.id
          ? { ...entry, state: "paused", offset: entry.transferred, taskId: undefined }
          : entry,
      ),
    );
    if (taskId !== undefined) {
      await invoke("transfer_cancel", { sessionId, taskId }).catch(() => {});
    }
    // 暂停不阻塞队列：立即驱动下一个 queued 任务
    void pump();
  }

  async function resumeTransfer(item: TransferItem) {
    patchQueue((items) =>
      items.map((entry) => (entry.id === item.id ? { ...entry, state: "queued" } : entry)),
    );
    void pump();
  }

  async function cancelTransfer(item: TransferItem) {
    if (item.taskId !== undefined) {
      await invoke("transfer_cancel", { sessionId, taskId: item.taskId }).catch(() => {});
    }
    patchQueue((items) => items.filter((entry) => entry.id !== item.id));
    void pump();
  }


  
  async function statRemote(path: string): Promise<{ size: number; isDir: boolean } | null> {
    try {
      const out = await remoteCall({ op: "stat", path });
      return { size: Number(out.size ?? 0), isDir: Boolean(out.is_dir ?? out.isDir) };
    } catch {
      return null;
    }
  }


  async function statLocal(path: string): Promise<{ size: number; isDir: boolean } | null> {
    try {
      const out = await invoke<{ size: number; isDir: boolean } | null>("local_stat", { path });
      return out;
    } catch {
      return null;
    }
  }

  async function resolveConflict(
    name: string,
    isUpload: boolean,
    sourceSize: number,
    destSize: number,
  ): Promise<ConflictDecision> {
    if (batchDecision.current) return batchDecision.current;
    const behavior = settingsRef.current.dragDrop;
    if (behavior === "overwrite") return { type: "overwrite" };
    if (behavior === "skip") return { type: "skip" };
    return new Promise((resolve) => {
      setConflict({
        id: crypto.randomUUID(),
        name,
        isUpload,
        sourceSize,
        destSize,
        resolve,
      });
    });
  }

  function decideConflict(decision: ConflictDecision, applyAll: boolean) {
    if (!conflict) return;
    if (applyAll && decision.type !== "rename") batchDecision.current = decision;
    const resolve = conflict.resolve;
    setConflict(null);
    resolve(decision);
  }

  async function uniqueRemoteName(dir: string, preferred: string): Promise<string> {
    let candidate = preferred;
    let n = 1;
    while (await statRemote(remoteJoin(dir, candidate))) {
      n += 1;
      candidate = bumpedName(preferred, n);
    }
    return candidate;
  }

  async function uniqueLocalName(dir: string, preferred: string): Promise<string> {
    let candidate = preferred;
    let n = 1;
    while (await invoke<boolean>("local_exists", { path: localJoin(dir, candidate) })) {
      n += 1;
      candidate = bumpedName(preferred, n);
    }
    return candidate;
  }

  async function uploadFile(fullLocal: string, fullRemote: string) {
    const size = await invoke<number>("local_size", { path: fullLocal });
    const dest = await statRemote(fullRemote);
    if (dest) {
      const decision = await resolveConflict(baseName(fullLocal), true, size, dest.size);
      if (decision.type === "skip") return;
      if (decision.type === "merge") {
        if (dest.size >= size) {
          historyPush(
            { id: "", kind: "upload", name: baseName(fullLocal), localPath: fullLocal,
              remotePath: fullRemote, total: size, offset: 0, transferred: size, speed: 0,
              state: "done", message: "" },
            true,
            "目标已为最新，跳过",
          );
          return;
        }
        enqueue("upload", fullLocal, fullRemote, size, dest.size);
        return;
      }
      if (decision.type === "rename") {
        const dir = remoteParent(fullRemote);
        const unique = await uniqueRemoteName(dir, decision.name);
        enqueue("upload", fullLocal, remoteJoin(dir, unique), size, 0);
        return;
      }
      enqueue("upload", fullLocal, fullRemote, size, 0);
      return;
    }
    enqueue("upload", fullLocal, fullRemote, size, 0);
  }

  async function downloadFile(fullRemote: string, fullLocal: string) {
    const dest = await statRemote(fullRemote);
    const size = dest?.size ?? 0;
    const localDest = await statLocal(fullLocal);
    if (localDest) {
      const decision = await resolveConflict(baseName(fullRemote), false, size, localDest.size);
      if (decision.type === "skip") return;
      if (decision.type === "merge") {
        if (localDest.size >= size) return;
        enqueue("download", fullLocal, fullRemote, size, localDest.size);
        return;
      }
      if (decision.type === "rename") {
        const dir = localParent(fullLocal);
        const unique = await uniqueLocalName(dir, decision.name);
        enqueue("download", localJoin(dir, unique), fullRemote, size, 0);
        return;
      }
      enqueue("download", fullLocal, fullRemote, size, 0);
      return;
    }
    enqueue("download", fullLocal, fullRemote, size, 0);
  }

  async function uploadEntry(entry: Entry, panePath: string) {
    const fullLocal = localJoin(panePath, entry.name);
    const fullRemote = remoteJoin(remotePath, entry.name);
    if (entry.isDir) {
      const tree = await walkLocal(fullLocal);
      await remoteCall({ op: "mkdir", path: fullRemote }).catch(() => {});
      for (const dir of tree.dirs) {
        await remoteCall({ op: "mkdir", path: remoteJoin(fullRemote, dir) }).catch(() => {});
      }
      for (const file of tree.files) {
        await uploadFile(file.path, remoteJoin(fullRemote, file.rel));
      }
      return;
    }
    await uploadFile(fullLocal, fullRemote);
  }

  async function downloadEntry(entry: Entry) {
    const fullRemote = remoteJoin(remotePath, entry.name);
    const fullLocal = localJoin(localPath, entry.name);
    if (entry.isDir) {
      const tree = await walkRemote(fullRemote);
      await invoke("local_mkdir_all", { path: fullLocal }).catch(() => {});
      for (const dir of tree.dirs) {
        await invoke("local_mkdir_all", { path: localJoin(fullLocal, dir) }).catch(() => {});
      }
      for (const file of tree.files) {
        await downloadFile(remoteJoin(fullRemote, file.rel), localJoin(fullLocal, file.rel));
      }
      return;
    }
    await downloadFile(fullRemote, fullLocal);
  }

  async function walkLocal(root: string): Promise<{ dirs: string[]; files: { rel: string; path: string }[] }> {
    const dirs: string[] = [];
    const files: { rel: string; path: string }[] = [];
    async function walk(dir: string, prefix: string) {
      const entries = await invoke<Entry[]>("local_list", { path: dir }).catch(() => []);
      for (const entry of entries) {
        const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
        if (entry.isDir) {
          dirs.push(rel);
          await walk(localJoin(dir, entry.name), rel);
        } else {
          files.push({ rel, path: localJoin(dir, entry.name) });
        }
      }
    }
    await walk(root, "");
    return { dirs, files };
  }

  async function walkRemote(root: string): Promise<{ dirs: string[]; files: { rel: string }[] }> {
    const dirs: string[] = [];
    const files: { rel: string }[] = [];
    async function walk(dir: string, prefix: string) {
      const entries = await listRemote(dir).catch(() => []);
      for (const entry of entries) {
        const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
        if (entry.isDir) {
          dirs.push(rel);
          await walk(remoteJoin(dir, entry.name), rel);
        } else {
          files.push({ rel });
        }
      }
    }
    await walk(root, "");
    return { dirs, files };
  }

  // MARK: 远端操作

  async function renameRemote(entry: Entry, newName: string) {
    await remoteCall({
      op: "rename",
      old: remoteJoin(remotePath, entry.name),
      new: remoteJoin(remotePath, newName),
    });
    await refreshRemote(remotePath);
  }

  async function removeRemote(entry: Entry) {
    await remoteCall({
      op: entry.isDir ? "rmdir" : "remove",
      path: remoteJoin(remotePath, entry.name),
    });
    await refreshRemote(remotePath);
  }

  async function mkdirRemote(name: string) {
    await remoteCall({ op: "mkdir", path: remoteJoin(remotePath, name) });
    await refreshRemote(remotePath);
  }

  async function setPerm(entry: Entry, perm: number) {
    await remoteCall({
      op: "setstat",
      path: remoteJoin(remotePath, entry.name),
      permissions: perm,
    });
    await refreshRemote(remotePath);
  }

  // MARK: 渲染

  const active = queueRef.current.find(
    (item) => item.state === "running" || item.state === "paused",
  );


  return (
    <div className={`sftp-panel ${visible ? "" : "hidden"}`} onClick={() => setMenu(null)}>
      <div className="sftp-panes">
        <FilePane
          title="本地"
          path={localPath}
          entries={localEntries}
          loading={false}
          error={localError}
          showHidden={showHiddenLocal}
          onToggleHidden={setShowHiddenLocal}
          showSize={settings.showSize}
          showDate={settings.showMtime}
          showMode={false}
          useHiddenFlag
          selection={selection?.side === "local" ? selection.name : null}
          onSelect={(name) => setSelection({ side: "local", name })}
          onOpen={(target) => openLocal(target)}
          join={(name) => localJoin(localPath, name)}
          onBack={backLocal}
          onUp={() => localParent(localPath) !== localPath && openLocal(localParent(localPath))}
          onHome={() => void invoke<string>("local_home").then((home) => openLocal(home))}
          onRefresh={() => void refreshLocal(localPath)}
          onMkdir={() => setNewFolderSide("local")}
          onTransfer={(entry) => {
            batchDecision.current = null;
            void uploadEntry(entry, localPath).finally(() => {
              batchDecision.current = null;
            });
          }}
          onRename={(entry) => setRenameTarget({ side: "local", entry, name: entry.name })}
          onDelete={(entry) => {
            void localAction("remove", {
              path: localJoin(localPath, entry.name),
              isDir: entry.isDir,
            }).catch((error) => onToast("err", String(error)));
          }}
          onPerms={() => {}}
          onDropEntry={(payload) => {
            if (payload.side !== "remote") return;
            batchDecision.current = null;
            void (async () => {
              for (const item of payload.items) {
                const fullRemote = remoteJoin(payload.panePath, item.name);
                if (item.isDir) {
                  const tree = await walkRemote(fullRemote);
                  const destRoot = localJoin(localPath, item.name);
                  await invoke("local_mkdir_all", { path: destRoot }).catch(() => {});
                  for (const dir of tree.dirs) {
                    await invoke("local_mkdir_all", {
                      path: localJoin(destRoot, dir),
                    }).catch(() => {});
                  }
                  for (const file of tree.files) {
                    await downloadFile(
                      remoteJoin(fullRemote, file.rel),
                      localJoin(localPath, item.name, file.rel),
                    );
                  }
                } else {
                  await downloadFile(fullRemote, localJoin(localPath, item.name));
                }
              }
              batchDecision.current = null;
              await refreshLocal(localPath);
            })();
          }}
          onMenu={(entry, x, y) => setMenu({ x, y, side: "local", entry })}
        />

        <div className="sftp-divider" />

        <FilePane
          title="远程"
          path={remotePath}
          entries={remoteEntries}
          loading={remoteLoading}
          error={remoteError}
          showHidden={showHiddenRemote}
          onToggleHidden={setShowHiddenRemote}
          showSize={settings.showSize}
          showDate={settings.showMtime}
          showMode
          useHiddenFlag={false}
          selection={selection?.side === "remote" ? selection.name : null}
          onSelect={(name) => setSelection({ side: "remote", name })}
          onOpen={(target) => openRemote(target)}
          join={(name) => remoteJoin(remotePath, name)}
          onBack={backRemote}
          onUp={() => remotePath !== "/" && openRemote(remoteParent(remotePath))}
          onHome={() => void goRemoteHome()}
          onRefresh={() => void refreshRemote(remotePath)}
          onMkdir={() => setNewFolderSide("remote")}
          onTransfer={(entry) => {
            batchDecision.current = null;
            void downloadEntry(entry).finally(() => {
              batchDecision.current = null;
            });
          }}
          onRename={(entry) => setRenameTarget({ side: "remote", entry, name: entry.name })}
          onDelete={(entry) => {
            void removeRemote(entry).catch((error) => onToast("err", String(error)));
          }}
          onPerms={(entry) => setPermTarget({ entry })}
          onDropEntry={(payload) => {
            if (payload.side !== "local") return;
            batchDecision.current = null;
            void (async () => {
              for (const item of payload.items) {
                const fullLocal = localJoin(payload.panePath, item.name);
                if (item.isDir) {
                  const tree = await walkLocal(fullLocal);
                  const remoteBase = remoteJoin(remotePath, item.name);
                  await remoteCall({ op: "mkdir", path: remoteBase }).catch(() => {});
                  for (const dir of tree.dirs) {
                    await remoteCall({ op: "mkdir", path: remoteJoin(remoteBase, dir) }).catch(
                      () => {},
                    );
                  }
                  for (const file of tree.files) {
                    await uploadFile(file.path, remoteJoin(remoteBase, file.rel));
                  }
                } else {
                  await uploadFile(fullLocal, remoteJoin(remotePath, item.name));
                }
              }
              batchDecision.current = null;
              await refreshRemote(remotePath);
            })();
          }}
          onMenu={(entry, x, y) => setMenu({ x, y, side: "remote", entry })}
        />
      </div>

      {menu && (
        <>
          <div className="menu-backdrop" onClick={() => setMenu(null)} />
          <div className="context-menu" style={{ left: menu.x, top: menu.y }}>
            {menu.entry.isDir ? (
              <button
                onClick={() => {
                  const target =
                    menu.side === "local"
                      ? localJoin(localPath, menu.entry.name)
                      : remoteJoin(remotePath, menu.entry.name);
                  if (menu.side === "local") openLocal(target);
                  else openRemote(target);
                  setMenu(null);
                }}
              >
                打开
              </button>
            ) : (
              <button
                onClick={() => {
                  if (menu.side === "local") void uploadEntry(menu.entry, localPath);
                  else void downloadEntry(menu.entry);
                  setMenu(null);
                }}
              >
                传输
              </button>
            )}
            <button
              onClick={() => {
                setRenameTarget({ side: menu.side, entry: menu.entry, name: menu.entry.name });
                setMenu(null);
              }}
            >
              重命名
            </button>
            {menu.side === "remote" && (
              <button
                onClick={() => {
                  setPermTarget({ entry: menu.entry });
                  setMenu(null);
                }}
              >
                权限
              </button>
            )}
            <button
              className="danger-text"
              onClick={() => {
                if (menu.side === "local") {
                  void localAction("remove", {
                    path: localJoin(localPath, menu.entry.name),
                    isDir: menu.entry.isDir,
                  }).catch((error) => onToast("err", String(error)));
                } else {
                  void removeRemote(menu.entry).catch((error) => onToast("err", String(error)));
                }
                setMenu(null);
              }}
            >
              删除
            </button>
          </div>
        </>
      )}

      {conflict && (
        <ConflictDialog
          request={conflict}
          onDecision={(decision, applyAll) => decideConflict(decision, applyAll)}
        />
      )}

      {renameTarget && (
        <TextDialog
          title="重命名"
          placeholder="新名称"
          initial={renameTarget.name}
          onCancel={() => setRenameTarget(null)}
          onConfirm={(name) => {
            const target = renameTarget;
            setRenameTarget(null);
            if (!name.trim() || name === target.name) return;
            if (target.side === "local") {
              void localAction("rename", {
                old: localJoin(localPath, target.entry.name),
                new: localJoin(localPath, name.trim()),
              }).catch((error) => onToast("err", String(error)));
            } else {
              void renameRemote(target.entry, name.trim()).catch((error) =>
                onToast("err", String(error)),
              );
            }
          }}
        />
      )}

      {newFolderSide && (
        <TextDialog
          title="新建文件夹"
          placeholder="文件夹名"
          initial=""
          onCancel={() => setNewFolderSide(null)}
          onConfirm={(name) => {
            const side = newFolderSide;
            setNewFolderSide(null);
            const trimmed = name.trim();
            if (!trimmed) return;
            if (side === "local") {
              void localAction("mkdir", { dir: localPath, name: trimmed }).catch((error) =>
                onToast("err", String(error)),
              );
            } else {
              void mkdirRemote(trimmed).catch((error) => onToast("err", String(error)));
            }
          }}
        />
      )}

      {permTarget && (
        <PermissionDialog
          name={permTarget.entry.name}
          initial={permTarget.entry.permissions}
          onCancel={() => setPermTarget(null)}
          onConfirm={(perm) => {
            const target = permTarget;
            setPermTarget(null);
            void setPerm(target.entry, perm).catch((error) => onToast("err", String(error)));
          }}
        />
      )}

      <TransferFloat
        items={queueRef.current}
        active={active}
        history={history}
        expanded={floatExpanded}
        onToggle={() => setFloatExpanded((value) => !value)}
        onPause={(item) => void pauseTransfer(item)}
        onResume={(item) => void resumeTransfer(item)}
        onCancel={(item) => void cancelTransfer(item)}
      />
    </div>
  );
}

// MARK: 单栏

type DropPayload = {
  side: PaneSide;
  panePath: string;
  items: { name: string; isDir: boolean }[];
};

function FilePane({
  title,
  path,
  entries,
  loading,
  error,
  showHidden,
  onToggleHidden,
  showSize,
  showDate,
  showMode,
  useHiddenFlag,
  selection,
  onSelect,
  onOpen,
  join,
  onBack,
  onUp,
  onHome,
  onRefresh,
  onMkdir,
  onTransfer,
  onRename,
  onDelete,
  onPerms,
  onDropEntry,
  onMenu,
}: {
  title: string;
  path: string;
  entries: Entry[];
  loading: boolean;
  error: string;
  showHidden: boolean;
  onToggleHidden: (value: boolean) => void;
  showSize: boolean;
  showDate: boolean;
  showMode: boolean;
  /// 本地面板按 Windows 隐藏属性过滤
  useHiddenFlag: boolean;
  selection: string | null;
  onSelect: (name: string) => void;
  onOpen: (target: string) => void;
  join: (name: string) => string;
  onBack: () => void;
  onUp: () => void;
  onHome: () => void;
  onRefresh: () => void;
  onMkdir: () => void;
  onTransfer: (entry: Entry) => void;
  onRename: (entry: Entry) => void;
  onDelete: (entry: Entry) => void;
  onPerms: (entry: Entry) => void;
  onDropEntry: (payload: DropPayload) => void;
  onMenu: (entry: Entry, x: number, y: number) => void;
}) {
  const visible = useMemo(
    () =>
      showHidden
        ? entries
        : entries.filter(
            (entry) => !entry.name.startsWith(".") && !(useHiddenFlag && entry.hidden),
          ),
    [entries, showHidden, useHiddenFlag],
  );
  const [dragOver, setDragOver] = useState(false);

  return (
    <div
      className={`sftp-pane ${dragOver ? "drag-over" : ""}`}
      onDragOver={(event) => {
        event.preventDefault();
        setDragOver(true);
      }}
      onDragLeave={() => setDragOver(false)}
      onDrop={(event) => {
        event.preventDefault();
        setDragOver(false);
        const raw = event.dataTransfer.getData(DRAG_TYPE);
        if (!raw) return;
        try {
          const payload = JSON.parse(raw) as DropPayload;
          if (payload.side !== (title === "本地" ? "remote" : "local")) return;
          onDropEntry(payload);
        } catch {
          // 忽略非法载荷
        }
      }}
    >
      <div className="sftp-nav">
        <span className="sftp-cap">{title}</span>
        <button onClick={onBack}>‹</button>
        <button onClick={onUp} disabled={path === "/" || path === localParent(path)}>
          ↑
        </button>
        <button onClick={onHome}>主目录</button>
        <button onClick={onMkdir}>新建文件夹</button>
        <button onClick={onRefresh}>刷新</button>
        <span className="sftp-path" title={path}>
          {path}
        </span>
        <input
          className="toggle"
          type="checkbox"
          title="隐藏文件"
          checked={showHidden}
          onChange={(event) => onToggleHidden(event.target.checked)}
        />
      </div>

      <div className="sftp-head">
        <span className="sftp-col-name">名称</span>
        {showSize && <span className="sftp-col-size">大小</span>}
        {showDate && <span className="sftp-col-date">修改时间</span>}
        {showMode && <span className="sftp-col-mode">权限</span>}
      </div>

      {error && <div className="sftp-error">{error}</div>}
      {loading && <div className="sftp-hint">加载中…</div>}
      {!loading && visible.length === 0 && <div className="sftp-hint">目录为空</div>}

      <div className="sftp-list">
        {visible.map((entry) => (
          <div
            key={entry.name}
            className={`sftp-row ${selection === entry.name ? "selected" : ""}`}
            onClick={() => onSelect(entry.name)}
            onDoubleClick={() => {
              if (entry.isDir) onOpen(join(entry.name));
              else onTransfer(entry);
            }}
            onContextMenu={(event) => {
              event.preventDefault();
              onSelect(entry.name);
              onMenu(entry, event.clientX, event.clientY);
            }}
            draggable
            onDragStart={(event) => {
              const payload: DropPayload = {
                side: title === "本地" ? "local" : "remote",
                panePath: path,
                items: [{ name: entry.name, isDir: entry.isDir }],
              };
              event.dataTransfer.setData(DRAG_TYPE, JSON.stringify(payload));
              event.dataTransfer.effectAllowed = "copy";
            }}
          >
            <span className={`sftp-icon ${entry.isDir ? "dir" : ""}`}>
              {entry.isDir ? "▸" : entry.isSymlink ? "↗" : "·"}
            </span>
            <span className="sftp-name">
              {entry.name}
              {entry.isSymlink ? " ↗" : ""}
            </span>
            {showSize && (
              <span className="sftp-size">{entry.isDir ? "-" : formatSize(entry.size)}</span>
            )}
            {showDate && <span className="sftp-date">{formatDate(entry.mtime)}</span>}
            {showMode && <span className="sftp-mode">{formatMode(entry.permissions)}</span>}
          </div>
        ))}
      </div>

    </div>
  );
}

// MARK: 传输浮窗

function TransferFloat({
  items,
  active,
  history,
  expanded,
  onToggle,
  onPause,
  onResume,
  onCancel,
}: {
  items: TransferItem[];
  active?: TransferItem;
  history: HistoryEntry[];
  expanded: boolean;
  onToggle: () => void;
  onPause: (item: TransferItem) => void;
  onResume: (item: TransferItem) => void;
  onCancel: (item: TransferItem) => void;
}) {
  const queued = items.filter((item) => item.state === "queued").length;
  if (!active && !expanded && queued === 0) return null;
  return (
    <div className="transfer-float">
      {expanded && (
        <div className="transfer-history">
          <div className="transfer-history-head">
            <span>传输历史</span>
            <button onClick={onToggle}>收起</button>
          </div>
          {history.length === 0 && <div className="sftp-hint">暂无记录</div>}
          {history.slice(0, 20).map((entry, index) => (
            <div className="transfer-history-row" key={`${entry.at}-${index}`}>
              <span>{entry.kind === "upload" ? "↑" : "↓"}</span>
              <span className="transfer-history-name">{entry.name}</span>
              <span className={entry.ok ? "ok" : "err"}>
                {entry.ok ? "完成" : entry.message || "失败"}
              </span>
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
            <button
              onClick={() => (active.state === "paused" ? onResume(active) : onPause(active))}
            >
              {active.state === "paused" ? "续传" : "暂停"}
            </button>
            <button className="danger-text" onClick={() => onCancel(active)}>
              取消
            </button>
            <span className="transfer-meta">
              {formatSize(active.transferred)} / {formatSize(active.total)}
              {active.speed > 0 ? ` · ${formatSize(active.speed)}/s` : ""}
            </span>
            <button className="transfer-expand" onClick={onToggle}>
              {expanded ? "收起" : "历史"}
            </button>
          </div>
        </div>
      ) : (
        <button className="transfer-idle" onClick={onToggle}>
          传输列表（{queued}）
        </button>
      )}
    </div>
  );
}

// MARK: 对话框

function ConflictDialog({
  request,
  onDecision,
}: {
  request: ConflictRequest;
  onDecision: (decision: ConflictDecision, applyAll: boolean) => void;
}) {
  const [applyAll, setApplyAll] = useState(false);
  const renamed = bumpedName(request.name, 1);
  return (
    <div className="modal-backdrop">
      <div className="modal dialog" style={{ width: 440 }}>
        <h2>文件已存在</h2>
        <p className="dialog-text">目标已存在同名文件：{request.name}</p>
        <div className="conflict-sizes">
          <div>
            <span>{request.isUpload ? "源(本地)" : "源(远程)"}</span>
            <b>{formatSize(request.sourceSize)}</b>
          </div>
          <div>
            <span>{request.isUpload ? "目标(远程)" : "目标(本地)"}</span>
            <b>{formatSize(request.destSize)}</b>
          </div>
        </div>
        <label className="conflict-applyall">
          <input
            className="toggle"
            type="checkbox"
            checked={applyAll}
            onChange={(event) => setApplyAll(event.target.checked)}
          />
          <span>全部应用</span>
        </label>
        <div className="dialog-actions">
          <button onClick={() => onDecision({ type: "skip" }, applyAll)}>跳过</button>
          <button onClick={() => onDecision({ type: "merge" }, applyAll)}>合并(续传)</button>
          <button onClick={() => onDecision({ type: "rename", name: renamed }, applyAll)}>
            重命名
          </button>
          <button className="primary" onClick={() => onDecision({ type: "overwrite" }, applyAll)}>
            覆盖
          </button>
        </div>
        <div className="form-hint">重命名将保存为「{renamed}」，重名时自动递增序号</div>
      </div>
    </div>
  );
}

function TextDialog({
  title,
  placeholder,
  initial,
  onCancel,
  onConfirm,
}: {
  title: string;
  placeholder: string;
  initial: string;
  onCancel: () => void;
  onConfirm: (value: string) => void;
}) {
  const [value, setValue] = useState(initial);
  return (
    <div className="modal-backdrop" onClick={onCancel}>
      <div className="modal dialog" style={{ width: 360 }} onClick={(event) => event.stopPropagation()}>
        <h2>{title}</h2>
        <input
          className="dialog-input"
          autoFocus
          placeholder={placeholder}
          value={value}
          onChange={(event) => setValue(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter") onConfirm(value);
          }}
        />
        <div className="dialog-actions">
          <button onClick={onCancel}>取消</button>
          <button className="primary" onClick={() => onConfirm(value)}>
            确定
          </button>
        </div>
      </div>
    </div>
  );
}

function PermissionDialog({
  name,
  initial,
  onCancel,
  onConfirm,
}: {
  name: string;
  initial: number;
  onCancel: () => void;
  onConfirm: (perm: number) => void;
}) {
  const [perm, setPerm] = useState(initial & 0o777);
  const rows = ["所有者", "组", "其他"];
  return (
    <div className="modal-backdrop" onClick={onCancel}>
      <div className="modal dialog" style={{ width: 380 }} onClick={(event) => event.stopPropagation()}>
        <h2>权限 · {name}</h2>
        <div className="perm-grid">
          <div className="perm-head">
            <span />
            <span>r</span>
            <span>w</span>
            <span>x</span>
          </div>
          {rows.map((label, row) => (
            <div className="perm-row" key={label}>
              <span>{label}</span>
              {[0, 1, 2].map((col) => {
                const mask = 1 << (8 - (row * 3 + col));
                return (
                  <input
                    key={col}
                    className="toggle"
                    type="checkbox"
                    checked={(perm & mask) !== 0}
                    onChange={(event) =>
                      setPerm(
                        event.target.checked ? perm | mask : perm & ~mask,
                      )
                    }
                  />
                );
              })}
            </div>
          ))}
        </div>
        <div className="perm-octal">
          八进制 <b>{formatMode(perm)}</b>
        </div>
        <div className="dialog-actions">
          <button onClick={onCancel}>取消</button>
          <button className="primary" onClick={() => onConfirm(perm)}>
            确定
          </button>
        </div>
      </div>
    </div>
  );
}

// MARK: 工具函数

function mapEntry(raw: Record<string, unknown>): Entry {
  return {
    name: String(raw.name ?? ""),
    isDir: raw.is_dir === true || raw.isDir === true,
    isSymlink: raw.is_symlink === true || raw.isSymlink === true,
    hidden: raw.hidden === true,
    size: Number(raw.size ?? 0),
    permissions: Number(raw.permissions ?? 0),
    mtime: Number(raw.mtime ?? 0),
  };
}

function sortEntries(entries: Entry[]): Entry[] {
  return [...entries].sort((a, b) => {
    if (a.isDir !== b.isDir) return a.isDir ? -1 : 1;
    return a.name.toLowerCase().localeCompare(b.name.toLowerCase());
  });
}

function remoteJoin(base: string, name: string): string {
  if (!base) return `/${name}`;
  if (base === "/") return `/${name}`;
  return `${base.replace(/\/+$/, "")}/${name}`;
}

function remoteParent(path: string): string {
  const clean = path.replace(/\/+$/, "");
  const index = clean.lastIndexOf("/");
  return index <= 0 ? "/" : clean.slice(0, index);
}


function localJoin(base: string, ...parts: string[]): string {
  let result = base || "";
  for (const part of parts) {
    if (!part) continue;
    if (!result) {
      result = part;
      continue;
    }
    const sep = result.endsWith("\\") || result.endsWith("/") ? "" : "\\";
    result = `${result}${sep}${part.replace(/^[\\/]+/, "")}`;
  }
  return result;
}

function localParent(path: string): string {
  // 盘符根（C:\ 或 C:）返回自身，避免退到「C:」这种相对当前目录的写法
  if (/^[A-Za-z]:[\\/]*$/.test(path)) return `${path.slice(0, 2)}\\`;
  const clean = path.replace(/[\\/]+$/, "");
  const index = Math.max(clean.lastIndexOf("\\"), clean.lastIndexOf("/"));
  if (index < 0) return clean;
  if (index === 2 && /^[A-Za-z]:$/.test(clean.slice(0, 2))) return `${clean.slice(0, 2)}\\`;
  return clean.slice(0, index);
}

function baseName(path: string): string {
  const parts = path.split(/[\\/]/);
  return parts[parts.length - 1] || path;
}

function bumpedName(name: string, n: number): string {
  const dot = name.lastIndexOf(".");
  const ext = dot > 0 ? name.slice(dot) : "";
  let stem = dot > 0 ? name.slice(0, dot) : name;
  if (stem.endsWith("-1")) stem = stem.slice(0, -2);
  return `${stem}-${n}${ext}`;
}

function percent(item: TransferItem): number {
  if (!item.total) return 0;
  return Math.min(100, Math.floor((item.transferred / item.total) * 100));
}

function formatSize(size: number): string {
  if (!size) return "0 B";
  const units = ["B", "KB", "MB", "GB", "TB"];
  let value = size;
  let index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index += 1;
  }
  return index === 0 ? `${value} B` : `${value.toFixed(1)} ${units[index]}`;
}

function formatDate(mtime: number): string {
  if (!mtime) return "-";
  const date = new Date(mtime * 1000);
  const pad = (value: number) => String(value).padStart(2, "0");
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(
    date.getHours(),
  )}:${pad(date.getMinutes())}`;
}

function formatMode(perm: number): string {
  return (perm & 0o777).toString(8).padStart(3, "0");
}
