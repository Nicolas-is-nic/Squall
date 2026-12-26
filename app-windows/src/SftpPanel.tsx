import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWebview } from "@tauri-apps/api/webview";
import { useEffect, useMemo, useRef, useState, type CSSProperties } from "react";
import { useT } from "./L10n";
import { formatSize } from "./TransferFloat";
import type { TransferQueueApi } from "./useTransferQueue";
import { pick, retain, selectAll, type Selection } from "./SftpSelection";
import { prepareBatch, type BatchReport, type BatchSource } from "./SftpBatch";
import type { AppSettings, LocalEntry, StagingSnapshot, StagingVersion } from "./types";
import { open } from "@tauri-apps/plugin-dialog";
import {
  addConflict,
  deleteEdit,
  editKey,
  getEdit,
  listConflicts,
  listEdits,
  patchEdit,
  putEdit,
  settleConflict,
  stagingPathFor,
  stagingRoot,
  subscribeEdits,
  type EditEntry,
  type EditConflict,
  type EditConflictDecision,
} from "./ExternalEdit";

type Entry = LocalEntry;

type PaneSide = "local" | "remote";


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
  multiple: boolean;
  protectedPath: boolean;
  resolve: (decision: ConflictDecision, applyAll: boolean) => void;
};


type RenameTarget = { side: PaneSide; entry: Entry; name: string };
type PermTarget = { entry: Entry };

type Props = {
  sessionId: number;
  clientKey: string;
  visible: boolean;
  settings: AppSettings;
  transfers: TransferQueueApi;
  onToast: (kind: "ok" | "err" | "info", text: string) => void;
  /// 设置写回（外部编辑器选择程序后落库）
  onSettingsChange: (next: AppSettings) => void;
};


/// SFTP 双栏面板（对齐 macOS SftpPanelView）：左本地右远程，导航/表头/右键/拖拽/冲突/传输浮窗
export default function SftpPanel({
  sessionId,
  clientKey,
  visible,
  settings,
  transfers,
  onToast,
  onSettingsChange,
}: Props) {
  const t = useT();
  const [remotePath, setRemotePath] = useState("");
  const [remoteEntries, setRemoteEntries] = useState<Entry[]>([]);
  const [remoteLoading, setRemoteLoading] = useState(false);
  const [remoteError, setRemoteError] = useState("");
  const [localPath, setLocalPath] = useState("");
  const [localEntries, setLocalEntries] = useState<Entry[]>([]);
  const [localError, setLocalError] = useState("");
  const [localLoading, setLocalLoading] = useState(false);
  const [showHiddenLocal, setShowHiddenLocal] = useState(settings.sftpShowHidden);
  const [showHiddenRemote, setShowHiddenRemote] = useState(settings.sftpShowHidden);
  /// 两侧按完整路径独立保存选中，互不继承；详情从当次可见条目派生
  const [localSelection, setLocalSelection] = useState<Selection>(() => selectAll());
  const [remoteSelection, setRemoteSelection] = useState<Selection>(() => selectAll());
  const [preparing, setPreparing] = useState<number | null>(null);
  const [report, setReport] = useState<BatchReport | null>(null);
  const [conflict, setConflict] = useState<ConflictRequest | null>(null);
  /// 外部文件拖入窗口时高亮远程栏（视觉反馈；坐标命不中也照常上传）
  const [externalDrag, setExternalDrag] = useState(false);
  /// 外部编辑登记表版本号：注册表是模块级单例，改动后靠它触发重渲染
  const [editTick, setEditTick] = useState(0);
  const [editBusy, setEditBusy] = useState(false);
  // App 按会话编号挂载面板，目录切换时只有最新请求能恢复行操作。
  const remoteRequest = useRef(0);
  const localRequest = useRef(0);
  const localRequestedPath = useRef("");
  const localReadyPath = useRef("");
  const requestedPath = useRef("");
  const readyPath = useRef("");
  const listening = useRef(false);
  const [renameTarget, setRenameTarget] = useState<RenameTarget | null>(null);
  const [newFolderSide, setNewFolderSide] = useState<PaneSide | null>(null);
  const [permTarget, setPermTarget] = useState<PermTarget | null>(null);
  const [menu, setMenu] = useState<{
    x: number;
    y: number;
    side: PaneSide;
    entry: Entry;
    group: Entry[];
  } | null>(null);

  /// 外部编辑：订阅模块级登记表（跨面板重挂保留），并同步设置里的隐藏文件开关
  useEffect(() => subscribeEdits(() => setEditTick((value) => value + 1)), []);
  useEffect(() => {
    setShowHiddenLocal(settings.sftpShowHidden);
    setShowHiddenRemote(settings.sftpShowHidden);
  }, [settings.sftpShowHidden]);
  const edits = useMemo(() => listEdits(sessionId), [sessionId, editTick]);
  const editConflicts = useMemo(() => listConflicts(sessionId), [sessionId, editTick]);
  const editByRemote = useMemo(() => {
    const map = new Map<string, EditEntry>();
    for (const entry of edits) map.set(entry.remotePath, entry);
    return map;
  }, [edits]);
  const dirtyCount = edits.filter((entry) => entry.dirty).length;
  /// 当前远程目录内有未回传修改的文件名集合（行首警示圆点用）
  const dirtyRemoteNames = useMemo(() => {
    const set = new Set<string>();
    for (const entry of edits) {
      if (!entry.dirty) continue;
      const prefix = remotePath ? `${remotePath.replace(/\/+$/, "")}/` : "/";
      if (entry.remotePath.startsWith(prefix)) {
        set.add(entry.remotePath.slice(prefix.length).split("/")[0]);
      }
    }
    return set;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [edits, remotePath]);


  /// 当次可见条目（两侧各自按隐藏开关过滤）：列表、选中清理与详情统一以此为来源
  const localVisible = useMemo(
    () => filterVisibleEntries(localEntries, showHiddenLocal, true),
    [localEntries, showHiddenLocal],
  );
  const remoteVisible = useMemo(
    () => filterVisibleEntries(remoteEntries, showHiddenRemote, false),
    [remoteEntries, showHiddenRemote],
  );
  const enabled = visible && remoteReady() && localReady() && preparing === null;

  /// 选中项消失（删除、改名、被过滤）即清空，解除过滤不复活；加载期间保留路径以等待刷新结果
  const localOrder = useMemo(() => localVisible.map((entry) => localJoin(localPath, entry.name)), [localVisible, localPath]);
  const remoteOrder = useMemo(() => remoteVisible.map((entry) => remoteJoin(remotePath, entry.name)), [remoteVisible, remotePath]);
  useEffect(() => {
    if (!localLoading) setLocalSelection((old) => retain(old, localOrder));
  }, [localOrder, localLoading]);
  useEffect(() => {
    if (!remoteLoading) setRemoteSelection((old) => retain(old, remoteOrder));
  }, [remoteOrder, remoteLoading]);
  useEffect(() => { setMenu(null); }, [visible, remoteOrder, localOrder]);
  /// 暂存文件变更监听：2 秒轮询版本（含内容摘要），同长同 mtime 改写也标记 dirty
  useEffect(() => {
    const timer = window.setInterval(() => {
      // 面板隐藏（切回终端视图/后台标签）不轮询；dirty 是终态、downloading/uploading 在途跳过
      if (!visibleRef.current) return;
      for (const entry of listEdits(sessionId)) {
        if (entry.dirty || entry.downloading || entry.uploading) continue;
        void invoke<StagingVersion | null>(
          "editor_file_version",
          { path: entry.staging },
        )
          .then((version) => {
            if (!version) return;
            const current = getEdit(sessionId, entry.remotePath);
            if (
              !current ||
              current.key !== entry.key ||
              current.dirty ||
              current.downloading ||
              current.uploading
            ) {
              return;
            }
            if (
              version.size === current.lastSize &&
              version.mtime === current.lastMtime &&
              version.digest === current.lastDigest
            ) {
              return;
            }
            patchEdit(entry.key, {
              lastSize: version.size,
              lastMtime: version.mtime,
              lastDigest: version.digest,
              dirty: true,
            });
          })
          .catch(() => {});
      }
    }, 2000);
    return () => window.clearInterval(timer);
  }, [sessionId]);

  const remoteBackRef = useRef<string[]>([]);
  const localBackRef = useRef<string[]>([]);
  const listWaiters = useRef<Map<number, { resolve: (e: Entry[]) => void; reject: (e: unknown) => void }>>(
    new Map(),
  );
  const earlyDone = useRef<Map<number, { ok: boolean; data?: Entry[]; message?: string }>>(new Map());
  const deferredRefresh = useRef(new Set<string>());
  /// 完成事件早于 taskId 回填时的缓存
  const doneCache = useRef<Map<number, { ok: boolean; code?: number; message?: string }>>(new Map());
  const settingsRef = useRef(settings);
  settingsRef.current = settings;
  const onSettingsChangeRef = useRef(onSettingsChange);
  onSettingsChangeRef.current = onSettingsChange;
  const visibleRef = useRef(visible);
  visibleRef.current = visible;
  /// 面板身份（会话+客户端）：页内拖动落点与来源校验用，切换后旧拖动失效
  const panelToken = `${clientKey}:${sessionId}`;

  // MARK: 初始装载

  useEffect(() => {
    let disposed = false;
    void (async () => {
      try {
        const home = await invoke<string>("local_home");
        const configured = settings.startDirectoryLocal.trim();
        const start = /^~[\\/]/.test(configured) ? localJoin(home, configured.slice(2)) : configured || home;
        if (disposed) return;
        setLocalPath(start);
        await refreshLocal(start, true);
      } catch (error) {
        if (!disposed) setLocalError(String(error));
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
    if (!visible) return;
    if (remotePath && (settings.sftpAutoRefresh || deferredRefresh.current.has(`upload:${remotePath}`))) void refreshRemote(remotePath);
    if (localPath && (settings.sftpAutoRefresh || deferredRefresh.current.has(`download:${localPath}`))) void refreshLocal(localPath);
    deferredRefresh.current.clear();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [visible]);

  // 事件泵
  useEffect(() => {
    let unlisten: (() => void) | undefined;
    let disposed = false;
    void listen<{ session_id: number; client_key: string; event: string }>(
      "squall://event",
      (event) => {
        if (disposed || event.payload.client_key !== clientKey || event.payload.session_id !== sessionId) return;
        try {
          const envelope = JSON.parse(event.payload.event) as {
            type?: string;
            payload?: Record<string, unknown>;
          };
          const payload = envelope.payload ?? {};
          if (envelope.type === "sftp_task_done") {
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
              else waiter.reject(new Error((payload.message as string) || t("sftp.listFailed")));
            } else if (entries) {
              earlyDone.current.set(taskId, {
                ok,
                data: entries,
                message: payload.message as string | undefined,
              });
            } else {
              // 队列结算在窗口级 useTransferQueue；此处仅缓存列表任务早到的失败事件
              const code = payload.code as number | undefined;
              const message = payload.message as string | undefined;
              if (doneCache.current.size > 128) {
                const oldest = doneCache.current.keys().next().value;
                if (oldest !== undefined) doneCache.current.delete(oldest);
              }
              doneCache.current.set(taskId, { ok, code, message });
            }
          }
        } catch {
          // 事件格式异常时忽略
        }
      },
    ).then((fn) => {
      if (disposed) fn();
      else {
        unlisten = fn;
        listening.current = true;
        void goRemoteHome();
      }
    }).catch((error) => {
      if (!disposed) setRemoteError(String(error));
    });
    return () => {
      disposed = true;
      listening.current = false;
      remoteRequest.current++;
      readyPath.current = "";
      unlisten?.();
      for (const waiter of listWaiters.current.values()) waiter.reject(new Error(t("sftp.listFailed")));
      listWaiters.current.clear();
      earlyDone.current.clear();
      doneCache.current.clear();
    };
  }, [clientKey, sessionId]);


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
          if (!listening.current) throw new Error(t("sftp.listFailed"));
          const early = earlyDone.current.get(taskId);
          if (early) {
            earlyDone.current.delete(taskId);
            if (early.ok && early.data) resolve(early.data);
            else reject(new Error(early.message || t("sftp.listFailed")));
            return;
          }
          const failed = doneCache.current.get(taskId);
          if (failed) {
            doneCache.current.delete(taskId);
            reject(new Error(failed.message || t("sftp.listFailed")));
            return;
          }
          listWaiters.current.set(taskId, { resolve, reject });
          window.setTimeout(() => {
            if (listWaiters.current.delete(taskId)) {
              earlyDone.current.delete(taskId);
              reject(new Error(t("sftp.listTimeout")));
            }
          }, 60000);
        } catch (error) {
          reject(error);
        }
      })();
    });
  }

  async function refreshRemote(path: string, navigate = false) {
    if (!listening.current || !path || (!navigate && requestedPath.current !== path)) return;
    const request = ++remoteRequest.current;
    requestedPath.current = path;
    readyPath.current = "";
    setRemotePath(path);
    if (navigate) setRemoteEntries([]);
    setMenu((old) => old?.side === "remote" ? null : old);
    if (navigate) setRemoteSelection(selectAll());
    if (navigate) {
      setRenameTarget((old) => old?.side === "remote" ? null : old);
      setPermTarget(null);
      setNewFolderSide((old) => old === "remote" ? null : old);
    }
    setRemoteLoading(true);
    try {
      const entries = await listRemote(path);
      if (request !== remoteRequest.current) return;
      readyPath.current = path;
      setRemoteEntries(sortEntries(entries));
      setRemoteError("");
    } catch (error) {
      if (request === remoteRequest.current) {
        setRemoteError(String(error));
        setRemoteEntries([]);
        setRemoteSelection(selectAll());
      }
    } finally {
      if (request === remoteRequest.current) setRemoteLoading(false);
    }
  }

  function remoteReady() {
    return !!remotePath && readyPath.current === remotePath;
  }

  function localReady() {
    return !!localPath && localReadyPath.current === localPath;
  }

  async function refreshLocal(path: string, navigate = false) {
    if (!path) return;
    // 本地也仅接受当前请求路径：异步操作完成后按旧路径调用刷新不得挤掉用户新选的目录
    if (!navigate && localRequestedPath.current !== path) return;
    const request = ++localRequest.current;
    localRequestedPath.current = path;
    localReadyPath.current = "";
    // 与远端一致：发起即切换路径，加载中不保留旧目录；失败后可按新路径手动刷新恢复
    setLocalPath(path);
    setLocalLoading(true);
    if (navigate) setLocalEntries([]);
    setMenu((old) => old?.side === "local" ? null : old);
    if (navigate) setLocalSelection(selectAll());
    try {
      const entries = await invoke<Entry[]>("local_list", { path });
      if (request !== localRequest.current) return;
      localReadyPath.current = path;
      setLocalEntries(entries);
      setLocalError("");
    } catch (error) {
      if (request !== localRequest.current) return;
      setLocalError(String(error));
      setLocalEntries([]);
      setLocalSelection(selectAll());
    } finally {
      if (request === localRequest.current) setLocalLoading(false);
    }
  }

  function openRemote(target: string) {
    remoteBackRef.current.push(remotePath);
    void refreshRemote(target, true);
  }

  async function goRemoteHome() {
    const request = ++remoteRequest.current;
    readyPath.current = "";
    setRemoteLoading(true);
    setMenu(null);
    setRemoteSelection(selectAll());
    let home = "/";
    try {
      const out = await remoteCall({ op: "realpath", path: "." });
      if (typeof out.path === "string" && out.path) home = out.path;
    } catch (error) {
      if (request !== remoteRequest.current) return;
      setRemoteError(String(error));
      setRemoteLoading(false);
      setRemoteEntries([]);
      return;
    }
    if (request !== remoteRequest.current) return;
    remoteBackRef.current = [];
    await refreshRemote(home, true);
  }

  function backRemote() {
    const last = remoteBackRef.current.pop();
    if (last) void refreshRemote(last, true);
  }

  function openLocal(target: string) {
    localBackRef.current.push(localPath);
    void refreshLocal(target, true);
  }

  function backLocal() {
    const last = localBackRef.current.pop();
    if (last) void refreshLocal(last, true);
  }

  async function localAction(action: "mkdir" | "rename" | "remove", payload: Record<string, unknown>) {
    const command =
      action === "mkdir" ? "local_mkdir" : action === "rename" ? "local_rename" : "local_remove";
    await invoke(command, payload);
    await refreshLocal(localPath);
  }



  
  async function statRemote(path: string): Promise<{ size: number; isDir: boolean } | null> {
    try {
      const out = await remoteCall({ op: "stat", path });
      return { size: Number(out.size ?? 0), isDir: Boolean(out.is_dir ?? out.isDir) };
    } catch {
      return null;
    }
  }


  function submit(side: PaneSide, group: Entry[], sourcePath: string) {
    const upload = side === "local";
    const visibleEntries = upload ? localVisible : remoteVisible;
    const current = new Map(visibleEntries.map((entry) => [entry.name, entry]));
    const selected = upload ? localSelection : remoteSelection;
    const join = upload ? localJoin : remoteJoin;
    if (!localReady() || !remoteReady() || sourcePath !== (upload ? localPath : remotePath) ||
        group.some((entry) => current.get(entry.name) !== entry) ||
        (group.length > 1 && (selected.paths.size !== group.length ||
          group.some((entry) => !selected.paths.has(join(sourcePath, entry.name)))))) {
      onToast("info", t("sftp.batch.invalid"));
      return;
    }
    startTransfer(upload, group.map((entry) => ({ entry, path: join(sourcePath, entry.name) })));
  }

  function startTransfer(upload: boolean, sources: BatchSource[]) {
    if (!visibleRef.current || !remoteReady() || (!upload && !localReady()) || transfers.preparing.has(sessionId)) return;
    const target = upload ? remotePath : localPath;
    const kind = upload ? "upload" : "download";
    const localProbe = (path: string) => invoke<Entry | null>("local_batch_probe", { path });
    void prepareBatch({
      sessionId, kind, target, sources, queue: transfers, behavior: settingsRef.current.dragDrop, t,
      sourceInfo: localProbe,
      probe: upload ? async (path) => {
        const { entry } = await remoteCall({ op: "probe", path });
        if (entry === null) return null;
        if (!entry || typeof entry !== "object" || !("is_symlink" in entry) || !("is_dir" in entry)) {
          throw new Error(t("sftp.batch.invalid"));
        }
        return mapEntry(entry as Record<string, unknown>);
      } : localProbe,
      children: upload ? async (path) => {
        const names = await invoke<string[]>("local_batch_names", { path });
        return names.map((name) => mapEntry({ name }));
      } : listRemote,
      mkdir: async (path) => {
        if (upload) await remoteCall({ op: "mkdir", path });
        else await invoke("local_mkdir_all", { path });
      },
      ask: (entry, dest, protectedPath, multiple, signal) => new Promise((resolve) => {
        const id = crypto.randomUUID();
        const cancel = () => {
          setConflict((old) => old?.id === id ? null : old);
          resolve({ choice: "skip", apply: false });
        };
        signal.addEventListener("abort", cancel, { once: true });
        setConflict({ id, name: entry.name, isUpload: upload, sourceSize: entry.size, destSize: dest?.size ?? 0,
          protectedPath, multiple, resolve: (decision, apply) => {
            signal.removeEventListener("abort", cancel);
            setConflict((old) => old?.id === id ? null : old);
            resolve({ choice: decision.type, apply });
          } });
      }),
      progress: setPreparing,
      finish: (result, changed) => {
        if (!listening.current) return;
        if (result) setReport(result);
        if (!changed) return;
        if (!visibleRef.current) deferredRefresh.current.add(`${kind}:${target}`);
        else if (upload) void refreshRemote(target);
        else void refreshLocal(target);
      },
    });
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

  function dispatchDrop(target: PaneSide, drag: PaneDrag) {
    if (!visible || drag.panelToken !== panelToken || target === drag.side) return;
    submit(drag.side, drag.group, drag.sourcePath);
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

  // MARK: 外部编辑器

  /// 取外部程序路径：为空时弹 exe 选择器并写回设置（对齐 Mac：为空必须先选一次）
  async function ensureEditorApp(): Promise<string> {
    const current = settingsRef.current.externalEditor.trim();
    if (current) return current;
    const picked = await open({
      multiple: false,
      directory: false,
      filters: [{ name: t("sftp.edit.pick.exeFilter"), extensions: ["exe"] }],
    }).catch(() => null);
    const path = Array.isArray(picked) ? picked[0] : picked;
    if (!path) return "";
    onSettingsChangeRef.current({ ...settingsRef.current, externalEditor: path });
    return path;
  }

  /// 本地文件直接用外部程序打开
  async function openLocalWithEditor(fullPath: string) {
    const app = await ensureEditorApp();
    if (!app) return;
    await invoke("open_with_app", { path: fullPath, app }).catch((error) =>
      onToast("err", String(error)),
    );
  }

  /// 远端文件：下载到暂存后打开；已有暂存则直接打开（下载在途只提示，不重复入队）
  async function openRemoteWithEditor(entry: Entry) {
    const fullRemote = remoteJoin(remotePath, entry.name);
    const key = editKey(sessionId, fullRemote);
    const existing = getEdit(sessionId, fullRemote);
    if (existing) {
      if (existing.downloading) {
        onToast("info", t("sftp.edit.downloading"));
        return;
      }
      const app = await ensureEditorApp();
      if (!app) return;
      await invoke("open_with_app", { path: existing.staging, app }).catch((error) =>
        onToast("err", String(error)),
      );
      return;
    }
    const stat = await remoteCall({ op: "stat", path: fullRemote }).catch(() => null);
    if (!stat) {
      onToast("err", t("sftp.edit.remoteMissing"));
      return;
    }
    const size = Number(stat.size ?? 0);
    if (size > 20 * 1024 * 1024) {
      onToast("err", t("sftp.edit.tooLarge", formatSize(size)));
      return;
    }
    const app = await ensureEditorApp();
    if (!app) return;
    const root = await stagingRoot().catch(() => "");
    if (!root) return;
    const staging = stagingPathFor(root, sessionId, fullRemote);
    // 基线必须是下载前这次 stat（列表值可能是几分钟前的，会导致回传必然误报冲突）
    const baseSize = size;
    const baseMtime = Number(stat.mtime ?? 0);
    await invoke("local_mkdir_all", { path: localParent(staging) }).catch(() => {});
    // 入队前先登记 downloading 态：在途期间再点「打开」不会重复入队覆盖暂存
    if (getEdit(sessionId, fullRemote)) return;
    putEdit({
      key,
      sessionId,
      remotePath: fullRemote,
      staging,
      baseSize,
      baseMtime,
      lastSize: 0,
      lastMtime: 0,
      lastDigest: "",
      dirty: false,
      uploading: false,
      downloading: true,
    });
    transfers.enqueue(sessionId, "download", staging, fullRemote, size, 0, (ok) => {
      if (!ok) {
        // 下载取消/失败：清掉在途登记，不留半截状态
        deleteEdit(key);
        return;
      }
      void invoke<StagingVersion | null>("editor_file_version", {
        path: staging,
      })
        .then(async (localVersion) => {
          if (!getEdit(sessionId, fullRemote)?.downloading) return;
          if (!localVersion) {
            deleteEdit(key);
            onToast("err", t("sftp.edit.readFailed"));
            return;
          }
          patchEdit(key, {
            lastSize: localVersion.size,
            lastMtime: localVersion.mtime,
            lastDigest: localVersion.digest,
            downloading: false,
          });
          await invoke("open_with_app", { path: staging, app }).catch((error) =>
            onToast("err", String(error)),
          );
        })
        .catch((error) => {
          deleteEdit(key);
          onToast("err", String(error));
        });
    });
  }

  /// 放弃修改：暂存副本进系统回收站（永久删在 Mac 代码评审里是被修掉的 P1）；
  /// 回收站失败时保留登记项并提示——残留副本若被会话清理删除就找不回了
  async function discardEdit(entry: EditEntry) {
    const failed = await invoke("recycle_path", { path: entry.staging, isDir: false }).then(
      () => false,
      () => true,
    );
    if (failed) {
      onToast("err", t("sftp.edit.discardFailed"));
      return;
    }
    deleteEdit(entry.key);
  }

  /// 回传：远端与基线不一致时弹三选；同一暂存同时只允许一条回传。
  /// 上传使用稳定快照；成功回执后只清理快照，保留编辑器工作文件和干净登记至会话结束，
  /// 确认草稿仍是已上传版本才清除待回传状态，草稿再次保存则保持待回传。
  async function uploadEdit(fullRemote: string) {
    const key = editKey(sessionId, fullRemote);
    const entry = getEdit(sessionId, fullRemote);
    if (!entry || entry.uploading) return;
    patchEdit(key, { uploading: true });
    let snapshotPath = "";
    try {
      const stat = await remoteCall({ op: "stat", path: fullRemote }).catch(() => null);
      if (!getEdit(sessionId, fullRemote)?.uploading) return;
      if (!stat) {
        onToast("err", t("sftp.edit.remoteMissing"));
        return;
      }
      const size = Number(stat.size ?? 0);
      const mtime = Number(stat.mtime ?? 0);
      let target = fullRemote;
      if (size !== entry.baseSize || mtime !== entry.baseMtime) {
        const decision = await new Promise<EditConflictDecision>((resolve) => {
          addConflict({
            key,
            sessionId,
            remotePath: fullRemote,
            name: baseName(fullRemote),
            resolve,
          });
        });
        if (decision.type === "abort") return;
        if (decision.type === "discard") {
          await discardEdit(entry);
          return;
        }
        if (decision.type === "saveAs") {
          const dir = remoteParent(fullRemote);
          const preferred = editedName(baseName(fullRemote));
          target = remoteJoin(dir, await uniqueRemoteName(dir, preferred));
        }
      }
      // 冲突决议耗时期间登记项可能被会话结束/放弃路径清掉：复查，防 0 字节覆盖链
      const fresh = getEdit(sessionId, fullRemote);
      if (!fresh) return;
      // 稳定快照：上传读取固定副本，编辑器在回执前再次保存（含同长度同 mtime 改写）不影响本次上传
      const snapshot = await invoke<StagingSnapshot>(
        "editor_snapshot_create",
        { source: fresh.staging },
      );
      snapshotPath = snapshot.path;
      if (!getEdit(sessionId, fullRemote)?.uploading) return;
      const ok = await new Promise<boolean>((resolve) => {
        transfers.enqueue(sessionId, "upload", snapshotPath, target, snapshot.size, 0, resolve, baseName(fullRemote));
      });
      // 失败或取消也记录刚保存的版本，仍保留待回传标记。暂停的 4004 不触发回调。
      // 原位/覆盖上传成功后把远端基线更新为上传后的远端状态，避免第二次回传误报冲突；
      // 另存副本不改写原远端路径，原基线保持不变。
      let nextBaseline: Partial<EditEntry> = {};
      if (ok && target === fullRemote) {
        const after = await remoteCall({ op: "stat", path: fullRemote }).catch(() => null);
        if (after && Number(after.size) === snapshot.size) {
          nextBaseline = {
            baseSize: Number(after.size ?? 0),
            baseMtime: Number(after.mtime ?? 0),
          };
        }
      }
      // 成功回执只清快照，不删除工作文件：再次保存的草稿仍保留在暂存位置。
      // 在基线查询之后最后读取草稿版本，缩小确认与登记之间的窗口；
      // 确认之后的新保存仍由持续轮询摘要比对重新标记为待回传。
      const version = await invoke<StagingVersion | null>(
        "editor_file_version",
        { path: fresh.staging },
      ).catch(() => null);
      const latest = getEdit(sessionId, fullRemote);
      if (!latest) return;
      const baselineKnown = ok && (target !== fullRemote || nextBaseline.baseSize !== undefined);
      if (baselineKnown && version && version.size === snapshot.size && version.digest === snapshot.digest) {
        // 仍为本次已上传版本：标记干净并继续跟踪后续保存；工作文件保留到会话结束
        patchEdit(key, {
          ...nextBaseline,
          lastSize: version.size,
          lastMtime: version.mtime,
          lastDigest: version.digest,
          dirty: false,
        });
      } else {
        // 无法确认草稿仍是已上传版本：保留为待回传，不丢再次保存的内容
        patchEdit(key, {
          ...nextBaseline,
          ...(version
            ? {
                lastSize: version.size,
                lastMtime: version.mtime,
                lastDigest: version.digest,
              }
            : {}),
          dirty: true,
        });
      }
      if (ok) onToast("ok", t("sftp.edit.uploaded", baseName(target)));
    } catch (error) {
      onToast("err", String(error));
    } finally {
      // 快照清理与草稿清理分开：只删本次快照，工作文件保留
      if (snapshotPath) {
        await invoke("editor_snapshot_remove", { path: snapshotPath }).catch(() => {});
      }
      patchEdit(key, { uploading: false });
    }
  }

  async function discardRemoteEdit(fullRemote: string) {
    const entry = getEdit(sessionId, fullRemote);
    if (!entry || entry.uploading || entry.downloading) return;
    await discardEdit(entry);
  }

  /// 全部回传：串行执行，并发时后者直接跳过（uploading 标记兜底）
  async function uploadAllEdits() {
    if (editBusy) return;
    setEditBusy(true);
    try {
      for (const entry of listEdits(sessionId)) {
        if (!entry.dirty) continue;
        await uploadEdit(entry.remotePath);
      }
    } finally {
      setEditBusy(false);
    }
  }

  // MARK: 渲染


  // 传输完成后由窗口级队列回调刷新当前目录（remotePath/localPath 变化时重注册最新闭包）
  useEffect(() => {
    const unregister = transfers.registerRefresh(sessionId, (kind) => {
      if (kind === "upload" && remotePath) void refreshRemote(remotePath);
      if (kind === "download" && localPath) void refreshLocal(localPath);
    });
    return unregister;
  }, [sessionId, remotePath, localPath, transfers]);


  // 外部文件拖入：用 onDragDropEvent 聚合 enter/over/drop/leave 四个事件
  // （Tauri 2 它们是独立事件名，只订阅 tauri://drag-drop 拿不到 hover，高亮就不会出现）
  // 落点判定做兜底：坐标系错位命不中任何窗格时仍按「拖到远程栏」处理，避免静默失败
  useEffect(() => {
    if (!visible) return;
    let disposed = false;
    let unlisten: (() => void) | undefined;

    void getCurrentWebview().onDragDropEvent((event) => {
      if (disposed) return;
      const payload = event.payload;
      const position = "position" in payload ? payload.position : null;
      const el = position
        ? document.elementFromPoint(
            position.x / (window.devicePixelRatio || 1),
            position.y / (window.devicePixelRatio || 1),
          )
        : null;
      const pane = el?.closest(".sftp-pane") as HTMLElement | null;
      const side = (pane?.dataset.side as PaneSide | undefined) ?? null;

      if (payload.type === "enter" || payload.type === "over") {
        // 拖进窗口即高亮远程栏：外部文件只会落在远程栏（不会传本地），以此作为接收反馈
        setExternalDrag(true);
        return;
      }
      if (payload.type === "leave") {
        setExternalDrag(false);
        return;
      }
      setExternalDrag(false);
      const paths = (payload as { paths?: string[] }).paths ?? [];
      if (paths.length === 0) return;
      if (side === "local") {
        onToast("info", t("sftp.dragToRemote"));
        return;
      }
      if (!remoteReady()) {
        onToast("info", t("sftp.remoteNotReady"));
        return;
      }
      startTransfer(true, paths.map((path) => ({ path, entry: mapEntry({ name: baseName(path) }) })));
    }).then((fn) => {
      if (disposed) fn();
      else unlisten = fn;
    });
    return () => {
      disposed = true;
      setExternalDrag(false);
      unlisten?.();
    };
    // remotePath 变化即重挂（上传目标目录取最新值）
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [visible, remotePath]);
  return (
    <div className={`sftp-panel ${visible ? "" : "hidden"}`} onClick={() => setMenu(null)}
      onKeyDownCapture={(event) => {
        if (!visible || event.key !== "Escape" || (!menu && !conflict)) return;
        event.stopPropagation();
        event.preventDefault();
        if (menu) setMenu(null);
        else conflict?.resolve({ type: "skip" }, false);
      }}>
      {dirtyCount > 0 && (
        <div className="edit-pending">
          <span>{t("sftp.edit.pending", dirtyCount)}</span>
          <button className="primary" disabled={editBusy} onClick={() => void uploadAllEdits()}>
            {t("sftp.edit.uploadAll")}
          </button>
        </div>
      )}
      {editConflicts.map((item) => (
        <div className="modal-backdrop" key={item.key}>
          <div className="modal">
            <h2>{t("sftp.edit.conflict.title")}</h2>
            <p className="hint">{t("sftp.edit.conflict.body", item.name)}</p>
            <div className="modal-actions">
              <button className="danger-text" onClick={() => settleConflict(item.key, { type: "overwrite" })}>
                {t("sftp.edit.conflict.overwrite")}
              </button>
              <button onClick={() => settleConflict(item.key, { type: "saveAs" })}>
                {t("sftp.edit.conflict.saveAs")}
              </button>
              <button className="primary" onClick={() => settleConflict(item.key, { type: "discard" })}>
                {t("sftp.edit.conflict.discard")}
              </button>
            </div>
          </div>
        </div>
      ))}
      <div className={`sftp-panes ${externalDrag && remoteReady() && preparing === null ? "external-drag" : ""}`}>
        <FilePane
          title={t("sftp.pane.local")}
          side="local"
          panelToken={panelToken}
          panelVisible={visible}
          path={localPath}
          entries={localVisible}
          loading={localLoading}
          error={localError}
          showHidden={showHiddenLocal}
          onToggleHidden={setShowHiddenLocal}
          showSize={settings.showSize}
          showDate={settings.showMtime}
          showMode={false}
          useHiddenFlag
          selection={localSelection}
          onSelect={setLocalSelection} enabled={enabled} blocked={!!(menu || conflict || editConflicts.length || renameTarget || newFolderSide || permTarget)}
          onOpen={(target) => openLocal(target)}
          join={(name) => localJoin(localPath, name)}
          onBack={backLocal}
          onUp={() => localParent(localPath) !== localPath && openLocal(localParent(localPath))}
          onHome={() => void invoke<string>("local_home").then((home) => openLocal(home))}
          onRefresh={() => void refreshLocal(localPath)}
          onMkdir={() => setNewFolderSide("local")}
          dblClickTransfer={settings.sftpDblClickTransfer}
          onTransfer={(group) => submit("local", group, localPath)}
          onRename={(entry) => setRenameTarget({ side: "local", entry, name: entry.name })}
          onDelete={(entry) => {
            void localAction("remove", {
              path: localJoin(localPath, entry.name),
              isDir: entry.isDir,
            }).catch((error) => onToast("err", String(error)));
          }}
          onPerms={() => {}}
          onDropAt={dispatchDrop}
          onMenu={(entry, group, x, y) => setMenu({ x, y, side: "local", entry, group })}
        />

        <div className="sftp-divider" />

        <FilePane
          title={t("sftp.pane.remote")}
          side="remote"
          panelToken={panelToken}
          panelVisible={visible}
          key={remotePath}
          path={remotePath}
          entries={remoteVisible}
          loading={remoteLoading}
          error={remoteError}
          showHidden={showHiddenRemote}
          onToggleHidden={setShowHiddenRemote}
          showSize={settings.showSize}
          showDate={settings.showMtime}
          showMode
          useHiddenFlag={false}
          dirtyNames={dirtyRemoteNames}
          selection={remoteSelection}
          onSelect={setRemoteSelection} enabled={enabled} blocked={!!(menu || conflict || editConflicts.length || renameTarget || newFolderSide || permTarget)}
          onOpen={(target) => openRemote(target)}
          join={(name) => remoteJoin(remotePath, name)}
          onBack={backRemote}
          onUp={() => remotePath !== "/" && openRemote(remoteParent(remotePath))}
          onHome={() => void goRemoteHome()}
          onRefresh={() => void refreshRemote(remotePath)}
          onMkdir={() => remoteReady() && setNewFolderSide("remote")}
          dblClickTransfer={settings.sftpDblClickTransfer}
          onTransfer={(group) => submit("remote", group, remotePath)}
          onRename={(entry) => setRenameTarget({ side: "remote", entry, name: entry.name })}
          onDelete={(entry) => {
            void removeRemote(entry).catch((error) => onToast("err", String(error)));
          }}
          onPerms={(entry) => setPermTarget({ entry })}
          onDropAt={dispatchDrop}
          onMenu={(entry, group, x, y) => setMenu({ x, y, side: "remote", entry, group })}
        />
      </div>

      {preparing !== null && <div className="sftp-detail">
        <span>{t("sftp.batch.preparing", preparing)}</span>
        <div className="sftp-detail-actions"><button onClick={transfers.cancelQueued}>{t("transfer.cancelQueued")}</button></div>
      </div>}
      {report && <div className="sftp-detail">
        <span>{t("sftp.batch.result", report.success, report.skipped, report.failed, report.cancelled)}</span>
        <div className="sftp-detail-actions"><button onClick={() => setReport(null)}>{t("common.close")}</button></div>
        {!!report.details.length && <details className="sftp-batch-details">
          <summary>{t("sftp.detail.expand")}</summary>{report.details.join("\n")}
        </details>}
      </div>}
      {menu && (
        <>
          <div className="menu-backdrop" onMouseDown={(event) => event.preventDefault()} onClick={() => setMenu(null)} />
          <div className="context-menu" style={{ left: menu.x, top: menu.y }} onMouseDown={(event) => event.preventDefault()}>
            {menu.group.length > 1 ? <>
              <button disabled={!enabled} onClick={() => submit(menu.side, menu.group, menu.side === "local" ? localPath : remotePath)}>
                {t(menu.side === "local" ? "sftp.batch.upload" : "sftp.batch.download", menu.group.length)}
              </button>
              <hr />
              <button onClick={() => menu.side === "local" ? setLocalSelection(selectAll(localOrder)) : setRemoteSelection(selectAll(remoteOrder))}>{t("sftp.batch.all")}</button>
              <button onClick={() => (menu.side === "local" ? setLocalSelection : setRemoteSelection)(selectAll())}>{t("sftp.batch.clear")}</button>
            </> : <>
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
                {t("sftp.menu.open")}
              </button>
            ) : (
              <button
                disabled={!enabled}
                onClick={() => {
                  submit(menu.side, menu.group, menu.side === "local" ? localPath : remotePath);
                  setMenu(null);
                }}
              >
                {menu.side === "local" ? t("sftp.menu.upload") : t("sftp.menu.download")}
              </button>
            )}
            {!menu.entry.isDir &&
              (menu.side === "local" ? (
                <button
                  onClick={() => {
                    const target = menu.entry;
                    setMenu(null);
                    void openLocalWithEditor(localJoin(localPath, target.name));
                  }}
                >
                  {t("sftp.edit.open")}
                </button>
              ) : editByRemote.get(remoteJoin(remotePath, menu.entry.name))?.dirty ? (
                <>
                  <button
                    disabled={editByRemote.get(remoteJoin(remotePath, menu.entry.name))?.uploading}
                    onClick={() => {
                      const fullRemote = remoteJoin(remotePath, menu.entry.name);
                      setMenu(null);
                      void uploadEdit(fullRemote);
                    }}
                  >
                    {t("sftp.edit.upload")}
                  </button>
                  <button
                    className="danger-text"
                    disabled={editByRemote.get(remoteJoin(remotePath, menu.entry.name))?.uploading}
                    onClick={() => {
                      const fullRemote = remoteJoin(remotePath, menu.entry.name);
                      setMenu(null);
                      void discardRemoteEdit(fullRemote);
                    }}
                  >
                    {t("sftp.edit.discard")}
                  </button>
                </>
              ) : (
                <button
                  onClick={() => {
                    const target = menu.entry;
                    setMenu(null);
                    void openRemoteWithEditor(target);
                  }}
                >
                  {t("sftp.edit.open")}
                </button>
              ))}
            <button
              onClick={() => {
                setRenameTarget({ side: menu.side, entry: menu.entry, name: menu.entry.name });
                setMenu(null);
              }}
            >
              {t("common.rename")}
            </button>
            {menu.side === "remote" && (
              <button
                onClick={() => {
                  setPermTarget({ entry: menu.entry });
                  setMenu(null);
                }}
              >
                {t("sftp.menu.perms")}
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
              {t("common.delete")}
            </button>
            </>}
          </div>
        </>
      )}

      {visible && conflict && (
        <ConflictDialog
          request={conflict}
          key={conflict.id}
          onDecision={conflict.resolve}
        />
      )}

      {renameTarget && (
        <TextDialog
          title={t("sftp.dialog.renameTitle")}
          placeholder={t("sftp.dialog.renamePlaceholder")}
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
          title={t("sftp.dialog.mkdirTitle")}
          placeholder={t("sftp.dialog.mkdirPlaceholder")}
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

    </div>
  );
}

// MARK: 单栏

type PaneDrag = {
  pointerId: number;
  startX: number;
  startY: number;
  side: PaneSide;
  group: Entry[];
  label: string;
  activate: () => void;
  active: boolean;
  /// 拖动起点所在来源目录（按拖动开始时固定，不被中途刷新改写）
  sourcePath: string;
  panelToken: string;
};


/// 页内拖动源栏标记（同一面板两栏实例共享，目标栏高亮判定用）
let activePaneDrag: { side: PaneSide; panelToken: string } | null = null;

/// 拖动浮签（跟随指针的 ghost）
let dragGhost: HTMLDivElement | null = null;

function ensureGhost(drag: PaneDrag) {
  if (dragGhost) return;
  const ghost = document.createElement("div");
  ghost.className = "drag-ghost";
  ghost.textContent = drag.label;
  document.body.appendChild(ghost);
  dragGhost = ghost;
}

function moveGhost(x: number, y: number) {
  if (!dragGhost) return;
  dragGhost.style.left = `${x + 10}px`;
  dragGhost.style.top = `${y + 10}px`;
}

function removeGhost() {
  dragGhost?.remove();
  dragGhost = null;
}

/// 释放本栏发起的拖动状态：只清理自己登记的共享标记与浮签
function releasePaneDrag(drag: PaneDrag, side: PaneSide) {
  if (drag.active) removeGhost();
  if (
    activePaneDrag &&
    activePaneDrag.side === side &&
    activePaneDrag.panelToken === drag.panelToken
  ) {
    activePaneDrag = null;
  }
}
function FilePane({
  title,
  side,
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
  dirtyNames,
  selection,
  onSelect,
  enabled,
  blocked,
  onOpen,
  join,
  onBack,
  onUp,
  onHome,
  onRefresh,
  onMkdir,
  onTransfer,
  onRename,
  dblClickTransfer,
  onDelete,
  onPerms,
  onDropAt,
  panelToken,
  panelVisible,
  onMenu,
}: {
  title: string;
  /// 栏侧（title 已入 L10n，判定一律用本字段）
  side: PaneSide;
  panelToken: string;
  panelVisible: boolean;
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
  /// 远程面板：有未回传修改的文件名集合（行首警示圆点）
  dirtyNames?: Set<string>;
  /// 选中完整路径（与父层两侧各自的完整路径一致）
  selection: Selection;
  onSelect: (next: Selection) => void;
  enabled: boolean;
  blocked: boolean;
  onOpen: (target: string) => void;
  join: (name: string) => string;
  onBack: () => void;
  onUp: () => void;
  onHome: () => void;
  onRefresh: () => void;
  onMkdir: () => void;
  onTransfer: (group: Entry[]) => void;
  /// 双击文件是否触发传输（设置开关，默认关闭；双击目录始终进入）
  dblClickTransfer: boolean;
  onRename: (entry: Entry) => void;
  onDelete: (entry: Entry) => void;
  onPerms: (entry: Entry) => void;
  onDropAt: (target: PaneSide, drag: PaneDrag) => void;
  onMenu: (entry: Entry, group: Entry[], x: number, y: number) => void;
}) {
  const t = useT();
  const paneRef = useRef<HTMLDivElement | null>(null);
  const listRef = useRef<HTMLDivElement | null>(null);
  const moreRef = useRef<HTMLDivElement | null>(null);
  const moreButtonRef = useRef<HTMLButtonElement | null>(null);
  /// 实测面板/列表内宽与滚动条宽度，表头与行共用同一列宽来源
  const [metrics, setMetrics] = useState({ paneWidth: 0, listWidth: 0, scrollbar: 0 });
  const [moreOpen, setMoreOpen] = useState(false);
  const [detailOpen, setDetailOpen] = useState(false);
  const [copied, setCopied] = useState(false);

  useEffect(() => {
    const pane = paneRef.current;
    const list = listRef.current;
    if (!pane || !list) return;
    const measure = () => {
      const next = {
        paneWidth: pane.clientWidth,
        listWidth: list.clientWidth,
        scrollbar: Math.max(0, list.offsetWidth - list.clientWidth),
      };
      setMetrics((old) =>
        old.paneWidth === next.paneWidth &&
        old.listWidth === next.listWidth &&
        old.scrollbar === next.scrollbar
          ? old
          : next,
      );
    };
    measure();
    if (typeof ResizeObserver === "undefined") {
      window.addEventListener("resize", measure);
      return () => window.removeEventListener("resize", measure);
    }
    const observer = new ResizeObserver(measure);
    observer.observe(pane);
    observer.observe(list);
    return () => observer.disconnect();
  }, []);

  // 条目或显示列变化后重测一次（滚动条出现/消失会改变列表可用宽）
  useEffect(() => {
    const pane = paneRef.current;
    const list = listRef.current;
    if (!pane || !list) return;
    const next = {
      paneWidth: pane.clientWidth,
      listWidth: list.clientWidth,
      scrollbar: Math.max(0, list.offsetWidth - list.clientWidth),
    };
    setMetrics((old) =>
      old.paneWidth === next.paneWidth &&
      old.listWidth === next.listWidth &&
      old.scrollbar === next.scrollbar
        ? old
        : next,
    );
  }, [entries.length, loading, error, showSize, showDate, showMode]);

  useEffect(() => {
    setDetailOpen(false);
    setCopied(false);
  }, [selection]);

  useEffect(() => {
    setMoreOpen(false);
  }, [path]);

  useEffect(() => {
    if (!moreOpen) return;
    const onDown = (event: PointerEvent) => {
      if (!moreRef.current?.contains(event.target as Node)) setMoreOpen(false);
    };
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        setMoreOpen(false);
        moreButtonRef.current?.focus({ preventScroll: true });
      }
    };
    window.addEventListener("pointerdown", onDown);
    window.addEventListener("keydown", onKey);
    return () => {
      window.removeEventListener("pointerdown", onDown);
      window.removeEventListener("keydown", onKey);
    };
  }, [moreOpen]);
  const [dragOver, setDragOver] = useState(false);
  const ownSide = side;
  /// 页内拖拽自实现（dragDropEnabled 开启后 HTML5 dragstart 被原生拖放拦截）：
  /// 两栏共享模块级拖动标记（目标栏高亮用）；pointerdown 记录起点与会话来源，
  /// move 超阈值激活 ghost，up 时按真实落点的目标栏派发，负载保留来源路径与会话身份。
  const dragRef = useRef<PaneDrag | null>(null);
  const suppressClick = useRef(false);
  const dropRef = useRef(onDropAt);
  dropRef.current = onDropAt;

  useEffect(() => {
    if (!panelVisible) {
      setDragOver(false);
      return;
    }
    function paneSideAt(x: number, y: number): PaneSide | null {
      const el = document.elementFromPoint(x, y);
      const pane = el?.closest(".sftp-pane") as HTMLElement | null;
      if (!pane || pane.dataset.panelToken !== panelToken) return null;
      const found = pane.dataset.side as PaneSide | undefined;
      return found === "local" || found === "remote" ? found : null;
    }
    function onMove(event: PointerEvent) {
      const drag = dragRef.current;
      if (!drag || drag.pointerId !== event.pointerId) return;
      if (!drag.active && Math.hypot(event.clientX - drag.startX, event.clientY - drag.startY) < 5) {
        return;
      }
      if (!drag.active) drag.activate();
      drag.active = true;
      activePaneDrag = { side: ownSide, panelToken: drag.panelToken };
      ensureGhost(drag);
      moveGhost(event.clientX, event.clientY);
    }
    function onUp(event: PointerEvent) {
      const drag = dragRef.current;
      if (drag && drag.pointerId !== event.pointerId) return;
      dragRef.current = null;
      setDragOver(false);
      if (!drag) return;
      releasePaneDrag(drag, ownSide);
      if (!drag.active) return;
      suppressClick.current = true;
      const targetSide = paneSideAt(event.clientX, event.clientY);
      if (targetSide && targetSide !== ownSide) dropRef.current(targetSide, drag);
    }
    function onCancel(event: PointerEvent) {
      const drag = dragRef.current;
      if (drag && drag.pointerId !== event.pointerId) return;
      dragRef.current = null;
      setDragOver(false);
      if (drag) releasePaneDrag(drag, ownSide);
    }
    // 目标栏高亮：两栏共享的 move 监听按落点亮自己
    function onHover(event: PointerEvent) {
      if (!activePaneDrag) {
        setDragOver(false);
        return;
      }
      const side = paneSideAt(event.clientX, event.clientY);
      setDragOver(
        activePaneDrag.panelToken === panelToken && activePaneDrag.side !== ownSide && side === ownSide,
      );
    }
    function onBlur() {
      if (dragRef.current) releasePaneDrag(dragRef.current, ownSide);
      dragRef.current = null;
      setDragOver(false);
    }
    window.addEventListener("blur", onBlur);
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointermove", onHover);
    window.addEventListener("pointerup", onUp);
    window.addEventListener("pointercancel", onCancel);
    return () => {
      window.removeEventListener("blur", onBlur);
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointermove", onHover);
      window.removeEventListener("pointerup", onUp);
      window.removeEventListener("pointercancel", onCancel);
      // 卸载时清理本栏发起的未完成拖动，避免残留浮签或跨会话落点
      const drag = dragRef.current;
      dragRef.current = null;
      if (drag) releasePaneDrag(drag, ownSide);
    };
  }, [ownSide, panelVisible, panelToken]);

  const compact = metrics.paneWidth > 0 && metrics.paneWidth < 420;
  /// 列表内宽先扣内边距(8)与行内边距(24)，得到表头/行共用的列宽预算
  const columnBudget = metrics.listWidth > 0 ? metrics.listWidth - 32 : 500;
  const columns = planColumns(columnBudget, showSize, showDate, showMode);
  const order = entries.map((entry) => join(entry.name));
  const selected = entries.filter((entry) => selection.paths.has(join(entry.name)));
  const selectedEntry = selected.length === 1 ? selected[0] : null;
  const selectedPath = selectedEntry ? join(selectedEntry.name) : "";
  const folders = selected.filter((entry) => entry.isDir).length;
  const total = selected.reduce((sum, entry) => sum + entry.size, 0);
  const groupFor = (entry: Entry) => selection.paths.has(join(entry.name)) ? selected : [entry];
  const detailCopyText = selectedEntry
    ? [
        `${t("sftp.col.name")}: ${selectedEntry.name}`,
        `${t("sftp.detail.path")}: ${selectedPath}`,
        `${t("sftp.col.size")}: ${selectedEntry.isDir ? "-" : formatSize(selectedEntry.size)}`,
        `${t("sftp.col.mtime")}: ${formatDate(selectedEntry.mtime)}`,
        ...(showMode ? [`${t("sftp.col.mode")}: ${formatMode(selectedEntry.permissions)}`] : []),
      ].join("\n")
    : "";
  const copyValue = (text: string) => {
    if (!text) return;
    const task = navigator.clipboard?.writeText(text);
    if (!task) return;
    void task
      .then(() => {
        setCopied(true);
        window.setTimeout(() => setCopied(false), 1500);
      })
      .catch(() => {});
  };
  const paneStyle = {
    "--sftp-scrollbar": `${metrics.scrollbar}px`,
    "--sftp-col-size": `${COL_SIZE}px`,
    "--sftp-col-date": `${columns.showDate === "short" ? COL_DATE_SHORT : COL_DATE_FULL}px`,
    "--sftp-col-mode": `${COL_MODE}px`,
  } as CSSProperties;

  return (
    <div
      ref={paneRef}
      className={`sftp-pane ${dragOver && enabled ? "drag-over" : ""}`}
      data-side={ownSide}
      data-panel-token={panelToken}
      style={paneStyle}
    >
      <div className="sftp-nav">
        <span className="sftp-cap">{title}</span>
        <button onClick={onBack} title={t("sftp.toolbar.back")} aria-label={t("sftp.toolbar.back")}>
          ‹
        </button>
        <button
          onClick={onUp}
          disabled={path === "/" || path === localParent(path)}
          title={t("sftp.toolbar.up")}
          aria-label={t("sftp.toolbar.up")}
        >
          ↑
        </button>
        {!compact && (
          <>
            <button onClick={onHome}>{t("sftp.toolbar.home")}</button>
            <button onClick={onMkdir}>{t("sftp.toolbar.mkdir")}</button>
          </>
        )}
        <button onClick={onRefresh}>{t("sftp.toolbar.refresh")}</button>
        <span className="sftp-path" title={path}>
          {path}
        </span>
        {!compact && (
          <input
            className="toggle"
            type="checkbox"
            title={t("sftp.toolbar.hidden")}
            aria-label={t("sftp.toolbar.hidden")}
            checked={showHidden}
            onChange={(event) => onToggleHidden(event.target.checked)}
          />
        )}
        {compact && (
          <div className="sftp-more" ref={moreRef}>
            <button
              ref={moreButtonRef}
              onClick={() => setMoreOpen((open) => !open)}
              title={t("sftp.toolbar.more")}
              aria-label={t("sftp.toolbar.more")}
              aria-haspopup="menu"
              aria-expanded={moreOpen}
            >
              ⋯
            </button>
            {moreOpen && (
              <div className="sftp-more-menu" role="menu">
                <button
                  role="menuitem"
                  onClick={() => {
                    setMoreOpen(false);
                    onHome();
                  }}
                >
                  {t("sftp.toolbar.home")}
                </button>
                <button
                  role="menuitem"
                  onClick={() => {
                    setMoreOpen(false);
                    onMkdir();
                  }}
                >
                  {t("sftp.toolbar.mkdir")}
                </button>
                <button
                  role="menuitemcheckbox"
                  aria-checked={showHidden}
                  className={showHidden ? "sftp-more-state" : ""}
                  onClick={() => {
                    onToggleHidden(!showHidden);
                    setMoreOpen(false);
                  }}
                >
                  {showHidden ? `✓ ${t("sftp.toolbar.hiddenShown")}` : t("sftp.toolbar.hiddenHidden")}
                </button>
              </div>
            )}
          </div>
        )}
      </div>

      <div className="sftp-head">
        <span className="sftp-col-name">{t("sftp.col.name")}</span>
        {columns.showSize && <span className="sftp-col-size">{t("sftp.col.size")}</span>}
        {columns.showDate && <span className="sftp-col-date">{t("sftp.col.mtime")}</span>}
        {columns.showMode && <span className="sftp-col-mode">{t("sftp.col.mode")}</span>}
      </div>

      {error && <div className="sftp-error">{error}</div>}
      {loading && <div className="sftp-hint">{t("sftp.loading")}</div>}
      {!loading && entries.length === 0 && <div className="sftp-hint">{t("sftp.emptyDir")}</div>}

      <div className="sftp-list" ref={listRef} tabIndex={0} role="listbox" aria-multiselectable="true" aria-label={title}
        onKeyDown={(event) => {
          if (event.target !== event.currentTarget || blocked || moreOpen || !panelVisible || loading) return;
          if (event.ctrlKey && !event.altKey && event.key.toLowerCase() === "a") onSelect(selectAll(order));
          else if (event.key === "Escape") onSelect(selectAll());
          else return;
          event.preventDefault();
          event.stopPropagation();
        }}
        onClick={(event) => {
          if (!suppressClick.current && event.target === event.currentTarget) onSelect(selectAll());
        }}
        onPointerDownCapture={() => { suppressClick.current = false; }}
      >
        {entries.map((entry) => (
          <div
            key={entry.name}
            role="option" aria-selected={selection.paths.has(join(entry.name))}
            className={`sftp-row ${selection.paths.has(join(entry.name)) ? "selected" : ""}`}
            onClick={(event) => {
              if (suppressClick.current || loading) return;
              onSelect(pick(selection, order, join(entry.name), event.ctrlKey, event.shiftKey));
            }}
            onDoubleClick={(event) => {
              if (event.ctrlKey || event.shiftKey || suppressClick.current || loading) return;
              if (entry.isDir) onOpen(join(entry.name));
              else if (dblClickTransfer && enabled) onTransfer([entry]);
            }}
            onContextMenu={(event) => {
              event.preventDefault();
              if (loading) return;
              listRef.current?.focus({ preventScroll: true });
              const group = groupFor(entry);
              if (group.length === 1) onSelect(selectAll([join(entry.name)]));
              onMenu(entry, group, event.clientX, event.clientY);
            }}
            onPointerDown={(event) => {
              // 左键记录拖动起点（move 超阈值激活；点击/双击不受影响）
              if (event.button !== 0 || loading) return;
              listRef.current?.focus({ preventScroll: true });
              const group = groupFor(entry);
              dragRef.current = {
                pointerId: event.pointerId,
                startX: event.clientX,
                startY: event.clientY,
                side, group,
                label: group.length > 1 ? t("sftp.batch.drag", group.length) : entry.name,
                activate: () => { if (group.length === 1) onSelect(selectAll([join(entry.name)])); },
                active: false,
                sourcePath: path,
                panelToken,
              };
            }}
          >
            <span className={`sftp-icon ${entry.isDir ? "dir" : ""}`}>
              {entry.isDir ? "▸" : entry.isSymlink ? "↗" : "·"}
            </span>
            {dirtyNames?.has(entry.name) && <span className="edit-dirty" title={t("sftp.edit.upload")} />}
            <span className="sftp-name">
              {entry.name}
              {entry.isSymlink ? " ↗" : ""}
            </span>
            {columns.showSize && (
              <span className="sftp-size">{entry.isDir ? "-" : formatSize(entry.size)}</span>
            )}
            {columns.showDate && (
              <span className="sftp-date" title={formatDate(entry.mtime)}>
                {columns.showDate === "short" ? formatDateShort(entry.mtime) : formatDate(entry.mtime)}
              </span>
            )}
            {columns.showMode && <span className="sftp-mode">{formatMode(entry.permissions)}</span>}
          </div>
        ))}
      </div>

      {selected.length > 1 && <div className="sftp-detail">
        <span className="sftp-batch-summary">{folders === selected.length
          ? t("sftp.batch.folders", folders)
          : folders ? t("sftp.batch.mixed", selected.length, selected.length - folders, folders)
          : t("sftp.batch.files", selected.length, total ? formatSize(total) : "0 B")}</span>
        <div className="sftp-detail-actions">
          <button onClick={() => onSelect(selectAll())}>{t("sftp.batch.clear")}</button>
          <button disabled={!enabled} onClick={() => onTransfer(selected)}>
            {t(side === "local" ? "sftp.menu.upload" : "sftp.menu.download")}
          </button>
        </div>
      </div>}
      {selectedEntry && (
        <div className="sftp-detail">
          <div className="sftp-detail-main">
            <span className="sftp-detail-name" title={selectedEntry.name}>
              {selectedEntry.name}
            </span>
            <span className="sftp-detail-meta">
              {selectedEntry.isDir ? "-" : formatSize(selectedEntry.size)}
            </span>
            <span className="sftp-detail-meta" title={formatDate(selectedEntry.mtime)}>
              {formatDate(selectedEntry.mtime)}
            </span>
            {showMode && (
              <span className="sftp-detail-meta">{formatMode(selectedEntry.permissions)}</span>
            )}
          </div>
          <div className="sftp-detail-actions">
            <button
              onClick={() => copyValue(detailCopyText)}
              title={t("sftp.detail.copy")}
              aria-label={t("sftp.detail.copy")}
            >
              {copied ? t("sftp.detail.copied") : t("sftp.detail.copy")}
            </button>
            <button
              onClick={() => setDetailOpen((open) => !open)}
              aria-expanded={detailOpen}
              title={detailOpen ? t("sftp.detail.collapse") : t("sftp.detail.expand")}
            >
              {detailOpen ? t("sftp.detail.collapse") : t("sftp.detail.expand")}
            </button>
          </div>
          {detailOpen && (
            <div className="sftp-detail-full">
              <div className="sftp-detail-line">
                <b>{t("sftp.col.name")}</b>
                <span>{selectedEntry.name}</span>
              </div>
              <div className="sftp-detail-line">
                <b>{t("sftp.detail.path")}</b>
                <span>{selectedPath}</span>
              </div>
              <div className="sftp-detail-line">
                <b>{t("sftp.col.size")}</b>
                <span>
                  {selectedEntry.isDir
                    ? "-"
                    : `${formatSize(selectedEntry.size)} (${selectedEntry.size})`}
                </span>
              </div>
              <div className="sftp-detail-line">
                <b>{t("sftp.col.mtime")}</b>
                <span>{formatDate(selectedEntry.mtime)}</span>
              </div>
              {showMode && (
                <div className="sftp-detail-line">
                  <b>{t("sftp.col.mode")}</b>
                  <span>{formatMode(selectedEntry.permissions)}</span>
                </div>
              )}
              {useHiddenFlag && (
                <div className="sftp-detail-line">
                  <b>{t("sftp.detail.hiddenFlag")}</b>
                  <span>{selectedEntry.hidden ? t("sftp.detail.yes") : t("sftp.detail.no")}</span>
                </div>
              )}
            </div>
          )}
        </div>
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
  const t = useT();
  const [applyAll, setApplyAll] = useState(false);
  const renamed = bumpedName(request.name, 1);
  return (
    <div className="modal-backdrop">
      <div className="modal dialog" style={{ width: "min(440px, 92vw)" }}>
        <h2>{t("sftp.conflict.title")}</h2>
        <p className="dialog-text">{t("sftp.conflict.text", request.name)}</p>
        <div className="conflict-sizes">
          <div>
            <span>{request.isUpload ? t("sftp.conflict.sourceLocal") : t("sftp.conflict.sourceRemote")}</span>
            {/* 下载方向大小来自目录列表，拖拽入队时可能未知（0）——按 mac 口径显示 "-" */}
            <b>{request.sourceSize > 0 ? formatSize(request.sourceSize) : "-"}</b>
          </div>
          <div>
            <span>{request.isUpload ? t("sftp.conflict.destRemote") : t("sftp.conflict.destLocal")}</span>
            <b>{formatSize(request.destSize)}</b>
          </div>
        </div>
        {request.protectedPath ? <p className="form-hint">{t("sftp.batch.busy")}</p> : (
        <label className="conflict-applyall">
          <input
            className="toggle"
            type="checkbox"
            checked={applyAll}
            onChange={(event) => setApplyAll(event.target.checked)}
          />
          <span>{t("sftp.conflict.applyAll")}</span>
        </label>
        )}
        <div className="dialog-actions">
          <button autoFocus onClick={() => onDecision({ type: "skip" }, applyAll)}>{t("sftp.conflict.skip")}</button>
          {!request.multiple && !request.protectedPath && <button onClick={() => onDecision({ type: "merge" }, false)}>{t("sftp.conflict.merge")}</button>}
          <button onClick={() => onDecision({ type: "rename", name: renamed }, applyAll)}>
            {t("common.rename")}
          </button>
          {!request.protectedPath && <button className="primary" onClick={() => onDecision({ type: "overwrite" }, applyAll)}>
            {t("sftp.conflict.overwrite")}
          </button>}
        </div>
        <div className="form-hint">{t("sftp.conflict.renameHint", renamed)}</div>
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
  const t = useT();
  const [value, setValue] = useState(initial);
  return (
    <div className="modal-backdrop" onClick={onCancel}>
      <div className="modal dialog" style={{ width: "min(360px, 92vw)" }} onClick={(event) => event.stopPropagation()}>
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
          <button onClick={onCancel}>{t("common.cancel")}</button>
          <button className="primary" onClick={() => onConfirm(value)}>
            {t("common.ok")}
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
  const t = useT();
  const rows = [t("sftp.perm.owner"), t("sftp.perm.group"), t("sftp.perm.other")];
  return (
    <div className="modal-backdrop" onClick={onCancel}>
      <div className="modal dialog" style={{ width: "min(380px, 92vw)" }} onClick={(event) => event.stopPropagation()}>
        <h2>{t("sftp.perm.title", name)}</h2>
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
          {t("sftp.perm.octal")} <b>{formatMode(perm)}</b>
        </div>
        <div className="dialog-actions">
          <button onClick={onCancel}>{t("common.cancel")}</button>
          <button className="primary" onClick={() => onConfirm(perm)}>
            {t("common.ok")}
          </button>
        </div>
      </div>
    </div>
  );
}

// MARK: 工具函数


/// 列宽常量（CSS 逻辑像素）：文件名优先预留 120，其余按大小、时间、远端权限分配
const COL_NAME_MIN = 120;
const COL_SIZE = 80;
const COL_DATE_FULL = 120;
// 短时间「MM-DD HH:mm」11 字符：11px 等宽实测约 73px，加左内边距 10px 共 83px，留余量避免省略
const COL_DATE_SHORT = 86;
const COL_MODE = 78;

type ColumnPlan = {
  showSize: boolean;
  showDate: "full" | "short" | null;
  showMode: boolean;
};

/// 按列表实际可用列宽决定显示列：空间不足依次移权限到详情、缩短时间、移时间与大小到详情；
/// 用户主动关闭的列（wantSize/wantDate 为 false）不会自动回显
function planColumns(
  budget: number,
  wantSize: boolean,
  wantDate: boolean,
  wantMode: boolean,
): ColumnPlan {
  const remaining = budget - COL_NAME_MIN;
  let showSize = false;
  let showDate: ColumnPlan["showDate"] = null;
  let showMode = false;
  if (wantDate) {
    const sizeCost = wantSize ? COL_SIZE : 0;
    if (remaining >= sizeCost + COL_DATE_FULL) {
      showDate = "full";
      showSize = wantSize;
      if (wantMode && remaining >= sizeCost + COL_DATE_FULL + COL_MODE) showMode = true;
    } else if (remaining >= sizeCost + COL_DATE_SHORT) {
      showDate = "short";
      showSize = wantSize;
    }
  } else {
    if (wantSize && remaining >= COL_SIZE) showSize = true;
    if (wantMode && remaining >= (showSize ? COL_SIZE : 0) + COL_MODE) showMode = true;
    // 大小列优先级高于权限：大小放不下时权限同样移入详情
    if (wantSize && !showSize) showMode = false;
  }
  return { showSize, showDate, showMode };
}

/// 两侧共用的可见条目过滤：本地面板额外按 Windows 隐藏属性
function filterVisibleEntries(
  entries: Entry[],
  showHidden: boolean,
  useHiddenFlag: boolean,
): Entry[] {
  return showHidden
    ? entries
    : entries.filter(
        (entry) => !entry.name.startsWith(".") && !(useHiddenFlag && entry.hidden),
      );
}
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

/// 外部编辑「另存为副本」的远端首选名：<原名>-edited[.ext]（占用时由 uniqueRemoteName 递增）
function editedName(name: string): string {
  const dot = name.lastIndexOf(".");
  if (dot > 0) return `${name.slice(0, dot)}-edited${name.slice(dot)}`;
  return `${name}-edited`;
}


function formatDate(mtime: number): string {
  if (!mtime) return "-";
  const date = new Date(mtime * 1000);
  const pad = (value: number) => String(value).padStart(2, "0");
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(
    date.getHours(),
  )}:${pad(date.getMinutes())}`;
}

/// 窄列时间格式：仅保留月-日 时:分，完整时间在标题和详情中查看
function formatDateShort(mtime: number): string {
  if (!mtime) return "-";
  const date = new Date(mtime * 1000);
  const pad = (value: number) => String(value).padStart(2, "0");
  return `${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(date.getHours())}:${pad(
    date.getMinutes(),
  )}`;
}

function formatMode(perm: number): string {
  return (perm & 0o777).toString(8).padStart(3, "0");
}
