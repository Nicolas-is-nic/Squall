import { open as openDialog } from "@tauri-apps/plugin-dialog";
import { useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from "react";
import { useT } from "./L10n";
import type { Bookmark } from "./types";

type Props = {
  bookmarks: Bookmark[];
  folders: string[];
  draft: Bookmark;
  password: string;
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

  function setHops(next: string[]) {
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

  async function save() {
    if (busy) return;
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
          onChange={(event) => onDraft({ ...draft, host: event.target.value })}
        />
      </Field>
      <Field label={t("manager.field.port")}>
        <input
          value={portText}
          inputMode="numeric"
          onChange={(event) => setPortText(event.target.value)}
        />
      </Field>
      <Field label={t("manager.field.user")}>
        <input
          value={draft.username}
          onChange={(event) => onDraft({ ...draft, username: event.target.value })}
        />
      </Field>
      <Field label={t("manager.field.auth")}>
        <select
          value={draft.authKind}
          onChange={(event) =>
            onDraft({ ...draft, authKind: event.target.value as Bookmark["authKind"] })
          }
        >
          {AUTH_OPTIONS.map((option) => (
            <option key={option.key} value={option.key}>
              {t(option.labelKey)}
            </option>
          ))}
        </select>
      </Field>

      {draft.authKind === "password" && (
        <Field label={t("manager.auth.password")}>
          <input
            type="password"
            value={password}
            onChange={(event) => onPassword(event.target.value)}
          />
        </Field>
      )}
      {draft.authKind === "key" && (
        <>
          <KeyPathField
            key={draft.id}
            value={draft.keyPath ?? ""}
            busy={busy}
            onChange={(keyPath) => onDraft({ ...draft, keyPath })}
          />
          <Field label={t("manager.field.passphrase")}>
            <input
              type="password"
              value={password}
              onChange={(event) => onPassword(event.target.value)}
            />
          </Field>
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
                    onChange={(event) => setKeepaliveText(event.target.value)}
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


      {error && <div className="modal-error">{error}</div>}
      </div>

      <div className="manager-actions">
        <span className="spacer" />
        <button onClick={onCancel}>{t("common.cancel")}</button>
        <button className="primary" disabled={busy} onClick={() => void save()}>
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
