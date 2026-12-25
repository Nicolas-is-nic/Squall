import { Channel, invoke } from "@tauri-apps/api/core";
import { open as openDialog } from "@tauri-apps/plugin-dialog";
import { useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from "react";
import { useT } from "./L10n";
import { CONTRACT_VER } from "./SshSessionEvents";
import {
  diagnosticCopyText,
  diagnosticDetailLines,
  diagnosticSuggestion,
  diagnosticSummary,
  formatElapsed,
  hostKeyKnownText,
  nodeLine,
  stageLabel,
} from "./SshDiagnostics";
import {
  applyTestEnvelope,
  buildTestBookmark,
  initialTestView,
  isTestingStatus,
  makeDiagnostic,
  newTestRequestId,
  parseTestPort,
  promptMatches,
  testCredentialFromForm,
  type CredentialStatus,
  type TestViewState,
} from "./SshTest";
import type { Bookmark, Envelope } from "./types";

type Props = {
  bookmarks: Bookmark[];
  folders: string[];
  draft: Bookmark;
  password: string;
  /// 当前认证方式的凭据状态（R02、R03）
  credentialStatus: CredentialStatus;
  credentialErrorCode?: number;
  error: string;
  onDraft: (bookmark: Bookmark) => void;
  onPassword: (password: string) => void;
  onSave: (bookmark: Bookmark) => Promise<boolean>;
  onDelete: (id: string) => Promise<DeleteOutcome>;
  onEdit: (bookmark: Bookmark) => void;
  onConnect: (bookmark: Bookmark) => void;
  onAddFolder: (name: string) => Promise<void>;
  onRemoveFolder: (name: string) => Promise<DeleteOutcome>;
  onDeleteFolder: (name: string) => Promise<DeleteOutcome>;
  onNewHost: (category?: string) => void;
  onExport: () => void;
  onImport: () => void;
  /// App 级模态（导出/导入对话框）挂起时 Esc 只关对话框，不冒泡关管理器
  escSuspended?: boolean;
  onClose: () => void;
  /// 从「新建主机」入口打开时直接进表单
  startInNewMode?: boolean;
  /// 删除后未能重新核对的主机
  verificationFailed?: boolean;
  frozenIds?: string[];
  onRetryRefresh: () => Promise<DeleteOutcome>;
  /// 取消编辑/切换表单时让旧口令读取失效
  onCancelEdit: () => void;
};

type Selection =
  | { kind: "host"; id: string }
  | { kind: "folder"; name: string }
  | null;

type DeleteRequest =
  | { kind: "host"; bookmark: Bookmark }
  | { kind: "folder"; name: string; count: number };
export type DeleteOutcome = {
  ok: boolean;
  error?: string;
  removedIds?: string[];
  refreshFailed?: boolean;
};

/// 保活输入解析：空为跟随全局，仅 1..4294967295 的十进制正整数有效
function parseKeepalive(text: string): { kind: "global" } | { kind: "valid"; value: number } | { kind: "invalid" } {
  const trimmed = text.trim();
  if (!trimmed) return { kind: "global" };
  if (!/^\d+$/.test(trimmed)) return { kind: "invalid" };
  const value = Number(trimmed);
  if (!Number.isSafeInteger(value) || value < 1 || value > 4294967295) return { kind: "invalid" };
  return { kind: "valid", value };
}
type MenuState = { x: number; y: number; folder: string } | null;

const AUTH_OPTIONS: { key: Bookmark["authKind"]; labelKey: string }[] = [
  { key: "password", labelKey: "manager.auth.password" },
  { key: "key", labelKey: "manager.auth.key" },
  { key: "agent", labelKey: "manager.auth.agent" },
];

/// 同一层级的主机自然序：host -> port -> title -> id（对齐 macOS HostOrder）
function hostOrder(a: Bookmark, b: Bookmark): number {
  const hostCmp = a.host
    .toLowerCase()
    .localeCompare(b.host.toLowerCase(), undefined, { numeric: true });
  if (hostCmp !== 0) return hostCmp;
  if (a.port !== b.port) return a.port - b.port;
  const titleCmp = a.title
    .toLowerCase()
    .localeCompare(b.title.toLowerCase(), undefined, { numeric: true });
  if (titleCmp !== 0) return titleCmp;
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
}

/// 连接管理器：工具条 + 左树 + 300px 表单（对齐 macOS ConnectionManagerView）
export default function ManagerView({
  bookmarks,
  folders,
  draft,
  password,
  credentialStatus,
  credentialErrorCode,
  error,
  onDraft,
  onPassword,
  onSave,
  onDelete,
  onEdit,
  onConnect,
  onAddFolder,
  onRemoveFolder,
  onDeleteFolder,
  onNewHost,
  onExport,
  onImport,
  onClose,
  startInNewMode = false,
  escSuspended = false,
  frozenIds = [],
  verificationFailed = false,
  onRetryRefresh,
  onCancelEdit,
}: Props) {
  const t = useT();
  const [search, setSearch] = useState("");
  const [deleteError, setDeleteError] = useState("");
  const [deleteRetry, setDeleteRetry] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [saving, setSaving] = useState(false);
  const [retryingRefresh, setRetryingRefresh] = useState(false);
  const [selected, setSelected] = useState<Selection>(null);
  const [formOpen, setFormOpen] = useState(false);
  /// 表单实例序号：每次新建/编辑都换 key，清空本地输入残留
  const [formSeq, setFormSeq] = useState(0);
  const [collapsed, setCollapsed] = useState<Set<string>>(new Set());
  const [newFolderOpen, setNewFolderOpen] = useState(false);
  const [newFolderName, setNewFolderName] = useState("");
  const [deleteRequest, setDeleteRequest] = useState<DeleteRequest | null>(null);
  const [menu, setMenu] = useState<MenuState>(null);
  const [newCategoryOpen, setNewCategoryOpen] = useState(false);
  const [newCategoryName, setNewCategoryName] = useState("");
  const frozen = useMemo(() => new Set(frozenIds), [frozenIds]);
  const staleEdit = !!draft.id && !bookmarks.some((item) => item.id === draft.id);
  const deleteTargetMissing = deleteRequest?.kind === "host"
    ? !bookmarks.some((item) => item.id === deleteRequest.bookmark.id)
    : deleteRequest?.kind === "folder" && deleteRequest.count > 0 &&
      !bookmarks.some((item) => item.category === deleteRequest.name);

  useEffect(() => {
    // 首页「新建主机」入口：挂载即进新建表单
    if (startInNewMode) {
      onNewHost();
      setFormOpen(true);
    }
    // 仅首次挂载触发
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);


  /// Esc 关闭：右键菜单打开时先关菜单；子模态（删除确认/新建文件夹/新建分类）自带 Esc 监听，这里跳过避免双重关闭；全关时关闭管理器
  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      if (menu) {
        setMenu(null);
        return;
      }
      if (escSuspended) return;
      if (deleteRequest || newFolderOpen || newCategoryOpen || saving || retryingRefresh) return;
      onClose();
    }
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [menu, deleteRequest, newFolderOpen, newCategoryOpen, saving, retryingRefresh, escSuspended, onClose]);
  const allCategories = useMemo(() => {
    const names = new Set<string>(folders);
    for (const bookmark of bookmarks) {
      if (bookmark.category) names.add(bookmark.category);
    }
    return [...names].sort((a, b) => a.localeCompare(b));
  }, [bookmarks, folders]);
  // 删除或刷新后清理已不存在的选择与折叠项
  useEffect(() => {
    setSelected((prev) => {
      if (!prev) return prev;
      if (prev.kind === "host" && !bookmarks.some((item) => item.id === prev.id)) return null;
      if (prev.kind === "folder" && !allCategories.includes(prev.name)) return null;
      return prev;
    });
    setCollapsed((prev) => {
      const next = new Set([...prev].filter((name) => allCategories.includes(name)));
      return next.size === prev.size ? prev : next;
    });
  }, [bookmarks, allCategories]);
  const keyword = search.trim().toLowerCase();
  const searching = keyword.length > 0;

  const groups = useMemo(() => {
    const keyword = search.trim().toLowerCase();
    const filtered = keyword
      ? bookmarks.filter((bookmark) =>
          `${bookmark.title} ${bookmark.host} ${bookmark.username}`
            .toLowerCase()
            .includes(keyword),
        )
      : bookmarks;
    const map = new Map<string, Bookmark[]>();
    for (const bookmark of filtered) {
      if (!bookmark.category) continue;
      const list = map.get(bookmark.category) ?? [];
      list.push(bookmark);
      map.set(bookmark.category, list);
    }
    const folderNames = [...map.keys()];
    if (!keyword) {
      for (const name of folders) {
        if (!folderNames.includes(name)) folderNames.push(name);
      }
    }
    folderNames.sort((a, b) => a.localeCompare(b));
    const ungrouped = filtered
      .filter((bookmark) => !bookmark.category)
      .sort(hostOrder);
    return { folderNames, map, ungrouped };
  }, [bookmarks, folders, search]);

  const isEmpty = bookmarks.length === 0 && folders.length === 0;
  const noMatch =
    !isEmpty && groups.folderNames.length === 0 && groups.ungrouped.length === 0;

  function openNewHost(category?: string) {
    onNewHost(category);
    setFormSeq((value) => value + 1);
    setFormOpen(true);
    setSelected(category ? { kind: "folder", name: category } : null);
  }

  function openEdit(bookmark: Bookmark) {
    if (frozen.has(bookmark.id)) return;
    onEdit(bookmark);
    setFormSeq((value) => value + 1);
    setFormOpen(true);
    setSelected({ kind: "host", id: bookmark.id });
  }

  function closeForm() {
    onCancelEdit();
    setFormOpen(false);
    setSelected(null);
  }

  /// 点击行选择时关闭表单但不改变已选行
  function dismissForm() {
    if (!formOpen) return;
    onCancelEdit();
    setFormOpen(false);
  }

  function toggleFolder(name: string) {
    setCollapsed((prev) => {
      const next = new Set(prev);
      if (next.has(name)) next.delete(name);
      else next.add(name);
      return next;
    });
  }

  function selectFolder(name: string) {
    setSelected({ kind: "folder", name });
    // 搜索时命中组强制展开，点击只选择，不改折叠状态
    if (!searching) toggleFolder(name);
  }

  async function confirmNewFolder() {
    const name = newFolderName.trim();
    if (!name) return;
    await onAddFolder(name);
    setNewFolderOpen(false);
    setNewFolderName("");
    setCollapsed((prev) => {
      const next = new Set(prev);
      next.delete(name);
      return next;
    });
  }

  function requestDelete(request: DeleteRequest) {
    if (saving || deleting || retryingRefresh || frozen.size > 0) return;
    setDeleteError("");
    setDeleteRetry(false);
    setDeleteRequest(request);
  }

  function dismissDelete() {
    if (deleting || retryingRefresh) return;
    setDeleteRequest(null);
    setDeleteError("");
    setDeleteRetry(false);
  }

  function finishDelete(removedIds: string[], request: DeleteRequest, editingId: string) {
    const removed = new Set(removedIds);
    if (request.kind === "host") removed.add(request.bookmark.id);
    setDeleteRequest(null);
    setDeleteError("");
    setDeleteRetry(false);
    if (editingId && removed.has(editingId)) {
      closeForm();
      return;
    }
    if (selected?.kind === "host" && removed.has(selected.id)) setSelected(null);
    if (request.kind === "folder") {
      setCollapsed((prev) => {
        if (!prev.has(request.name)) return prev;
        const next = new Set(prev);
        next.delete(request.name);
        return next;
      });
      setSelected((prev) => (prev?.kind === "folder" && prev.name === request.name ? null : prev));
    }
  }

  async function confirmDelete() {
    if (!deleteRequest || deleteTargetMissing || saving || deleting || retryingRefresh || frozen.size > 0) return;
    const request = deleteRequest;
    const editingId = draft.id;
    setDeleting(true);
    setDeleteError("");
    try {
      let result: DeleteOutcome;
      if (request.kind === "host") {
        result = await onDelete(request.bookmark.id);
      } else if (request.count > 0) {
        result = await onDeleteFolder(request.name);
      } else {
        result = await onRemoveFolder(request.name);
      }
      if (!result.ok) {
        setDeleteRetry(!!result.refreshFailed);
        setDeleteError(result.error || t("manager.deleteFailed"));
        return;
      }
      finishDelete(result.removedIds ?? [], request, editingId);
    } finally {
      setDeleting(false);
    }
  }

  async function retryRefresh() {
    if (deleting || retryingRefresh) return;
    const editingId = draft.id;
    setRetryingRefresh(true);
    setDeleteError("");
    try {
      const result = await onRetryRefresh();
      if (!result.ok) {
        setDeleteError(result.error || t("manager.refreshFailed"));
        return;
      }
      const removed = new Set(result.removedIds ?? []);
      setDeleteRequest(null);
      setDeleteRetry(false);
      if (editingId && removed.has(editingId)) closeForm();
      else if (selected?.kind === "host" && removed.has(selected.id)) setSelected(null);
    } finally {
      setRetryingRefresh(false);
    }
  }

  async function confirmNewCategory() {
    const name = newCategoryName.trim();
    if (!name) return;
    await onAddFolder(name);
    onDraft({ ...draft, category: name });
    setNewCategoryOpen(false);
    setNewCategoryName("");
  }

  function hostRow(bookmark: Bookmark) {
    const active = selected?.kind === "host" && selected.id === bookmark.id;
    return (
      <div key={bookmark.id} className={`manager-host ${active ? "selected" : ""}`}>
        <button
          className="manager-row-main"
          disabled={frozen.has(bookmark.id)}
          onClick={() => {
            setSelected({ kind: "host", id: bookmark.id });
            dismissForm();
          }}
          onDoubleClick={() => onConnect(bookmark)}
        >
          <span className="manager-host-caret" />
          <HostIcon />
          <span className="manager-host-name" title={bookmark.title}>
            {highlight(bookmark.title, search)}
          </span>
          <span className="manager-host-user" title={bookmark.username}>
            {bookmark.username}
          </span>
        </button>
        <span className="row-actions">
          <button
            className="row-action"
            disabled={frozen.has(bookmark.id)}
            title={frozen.has(bookmark.id) ? t("manager.frozenEdit") : undefined}
            onClick={() => openEdit(bookmark)}
          >
            {t("common.edit")}
          </button>
          <button
            className="row-action danger"
            disabled={frozen.size > 0}
            onClick={() => requestDelete({ kind: "host", bookmark })}
            aria-label={t("manager.deleteHost", bookmark.title)}
          >
            {t("common.delete")}
          </button>
        </span>
      </div>
    );
  }
  return (
    <div className="manager-overlay">
      <div className="manager-panel" inert={!!deleteRequest || saving || retryingRefresh}>
        <div className="manager-toolbar">
          <button
            className="manager-tool"
            onClick={() => {
              const category =
                selected?.kind === "folder" && allCategories.includes(selected.name)
                  ? selected.name
                  : undefined;
              openNewHost(category);
            }}
          >
            {t("manager.newHostBtn")}
          </button>
          <button
            className="manager-tool"
            onClick={() => {
              setNewFolderName("");
              setNewFolderOpen(true);
            }}
          >
            {t("manager.newFolderBtn")}
          </button>
          <button className="manager-tool" onClick={onExport}>
            {t("bookmark.export.button")}
          </button>
          <button className="manager-tool" onClick={onImport}>
            {t("bookmark.import.button")}
          </button>
          <input
            className="manager-search"
            aria-label={t("manager.searchHost")}
            value={search}
            onChange={(event) => setSearch(event.target.value)}
            placeholder={t("manager.searchHost")}
          />
          {/* 1.3.0 R5：右上角关闭钮（此前只能 Esc）；搜索框定宽右置不再拉满整行 */}
          <button className="manager-close" onClick={onClose} aria-label={t("common.close")}>
            ×
          </button>
        </div>

        <div className={`manager-body ${formOpen ? "editing" : ""}`}>
          <div className="manager-tree">
            {isEmpty ? (
              <div className="manager-empty">
                <FolderIcon />
                <span>{t("manager.empty")}</span>
              </div>
            ) : noMatch ? (
              <div className="manager-empty">
                <FolderIcon />
                <span>{t("manager.noMatch")}</span>
              </div>
            ) : (
              <>
                {groups.folderNames.map((name) => {
                  const items = groups.map.get(name) ?? [];
                  // 删除按未过滤集合计数：搜索态命中数不等于文件夹实际条目数
                  const total = bookmarks.filter((item) => item.category === name).length;
                  const isCollapsed = !searching && collapsed.has(name);
                  const isSelected = selected?.kind === "folder" && selected.name === name;
                  return (
                    <div className="manager-group" key={name}>
                      <div className={`manager-folder ${isSelected ? "selected" : ""}`}>
                        <button
                          className="manager-row-main"
                          aria-expanded={!isCollapsed}
                          onClick={() => selectFolder(name)}
                          onContextMenu={(event) => {
                            event.preventDefault();
                            setMenu({ x: event.clientX, y: event.clientY, folder: name });
                          }}
                        >
                          <span className={`manager-caret ${isCollapsed ? "" : "open"}`}>▸</span>
                          <FolderIcon />
                          <span className="manager-folder-name" title={name}>
                            {highlight(name, search)}
                          </span>
                          <span className="manager-folder-count">
                            {searching ? `${items.length}/${total}` : items.length}
                          </span>
                        </button>
                        <button
                          type="button"
                          className="row-action danger"
                          disabled={frozen.size > 0}
                          onClick={() => requestDelete({ kind: "folder", name, count: total })}
                          aria-label={t("manager.deleteFolder", name)}
                        >
                          {t("common.delete")}
                        </button>
                      </div>
                      {!isCollapsed && [...items].sort(hostOrder).map(hostRow)}
                    </div>
                  );
                })}
                {groups.ungrouped.map(hostRow)}
              </>
            )}
          </div>

          {formOpen && (
            <ManagerForm
              key={formSeq}
              draft={draft}
              password={password}
              credentialStatus={credentialStatus}
              credentialErrorCode={credentialErrorCode}
              categories={allCategories}
              error={staleEdit ? t("manager.staleEdit") : error}
              busy={saving || !!deleteRequest || retryingRefresh || frozen.has(draft.id) || staleEdit}
              onDraft={onDraft}
              onPassword={onPassword}
              bookmarks={bookmarks}
              onCancel={closeForm}
              onNewCategory={() => {
                setNewCategoryName("");
                setNewCategoryOpen(true);
              }}
              onSave={async (bookmark) => {
                if (staleEdit || saving || deleteRequest || retryingRefresh || frozen.has(bookmark.id)) return;
                setSaving(true);
                try {
                  if (await onSave(bookmark)) closeForm();
                } finally {
                  setSaving(false);
                }
              }}
            />
          )}
        </div>

        <div className="manager-foot">
          {frozen.size > 0 ? (
            <>
              <span className="manager-refresh-error">{t(verificationFailed ? "manager.verifyFailed" : "manager.refreshFailed")}</span>
              <button
                className="hint-btn"
                disabled={retryingRefresh || deleting}
                onClick={() => void retryRefresh()}
              >
                {t("manager.retryRefresh")}
              </button>
            </>
          ) : (
            !isEmpty && <span>{t("manager.doubleClickHint")}</span>
          )}
        </div>
      </div>

      {menu && (
        <>
          <div className="menu-backdrop" onClick={() => setMenu(null)} onContextMenu={(event) => {
            event.preventDefault();
            setMenu(null);
          }} />
          <div className="context-menu" style={{ left: menu.x, top: menu.y }}>
            <button
              onClick={() => {
                const folder = menu.folder;
                setMenu(null);
                openNewHost(folder);
              }}
            >
              {t("manager.newHost")}
            </button>
          </div>
        </>
      )}

      {newFolderOpen && (
        <Modal title={t("manager.newFolder")} onDismiss={() => setNewFolderOpen(false)} width={320}>
          <input
            className="dialog-input"
            autoFocus
            value={newFolderName}
            onChange={(event) => setNewFolderName(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") void confirmNewFolder();
            }}
          />
          <div className="dialog-actions">
            <button onClick={() => setNewFolderOpen(false)}>{t("common.cancel")}</button>
            <button className="primary" onClick={() => void confirmNewFolder()}>
              {t("common.save")}
            </button>
          </div>
        </Modal>
      )}

      {newCategoryOpen && (
        <Modal title={t("manager.newCategory")} onDismiss={() => setNewCategoryOpen(false)} width={280}>
          <input
            className="dialog-input"
            autoFocus
            value={newCategoryName}
            onChange={(event) => setNewCategoryName(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") void confirmNewCategory();
            }}
          />
          <div className="dialog-actions">
            <button onClick={() => setNewCategoryOpen(false)}>{t("common.cancel")}</button>
            <button className="primary" onClick={() => void confirmNewCategory()}>
              {t("common.save")}
            </button>
          </div>
        </Modal>
      )}

      {deleteRequest && (
        <Modal
          title={deleteRequest.kind === "host" ? t("manager.deleteHostTitle") : t("manager.deleteFolderTitle")}
          onDismiss={dismissDelete}
          width={380}
        >
          <p className="dialog-text">
            {deleteRequest.kind === "host"
              ? t("manager.deleteHostConfirm", deleteRequest.bookmark.title)
              : deleteRequest.count > 0
                ? t("manager.deleteFolderConfirm", deleteRequest.name, deleteRequest.count)
                : t("manager.deleteEmptyFolderConfirm", deleteRequest.name)}
          </p>
          {deleteError && <div className="modal-error">{deleteError}</div>}
          <div className="dialog-actions">
            <button onClick={dismissDelete} disabled={deleting || retryingRefresh}>
              {t("common.cancel")}
            </button>
            {deleteRetry ? (
              <button
                className="primary"
                disabled={deleting || retryingRefresh}
                onClick={() => void retryRefresh()}
              >
                {t("manager.retryRefresh")}
              </button>
            ) : (
              <button
                className="primary danger"
                disabled={deleting || deleteTargetMissing}
                onClick={() => void confirmDelete()}
              >
                {t("common.delete")}
              </button>
            )}
          </div>
        </Modal>
      )}
    </div>
  );
}

/// 右侧主机表单（300px，标签 58 右对齐）
function ManagerForm({
  bookmarks,
  draft,
  password,
  credentialStatus,
  credentialErrorCode,
  categories,
  error,
  busy,
  onDraft,
  onPassword,
  onCancel,
  onSave,
  onNewCategory,
}: {
  bookmarks: Bookmark[];
  draft: Bookmark;
  password: string;
  credentialStatus: CredentialStatus;
  credentialErrorCode?: number;
  categories: string[];
  error: string;
  busy: boolean;
  onDraft: (bookmark: Bookmark) => void;
  onPassword: (password: string) => void;
  onCancel: () => void;
  onSave: (bookmark: Bookmark) => Promise<void>;
  onNewCategory: () => void;
}) {
  const t = useT();
  const [hopsOpen, setHopsOpen] = useState(false);
  const [advancedOpen, setAdvancedOpen] = useState(false);
  const [portText, setPortText] = useState(String(draft.port || 22));
  const [keepaliveText, setKeepaliveText] = useState(
    draft.keepaliveInterval ? String(draft.keepaliveInterval) : "",
  );
  const draftIdRef = useRef(draft.id);
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const hopsBodyRef = useRef<HTMLDivElement | null>(null);
  const advancedBodyRef = useRef<HTMLDivElement | null>(null);

  // 测试状态：独立通道接收，不经过窗口广播，也不进入正式会话路由。
  const [testView, setTestView] = useState<TestViewState>(initialTestView);
  const testViewRef = useRef(testView);
  const testRequestRef = useRef<{
    id: string;
    prepMs: number;
    active: boolean;
    cancelled: boolean;
  } | null>(null);
  const testInFlightRef = useRef(false);
  const testVerWarnedRef = useRef(false);
  const [authAnswers, setAuthAnswers] = useState<string[]>([]);
  const [promptBusy, setPromptBusy] = useState(false);
  const promptBusyRef = useRef(false);
  const [detailsOpen, setDetailsOpen] = useState(false);
  const [copyState, setCopyState] = useState<"idle" | "copied" | "failed">("idle");

  function updateTestView(next: TestViewState) {
    testViewRef.current = next;
    setTestView(next);
  }

  useEffect(() => {
    // 切换到另一条书签时重置本地输入
    if (draftIdRef.current !== draft.id) {
      draftIdRef.current = draft.id;
      setPortText(String(draft.port || 22));
      setKeepaliveText(draft.keepaliveInterval ? String(draft.keepaliveInterval) : "");
      setHopsOpen(false);
      setAdvancedOpen(false);
    }
  }, [draft.id, draft.port, draft.keepaliveInterval]);

  useEffect(() => {
    // 卸载（关闭、换选、Esc）时作废旧请求并通知宿主释放
    return () => {
      const req = testRequestRef.current;
      testRequestRef.current = null;
      testInFlightRef.current = false;
      if (req) {
        req.active = false;
        req.cancelled = true;
        void invoke("close_ssh_test", { requestId: req.id }).catch(() => {});
      }
    };
  }, []);

  // 展开后仅在首个新增操作被底部遮挡时最小滚动，长列表不强滚到底
  useEffect(() => {
    if (!hopsOpen) return;
    const target = hopsBodyRef.current?.querySelector<HTMLElement>(".hop-row select, .text-button");
    const container = scrollRef.current;
    if (!target || !container) return;
    const targetRect = target.getBoundingClientRect();
    const containerRect = container.getBoundingClientRect();
    if (targetRect.bottom > containerRect.bottom) {
      container.scrollTop += targetRect.bottom - containerRect.bottom + 8;
    }
  }, [hopsOpen]);

  useEffect(() => {
    if (!advancedOpen) return;
    const target = advancedBodyRef.current?.querySelector<HTMLElement>("input");
    const container = scrollRef.current;
    if (!target || !container) return;
    const targetRect = target.getBoundingClientRect();
    const containerRect = container.getBoundingClientRect();
    if (targetRect.bottom > containerRect.bottom) {
      container.scrollTop += targetRect.bottom - containerRect.bottom + 8;
    }
  }, [advancedOpen]);

  const keepalive = parseKeepalive(keepaliveText);
  const categoryValue = draft.category || t("manager.uncategorized");
  const testing = isTestingStatus(testView.status);
  const prompt = testView.prompt;
  useLayoutEffect(() => {
    const panel = scrollRef.current?.querySelector<HTMLElement>(".manager-test-panel");
    panel?.scrollIntoView({ block: "nearest" });
  }, [testView.status, prompt?.promptId, detailsOpen]);
  const successElapsed =
    testView.status === "success" && testView.result?.ok ? testView.result.elapsedMs : null;
  const failureDiagnostic =
    testView.status === "failure" && testView.result && !testView.result.ok
      ? testView.result.diagnostic
      : null;
  const stageText = testView.stage ? stageLabel(testView.stage, t) : t("sshTest.preparing");
  const nodeText = testView.node ? nodeLine(testView.node, t) : "";
  const progressText = nodeText ? t("sshTest.progress", stageText, nodeText) : stageText;

  function setHops(next: string[]) {
    resetTestForEdit();
    onDraft({ ...draft, hops: next });
  }

  function moveHop(index: number, delta: number) {
    const target = index + delta;
    if (target < 0 || target >= draft.hops.length) return;
    const next = [...draft.hops];
    const temp = next[index];
    next[index] = next[target];
    next[target] = temp;
    setHops(next);
  }

  /// 关闭当前测试请求并回到空闲（参数变化或关闭时直接清理，不显示旧提示）。
  function resetTestState() {
    const req = testRequestRef.current;
    testRequestRef.current = null;
    testInFlightRef.current = false;
    if (req) {
      req.active = false;
      req.cancelled = true;
      void invoke("close_ssh_test", { requestId: req.id }).catch(() => {});
    }
    promptBusyRef.current = false;
    setPromptBusy(false);
    setAuthAnswers([]);
    setDetailsOpen(false);
    setCopyState("idle");
    updateTestView(initialTestView());
  }

  /// 修改连接参数：中止旧测试并清空结果。
  function resetTestForEdit() {
    const req = testRequestRef.current;
    const view = testViewRef.current;
    if (!req && view.status === "idle" && view.notice === null) return;
    resetTestState();
  }

  function handleTestEnvelope(requestId: string, envelope: Envelope) {
    const req = testRequestRef.current;
    if (!req || req.id !== requestId || !req.active) return;
    if (
      typeof envelope.ver === "number" &&
      envelope.ver !== CONTRACT_VER &&
      !testVerWarnedRef.current
    ) {
      testVerWarnedRef.current = true;
      console.warn(`[squall] 事件信封版本 ${envelope.ver} 与客户端 ${CONTRACT_VER} 不一致`);
    }
    const outcome = applyTestEnvelope(testViewRef.current, requestId, req.prepMs, envelope);
    if (!outcome.changed) return;
    updateTestView(outcome.state);
    if (outcome.promptChanged) {
      promptBusyRef.current = false;
      setPromptBusy(false);
      const nextPrompt = outcome.state.prompt;
      if (nextPrompt && nextPrompt.kind === "auth") {
        setAuthAnswers(new Array(nextPrompt.prompts.length).fill(""));
      } else {
        setAuthAnswers([]);
      }
    }
    if (outcome.state.status === "success" || outcome.state.status === "failure") {
      req.active = false;
      if (testRequestRef.current === req) testRequestRef.current = null;
      testInFlightRef.current = false;
      promptBusyRef.current = false;
      setPromptBusy(false);
      setAuthAnswers([]);
      setDetailsOpen(false);
      setCopyState("idle");
    }
  }

  function startTest() {
    if (testInFlightRef.current || busy) return;
    const clickAt = performance.now();
    const parsedPort = parseTestPort(portText);
    const base = initialTestView();
    updateTestView(base);
    setAuthAnswers([]);
    setDetailsOpen(false);
    setCopyState("idle");
    promptBusyRef.current = false;
    setPromptBusy(false);
    if (!parsedPort.ok) {
      updateTestView({
        ...base,
        status: "failure",
        result: {
          ok: false,
          diagnostic: makeDiagnostic({
            code: 1002,
            kind: "invalid_port",
            stage: "config",
            role: "target",
            host: draft.host || undefined,
          }),
        },
      });
      return;
    }
    const cred = testCredentialFromForm(
      draft.authKind,
      password,
      credentialStatus,
      credentialErrorCode,
    );
    if (!cred.ready) {
      if (cred.reason === "loading") {
        updateTestView({ ...base, notice: t("sshTest.credentialLoading") });
        return;
      }
      updateTestView({
        ...base,
        status: "failure",
        result: {
          ok: false,
          diagnostic: makeDiagnostic({
            code: cred.code,
            kind: "credential_read",
            stage: "config",
            role: "target",
            host: draft.host || undefined,
            port: parsedPort.port,
          }),
        },
      });
      return;
    }
    const requestId = newTestRequestId();
    const prepMs = performance.now() - clickAt;
    const channel = new Channel<Envelope>();
    channel.onmessage = (envelope) => handleTestEnvelope(requestId, envelope);
    const req = { id: requestId, prepMs, active: true, cancelled: false };
    testRequestRef.current = req;
    testInFlightRef.current = true;
    updateTestView({ ...base, status: "running" });
    const testBookmark = buildTestBookmark({
      ...draft,
      keepaliveInterval: keepalive.kind === "valid" ? keepalive.value : undefined,
    }, parsedPort.port);
    void invoke("start_ssh_test", {
      requestId,
      bookmark: testBookmark,
      password: cred.value,
      onEvent: channel,
    })
      .then(() => {
        // 调用返回晚于取消：补做释放
        if (req.cancelled) void invoke("close_ssh_test", { requestId }).catch(() => {});
      })
      .catch(() => {
        // 宿主 reject 只显示安全通用提示，不展示原始错误文本
        if (testRequestRef.current !== req || !req.active || req.cancelled) return;
        req.active = false;
        testRequestRef.current = null;
        testInFlightRef.current = false;
        updateTestView({
          ...testViewRef.current,
          status: "failure",
          prompt: null,
          notice: null,
          result: {
            ok: false,
            diagnostic: makeDiagnostic({
              code: 9001,
              kind: "start_failed",
              stage: "config",
              role: "target",
              host: draft.host || undefined,
              port: parsedPort.port,
            }),
          },
        });
      });
  }

  function stopTest() {
    const req = testRequestRef.current;
    testRequestRef.current = null;
    testInFlightRef.current = false;
    if (req) {
      req.active = false;
      req.cancelled = true;
      void invoke("close_ssh_test", { requestId: req.id }).catch(() => {});
    }
    promptBusyRef.current = false;
    setPromptBusy(false);
    setAuthAnswers([]);
    setDetailsOpen(false);
    setCopyState("idle");
    updateTestView({ ...initialTestView(), status: "stopped" });
  }

  async function respond(current: NonNullable<TestViewState["prompt"]>, accept?: boolean) {
    const req = testRequestRef.current;
    if (!req?.active || req.id !== current.requestId || promptBusyRef.current) return;
    const hostKey = current.kind === "host_key";
    const type = hostKey ? "host_key_prompt" : "auth_prompt";
    if (!promptMatches(testViewRef.current.prompt, req.id, current.promptId, type)) return;
    promptBusyRef.current = true;
    setPromptBusy(true);
    const ids = { requestId: req.id, promptId: current.promptId };
    try {
      if (hostKey) {
        await invoke("confirm_ssh_test_host_key", { ...ids, accept });
      } else {
        await invoke("answer_ssh_test", { ...ids, answers: authAnswers });
      }
      const view = testViewRef.current;
      if (view.prompt === current) {
        setAuthAnswers([]);
        updateTestView({ ...view, prompt: null, notice: null, status: "running" });
      }
    } catch {
      const view = testViewRef.current;
      if (view.prompt === current) updateTestView({ ...view, notice: t("sshTest.answerFailed") });
    } finally {
      if (testRequestRef.current === req && (!testViewRef.current.prompt || testViewRef.current.prompt === current)) {
        promptBusyRef.current = false;
        setPromptBusy(false);
      }
    }
  }


  async function copyTestError() {
    const result = testViewRef.current.result;
    if (!result || result.ok) return;
    const text = diagnosticCopyText(result.diagnostic, t);
    try {
      await navigator.clipboard.writeText(text);
      setCopyState("copied");
    } catch {
      setCopyState("failed");
    }
  }

  async function save() {
    if (busy || testing || testInFlightRef.current) return;
    const port = Math.min(65535, Math.max(1, Number(portText.trim()) || 22));
    // 展示与提交共用解析结果：无效或空白不写入秒数
    const keepaliveResult = parseKeepalive(keepaliveText);
    // 显式组装最终书签：不依赖父组件状态传播时序
    const finalDraft: Bookmark = {
      ...draft,
      port,
      hops: draft.hops.filter((id) => id),
      keepaliveInterval: keepaliveResult.kind === "valid" ? keepaliveResult.value : undefined,
      category: draft.category.trim(),
    };
    await onSave(finalDraft);
  }

  return (
    <div className="manager-form">
      <div className="manager-form-scroll" ref={scrollRef}>

      <Field label={t("manager.field.title")}>
        <input
          value={draft.title}
          onChange={(event) => onDraft({ ...draft, title: event.target.value })}
        />
      </Field>
      <Field label={t("manager.field.host")}>
        <input
          value={draft.host}
          onChange={(event) => {
            resetTestForEdit();
            onDraft({ ...draft, host: event.target.value });
          }}
        />
      </Field>
      <Field label={t("manager.field.port")}>
        <input
          value={portText}
          inputMode="numeric"
          onChange={(event) => {
            resetTestForEdit();
            setPortText(event.target.value);
          }}
        />
      </Field>
      <Field label={t("manager.field.user")}>
        <input
          value={draft.username}
          onChange={(event) => {
            resetTestForEdit();
            onDraft({ ...draft, username: event.target.value });
          }}
        />
      </Field>
      <Field label={t("manager.field.auth")}>
        <select
          value={draft.authKind}
          onChange={(event) => {
            resetTestForEdit();
            onDraft({ ...draft, authKind: event.target.value as Bookmark["authKind"] });
          }}
        >
          {AUTH_OPTIONS.map((option) => (
            <option key={option.key} value={option.key}>
              {t(option.labelKey)}
            </option>
          ))}
        </select>
      </Field>

      {draft.authKind === "password" && (
        <>
          <Field label={t("manager.auth.password")}>
            <input
              type="password"
              value={password}
              onChange={(event) => {
                resetTestForEdit();
                onPassword(event.target.value);
              }}
            />
          </Field>
          {credentialStatus === "loading" && (
            <div className="form-hint manager-field-hint">{t("sshTest.credentialLoading")}</div>
          )}
          {credentialStatus === "error" && (
            <div className="form-hint field-warn manager-field-hint">
              {t("sshTest.credentialReadFailed")}
            </div>
          )}
        </>
      )}
      {draft.authKind === "key" && (
        <>
          <KeyPathField
            key={draft.id}
            value={draft.keyPath ?? ""}
            busy={busy}
            onChange={(keyPath) => {
              resetTestForEdit();
              onDraft({ ...draft, keyPath });
            }}
          />
          <Field label={t("manager.field.passphrase")}>
            <input
              type="password"
              value={password}
              onChange={(event) => {
                resetTestForEdit();
                onPassword(event.target.value);
              }}
            />
          </Field>
          {credentialStatus === "loading" && (
            <div className="form-hint manager-field-hint">{t("sshTest.credentialLoading")}</div>
          )}
          {credentialStatus === "error" && (
            <div className="form-hint field-warn manager-field-hint">
              {t("sshTest.credentialReadFailed")}
            </div>
          )}
        </>
      )}

      <Field label={t("manager.field.category")}>
        <select
          value={categoryValue}
          onChange={(event) => {
            const value = event.target.value;
            if (value === t("manager.field.newCategory")) {
              onNewCategory();
              return;
            }
            onDraft({ ...draft, category: value === t("manager.uncategorized") ? "" : value });
          }}
        >
          <option value={t("manager.uncategorized")}>{t("manager.uncategorized")}</option>
          {categories.map((name) => (
            <option key={name} value={name}>
              {name}
            </option>
          ))}
          <option value={t("manager.field.newCategory")}>{t("manager.field.newCategory")}</option>
        </select>
      </Field>

      <div className="form-collapse">
        <button className="form-collapse-head" onClick={() => setHopsOpen((value) => !value)}>
          <span className={`manager-caret ${hopsOpen ? "open" : ""}`}>▸</span>
          {t("manager.hopsTitle")}
        </button>
        {hopsOpen && (
          <div className="form-collapse-body" ref={hopsBodyRef}>
            <div className="form-hint">{t("manager.hopsHint")}</div>
            {draft.hops.length === 0 && <div className="form-hint">{t("manager.hopsEmpty")}</div>}
            {draft.hops.map((hopId, index) => (
              <div className="hop-row" key={`${hopId}-${index}`}>
                <span className="hop-index">{index + 1}</span>
                <select
                  value={hopId}
                  aria-label={t("manager.hopsPick")}
                  onChange={(event) => {
                    const next = [...draft.hops];
                    next[index] = event.target.value;
                    setHops(next);
                  }}
                >
                  <option value="">{t("manager.hopsPick")}</option>
                  {hopOptions(bookmarks, draft).map((option) => (
                    <option key={option.id} value={option.id}>
                      {option.label}
                    </option>
                  ))}
                </select>
                <button className="row-action" onClick={() => moveHop(index, -1)} aria-label={t("manager.moveUp")}>
                  ↑
                </button>
                <button className="row-action" onClick={() => moveHop(index, 1)} aria-label={t("manager.moveDown")}>
                  ↓
                </button>
                <button
                  className="row-action danger"
                  onClick={() => setHops(draft.hops.filter((_, i) => i !== index))}
                  aria-label={t("manager.remove")}
                >
                  ×
                </button>
              </div>
            ))}
            <button className="text-button" onClick={() => setHops([...draft.hops, ""])}>
              {t("manager.addHop")}
            </button>
          </div>
        )}
      </div>

      <div className="form-collapse">
        <button
          className="form-collapse-head"
          onClick={() => setAdvancedOpen((value) => !value)}
        >
          <span className={`manager-caret ${advancedOpen ? "open" : ""}`}>▸</span>
          {t("manager.advanced")}
        </button>
        {advancedOpen && (
          <div className="form-collapse-body" ref={advancedBodyRef}>
            <Field label={t("manager.keepalive")}>
              <div className="field-keepalive">
                <div className="field-inline">
                  <input
                    value={keepaliveText}
                    inputMode="numeric"
                    aria-invalid={keepalive.kind === "invalid"}
                    onChange={(event) => {
                      resetTestForEdit();
                      setKeepaliveText(event.target.value);
                    }}
                  />
                  {keepalive.kind === "global" && <span className="form-hint">{t("manager.keepaliveGlobal")}</span>}
                  {keepalive.kind === "valid" && <span className="form-hint">{t("manager.seconds")}</span>}
                </div>
                {keepalive.kind === "invalid" && (
                  <div className="form-hint field-warn">{t("manager.keepaliveInvalid")}</div>
                )}
              </div>
            </Field>
          </div>
        )}
      </div>

      {(testView.status !== "idle" || testView.notice) && (
        <div className="manager-test-panel" role="status" aria-live="polite">
          {testView.notice && <div className="form-hint manager-test-notice">{testView.notice}</div>}
          {testing && (
            <div className="manager-test-progress">
              <div className="manager-test-line">{progressText}</div>
              {prompt && prompt.kind === "host_key" && (
                <div className="manager-test-prompt">
                  <div className="manager-test-title">{t("sshTest.hostKey.title")}</div>
                  <div className="manager-test-node">
                    {nodeLine(
                      {
                        role: prompt.node.role,
                        hop_index: prompt.node.hop_index,
                        host: prompt.host,
                        port: prompt.port,
                      },
                      t,
                    )}
                  </div>
                  <div className="form-hint">{hostKeyKnownText(prompt.knownKind, t)}</div>
                  <div className="manager-test-detail-row">
                    <span>{t("sshTest.hostKey.keyType")}</span>
                    <b>{prompt.keyType || "--"}</b>
                  </div>
                  <div className="manager-test-detail-row">
                    <span>{t("sshTest.hostKey.fingerprint")}</span>
                    <b className="manager-test-mono">{prompt.fingerprint}</b>
                  </div>
                  <div className="form-hint">{t("sshTest.hostKey.note")}</div>
                  <div className="manager-test-actions">
                    <button disabled={promptBusy} onClick={() => void respond(prompt, false)}>
                      {t("sshTest.hostKey.reject")}
                    </button>
                    <button
                      className="primary"
                      disabled={promptBusy}
                      onClick={() => void respond(prompt, true)}
                    >
                      {t("sshTest.hostKey.acceptOnce")}
                    </button>
                  </div>
                </div>
              )}
              {prompt && prompt.kind === "auth" && (
                <div className="manager-test-prompt">
                  <div className="manager-test-title">{t("sshTest.auth.title")}</div>
                  <div className="manager-test-node">{nodeLine(prompt.node, t)}</div>
                  {prompt.name && <div className="form-hint">{prompt.name}</div>}
                  {prompt.instruction && <div className="form-hint">{prompt.instruction}</div>}
                  {prompt.prompts.map((item, index) => (
                    <label className="manager-test-answer" key={index}>
                      <span>{item.prompt || t("sshTest.auth.answer", index + 1)}</span>
                      <input
                        type={item.echo ? "text" : "password"}
                        value={authAnswers[index] ?? ""}
                        autoComplete="off"
                        onChange={(event) => {
                          const value = event.target.value;
                          setAuthAnswers((prev) => {
                            const next = [...prev];
                            next[index] = value;
                            return next;
                          });
                        }}
                      />
                    </label>
                  ))}
                  <div className="manager-test-actions">
                    <button disabled={promptBusy} onClick={() => stopTest()}>
                      {t("sshTest.auth.cancel")}
                    </button>
                    <button
                      className="primary"
                      disabled={promptBusy}
                      onClick={() => void respond(prompt)}
                    >
                      {t("sshTest.auth.submit")}
                    </button>
                  </div>
                </div>
              )}
            </div>
          )}
          {successElapsed !== null && (
            <div className="manager-test-result ok">
              <div className="manager-test-title">{t("sshTest.success")}</div>
              <div className="form-hint">
                {t("sshTest.elapsed", formatElapsed(successElapsed, t))}
              </div>
              <div className="manager-test-actions">
                <button className="text-button" disabled={busy || credentialStatus === "loading"} onClick={() => startTest()}>
                  {t("sshTest.retest")}
                </button>
              </div>
            </div>
          )}
          {failureDiagnostic && (
            <div className="manager-test-result failed">
              <div className="manager-test-title">{t("sshTest.failed")}</div>
              <div className="manager-test-reason">{diagnosticSummary(failureDiagnostic, t)}</div>
              <div className="manager-test-node">{nodeLine(failureDiagnostic, t)}</div>
              <div className="form-hint">{diagnosticSuggestion(failureDiagnostic, t)}</div>
              <div className="manager-test-actions">
                <button className="text-button" onClick={() => setDetailsOpen((value) => !value)}>
                  {detailsOpen ? t("sshTest.details.hide") : t("sshTest.details.show")}
                </button>
                <button className="text-button" onClick={() => void copyTestError()}>
                  {t("sshTest.copy")}
                </button>
                <button className="text-button" disabled={busy || credentialStatus === "loading"} onClick={() => startTest()}>
                  {t("sshTest.retest")}
                </button>
              </div>
              {copyState === "copied" && <div className="form-hint">{t("sshTest.copied")}</div>}
              {copyState === "failed" && (
                <div className="form-hint field-warn">{t("sshTest.copyFailed")}</div>
              )}
              {detailsOpen && (
                <div className="manager-test-detail" tabIndex={0}>
                  {diagnosticDetailLines(failureDiagnostic, t).map(([label, value]) => (
                    <div className="manager-test-detail-row" key={label}>
                      <span>{label}</span>
                      <b>{value}</b>
                    </div>
                  ))}
                </div>
              )}
            </div>
          )}
          {testView.status === "stopped" && (
            <div className="manager-test-result stopped">
              <div className="manager-test-title">{t("sshTest.stopped")}</div>
              <div className="manager-test-actions">
                <button className="text-button" disabled={busy || credentialStatus === "loading"} onClick={() => startTest()}>
                  {t("sshTest.retest")}
                </button>
              </div>
            </div>
          )}
        </div>
      )}

      {error && <div className="modal-error">{error}</div>}
      </div>

      <div className="manager-actions">
        <button
          className={`manager-test-btn ${testing ? "danger" : ""}`}
          disabled={!testing && (busy || credentialStatus === "loading")}
          onClick={() => (testing ? stopTest() : startTest())}
        >
          {testing ? t("sshTest.stop") : t("sshTest.action")}
        </button>
        <span className="spacer" />
        <button onClick={onCancel}>{t("common.cancel")}</button>
        <button className="primary" disabled={busy || testing} onClick={() => void save()}>
          {t("common.save")}
        </button>
      </div>
    </div>
  );
}

/// 跳板候选：排除书签自身，显示标题与地址防同名歧义
function hopOptions(bookmarks: Bookmark[], draft: Bookmark): { id: string; label: string }[] {
  return bookmarks
    .filter((bookmark) => bookmark.id !== draft.id)
    .map((bookmark) => ({
      id: bookmark.id,
      label: `${bookmark.title || bookmark.host} · ${bookmark.host}:${bookmark.port || 22}`,
    }));
}

function highlight(text: string, query: string) {
  const keyword = query.trim();
  if (!keyword) return text;
  const index = text.toLowerCase().indexOf(keyword.toLowerCase());
  if (index < 0) return text;
  return (
    <>
      {text.slice(0, index)}
      <mark>{text.slice(index, index + keyword.length)}</mark>
      {text.slice(index + keyword.length)}
    </>
  );
}

function KeyPathField({ value, busy, onChange }: {
  value: string;
  busy: boolean;
  onChange: (path: string) => void;
}) {
  const t = useT();
  const inputId = useId();
  const [picking, setPicking] = useState(false);
  const [failed, setFailed] = useState(false);
  const pending = useRef(false);
  const applyPath = useRef<typeof onChange | null>(null);

  // 始终使用当前草稿，切换书签或认证方式后丢弃旧面板的结果。
  useLayoutEffect(() => {
    applyPath.current = onChange;
    return () => { applyPath.current = null; };
  }, [onChange]);

  async function pickKeyFile() {
    if (busy || pending.current) return;
    pending.current = true;
    setPicking(true);
    setFailed(false);
    try {
      const path = await openDialog({
        title: t("manager.pickKeyFile"),
        directory: false,
        multiple: false,
      });
      if (typeof path === "string" && path) applyPath.current?.(path);
    } catch {
      setFailed(true);
    } finally {
      pending.current = false;
      setPicking(false);
    }
  }

  return (
    <div className="manager-field manager-key-path">
      <label htmlFor={inputId}>{t("manager.field.keyPath")}</label>
      <input
        id={inputId}
        value={value}
        placeholder="C:\\Users\\you\\.ssh\\id_ed25519"
        onChange={(event) => onChange(event.target.value)}
      />
      <button
        type="button"
        title={t("manager.pickKeyFile")}
        aria-label={t("manager.pickKeyFile")}
        disabled={busy || picking}
        onClick={() => void pickKeyFile()}
      >
        <FolderIcon />
      </button>
      {failed && <div className="modal-error" role="alert">{t("manager.pickKeyFailed")}</div>}
    </div>
  );
}

function Field({ label, children }: { label: string; children: React.ReactNode }) {
  return (
    <label className="manager-field">
      <span>{label}</span>
      {children}
    </label>
  );
}

function Modal({
  title,
  width,
  onDismiss,
  children,
}: {
  title: string;
  width: number;
  onDismiss: () => void;
  children: React.ReactNode;
}) {
  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (event.key === "Escape") onDismiss();
    }
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onDismiss]);

  return (
    <div className="modal-backdrop" onClick={onDismiss}>
      <div
        className="modal dialog"
        style={{ width }}
        onClick={(event) => event.stopPropagation()}
      >
        <h2>{title}</h2>
        {children}
      </div>
    </div>
  );
}

function FolderIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path
        d="M1.5 3.5h4.2l1.2 1.6h7.6v7.4h-13z"
        stroke="currentColor"
        strokeWidth="1.2"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function HostIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <rect x="2" y="2.5" width="12" height="8" rx="1" stroke="currentColor" strokeWidth="1.2" />
      <path d="M5.5 13.5h5M8 10.5v3" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" />
    </svg>
  );
}
