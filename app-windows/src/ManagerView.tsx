import { useEffect, useMemo, useRef, useState } from "react";
import type { Bookmark, SshConfigEntry } from "./types";

type Props = {
  bookmarks: Bookmark[];
  folders: string[];
  draft: Bookmark;
  password: string;
  error: string;
  onDraft: (bookmark: Bookmark) => void;
  onPassword: (password: string) => void;
  onSave: (bookmark: Bookmark) => Promise<boolean>;
  onDelete: (id: string) => void;
  onEdit: (bookmark: Bookmark) => void;
  onConnect: (bookmark: Bookmark) => void;
  onAddFolder: (name: string) => Promise<void>;
  onRemoveFolder: (name: string) => Promise<void>;
  onDeleteFolder: (name: string) => Promise<void>;
  onNewHost: (category?: string) => void;
  onExport: () => void;
  onImport: () => void;
  /// App 级模态（导出/导入对话框）挂起时 Esc 只关对话框，不冒泡关管理器
  escSuspended?: boolean;
  onClose: () => void;
  sshConfigEntries: SshConfigEntry[];
  onConnectSshConfig: (entry: SshConfigEntry) => void;
  /// 从「新建主机」入口打开时直接进表单
  startInNewMode?: boolean;
};

type Selection =
  | { kind: "host"; id: string }
  | { kind: "folder"; name: string }
  | null;

type DeleteRequest =
  | { kind: "host"; bookmark: Bookmark }
  | { kind: "folder"; name: string; count: number };

type MenuState = { x: number; y: number; folder: string } | null;

const AUTH_OPTIONS: { key: Bookmark["authKind"]; label: string }[] = [
  { key: "password", label: "密码" },
  { key: "key", label: "私钥" },
  { key: "agent", label: "Agent" },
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
  sshConfigEntries,
  onConnectSshConfig,
  onExport,
  onImport,
  onClose,
  startInNewMode = false,
  escSuspended = false,
}: Props) {
  const [search, setSearch] = useState("");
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
      if (deleteRequest || newFolderOpen || newCategoryOpen) return;
      onClose();
    }
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [menu, deleteRequest, newFolderOpen, newCategoryOpen, escSuspended, onClose]);
  const allCategories = useMemo(() => {
    const names = new Set<string>(folders);
    for (const bookmark of bookmarks) {
      if (bookmark.category) names.add(bookmark.category);
    }
    return [...names].sort((a, b) => a.localeCompare(b));
  }, [bookmarks, folders]);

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

  const isEmpty =
    bookmarks.length === 0 && folders.length === 0 && sshConfigEntries.length === 0;
  const noMatch =
    !isEmpty && groups.folderNames.length === 0 && groups.ungrouped.length === 0 && sshConfigEntries.length === 0;

  function openNewHost(category?: string) {
    onNewHost(category);
    setFormSeq((value) => value + 1);
    setFormOpen(true);
    setSelected(category ? { kind: "folder", name: category } : null);
  }

  function openEdit(bookmark: Bookmark) {
    onEdit(bookmark);
    setFormSeq((value) => value + 1);
    setFormOpen(true);
    setSelected({ kind: "host", id: bookmark.id });
  }

  function closeForm() {
    setFormOpen(false);
    setSelected(null);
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
    toggleFolder(name);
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

  async function confirmDelete() {
    if (!deleteRequest) return;
    if (deleteRequest.kind === "host") {
      onDelete(deleteRequest.bookmark.id);
      if (draft.id === deleteRequest.bookmark.id) closeForm();
    } else if (deleteRequest.count > 0) {
      await onDeleteFolder(deleteRequest.name);
    } else {
      await onRemoveFolder(deleteRequest.name);
    }
    setDeleteRequest(null);
  }

  async function confirmNewCategory() {
    const name = newCategoryName.trim();
    if (!name) return;
    await onAddFolder(name);
    onDraft({ ...draft, category: name });
    setNewCategoryOpen(false);
    setNewCategoryName("");
  }

  return (
    <div className="manager-overlay">
      <div className="manager-panel">
        <div className="manager-toolbar">
          <button className="manager-tool" onClick={() => openNewHost()}>
            + 主机
          </button>
          <button
            className="manager-tool"
            onClick={() => {
              setNewFolderName("");
              setNewFolderOpen(true);
            }}
          >
            + 文件夹
          </button>
          <button className="manager-tool" onClick={onExport}>
            导出
          </button>
          <button className="manager-tool" onClick={onImport}>
            导入
          </button>
          <input
            className="manager-search"
            value={search}
            onChange={(event) => setSearch(event.target.value)}
            placeholder="搜索主机"
          />
        </div>

        <div className={`manager-body ${formOpen ? "editing" : ""}`}>
          <div className="manager-tree">
            {isEmpty ? (
              <div className="manager-empty">
                <FolderIcon />
                <span>暂无主机，点击「+ 主机」新建</span>
              </div>
            ) : noMatch ? (
              <div className="manager-empty">
                <FolderIcon />
                <span>没有匹配的主机</span>
              </div>
            ) : (
              <>
                {sshConfigEntries.length > 0 && (
                  <div className="manager-group">
                    <div className="manager-config-head">SSH CONFIG</div>
                    {sshConfigEntries.map((entry) => (
                      <div
                        key={entry.alias}
                        className="manager-host manager-config-host"
                        title={
                          entry.proxy_jump
                            ? `经由 ${entry.proxy_jump} 跳板`
                            : `${entry.host_name || entry.alias}:${entry.port || 22}`
                        }
                        onClick={() => onConnectSshConfig(entry)}
                      >
                        <span className="manager-host-caret" />
                        <HostIcon />
                        <span className="manager-host-name">{entry.alias}</span>
                        <span className="manager-host-user">
                          {entry.user || ""}${entry.proxy_jump ? " · 跳板" : ""}
                        </span>
                      </div>
                    ))}
                  </div>
                )}
                {groups.folderNames.map((name) => {
                  const items = groups.map.get(name) ?? [];
                  // 删除按未过滤集合计数：搜索态命中数不等于文件夹实际条目数
                  const total = bookmarks.filter((item) => item.category === name).length;
                  const isCollapsed = collapsed.has(name);
                  const isSelected = selected?.kind === "folder" && selected.name === name;
                  return (
                    <div className="manager-group" key={name}>
                      <div
                        className={`manager-folder ${isSelected ? "selected" : ""}`}
                        onClick={() => selectFolder(name)}
                        onContextMenu={(event) => {
                          event.preventDefault();
                          setMenu({ x: event.clientX, y: event.clientY, folder: name });
                        }}
                      >
                        <span className={`manager-caret ${isCollapsed ? "" : "open"}`}>▸</span>
                        <FolderIcon />
                        <span className="manager-folder-name">{highlight(name, search)}</span>
                        <span className="manager-folder-count">{items.length}</span>
                        <button
                          className="row-action danger"
                          onClick={(event) => {
                            event.stopPropagation();
                            setDeleteRequest({ kind: "folder", name, count: total });
                          }}
                          aria-label={`删除文件夹 ${name}`}
                        >
                          ×
                        </button>
                      </div>
                      {!isCollapsed &&
                        [...items]
                          .sort(hostOrder)
                          .map((bookmark) => (
                            <div
                              key={bookmark.id}
                              className={`manager-host ${
                                selected?.kind === "host" && selected.id === bookmark.id
                                  ? "selected"
                                  : ""
                              }`}
                              onClick={() => {
                                setSelected({ kind: "host", id: bookmark.id });
                                setFormOpen(false);
                              }}
                              onDoubleClick={() => onConnect(bookmark)}
                            >
                              <span className="manager-host-caret" />
                              <HostIcon />
                              <span className="manager-host-name">
                                {highlight(bookmark.title, search)}
                              </span>
                              <span className="row-actions">
                                <button
                                  className="row-action"
                                  onClick={(event) => {
                                    event.stopPropagation();
                                    openEdit(bookmark);
                                  }}
                                >
                                  编辑
                                </button>
                                <button
                                  className="row-action danger"
                                  onClick={(event) => {
                                    event.stopPropagation();
                                    setDeleteRequest({ kind: "host", bookmark });
                                  }}
                                  aria-label={`删除 ${bookmark.title}`}
                                >
                                  ×
                                </button>
                              </span>
                              <span className="manager-host-user">{bookmark.username}</span>
                            </div>
                          ))}
                    </div>
                  );
                })}
                {groups.ungrouped.map((bookmark) => (
                  <div
                    key={bookmark.id}
                    className={`manager-host ${
                      selected?.kind === "host" && selected.id === bookmark.id ? "selected" : ""
                    }`}
                    onClick={() => {
                      setSelected({ kind: "host", id: bookmark.id });
                      setFormOpen(false);
                    }}
                    onDoubleClick={() => onConnect(bookmark)}
                  >
                    <span className="manager-host-caret" />
                    <HostIcon />
                    <span className="manager-host-name">{highlight(bookmark.title, search)}</span>
                    <span className="row-actions">
                      <button
                        className="row-action"
                        onClick={(event) => {
                          event.stopPropagation();
                          openEdit(bookmark);
                        }}
                      >
                        编辑
                      </button>
                      <button
                        className="row-action danger"
                        onClick={(event) => {
                          event.stopPropagation();
                          setDeleteRequest({ kind: "host", bookmark });
                        }}
                        aria-label={`删除 ${bookmark.title}`}
                      >
                        ×
                      </button>
                    </span>
                    <span className="manager-host-user">{bookmark.username}</span>
                  </div>
                ))}
              </>
            )}
          </div>

          {formOpen && (
            <ManagerForm
              key={formSeq}
              draft={draft}
              password={password}
              categories={allCategories}
              error={error}
              onDraft={onDraft}
              onPassword={onPassword}
              bookmarks={bookmarks}
              onCancel={closeForm}
              onNewCategory={() => {
                setNewCategoryName("");
                setNewCategoryOpen(true);
              }}
              onSave={async (bookmark) => {
                const ok = await onSave(bookmark);
                if (ok) closeForm();
              }}
            />
          )}
        </div>

        <div className="manager-foot">
          {!isEmpty && <span>双击连接</span>}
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
              新建连接
            </button>
          </div>
        </>
      )}

      {newFolderOpen && (
        <Modal title="新建文件夹" onDismiss={() => setNewFolderOpen(false)} width={320}>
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
            <button onClick={() => setNewFolderOpen(false)}>取消</button>
            <button className="primary" onClick={() => void confirmNewFolder()}>
              保存
            </button>
          </div>
        </Modal>
      )}

      {newCategoryOpen && (
        <Modal title="新建分类" onDismiss={() => setNewCategoryOpen(false)} width={280}>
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
            <button onClick={() => setNewCategoryOpen(false)}>取消</button>
            <button className="primary" onClick={() => void confirmNewCategory()}>
              保存
            </button>
          </div>
        </Modal>
      )}

      {deleteRequest && (
        <Modal
          title={deleteRequest.kind === "host" ? "删除主机" : "删除文件夹"}
          onDismiss={() => setDeleteRequest(null)}
          width={380}
        >
          <p className="dialog-text">
            {deleteRequest.kind === "host"
              ? `确定删除「${deleteRequest.bookmark.title}」及其保存的密码？`
              : deleteRequest.count > 0
                ? `文件夹「${deleteRequest.name}」内有 ${deleteRequest.count} 个主机，将一并删除。`
                : `确定删除空文件夹「${deleteRequest.name}」？`}
          </p>
          <div className="dialog-actions">
            <button onClick={() => setDeleteRequest(null)}>取消</button>
            <button className="primary danger" onClick={() => void confirmDelete()}>
              删除
            </button>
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
  onDraft: (bookmark: Bookmark) => void;
  onPassword: (password: string) => void;
  onCancel: () => void;
  onSave: (bookmark: Bookmark) => Promise<void>;
  onNewCategory: () => void;
}) {
  const [hopsOpen, setHopsOpen] = useState(false);
  const [advancedOpen, setAdvancedOpen] = useState(false);
  const [portText, setPortText] = useState(String(draft.port || 22));
  const [keepaliveText, setKeepaliveText] = useState(
    draft.keepaliveInterval ? String(draft.keepaliveInterval) : "",
  );
  const draftIdRef = useRef(draft.id);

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

  const categoryValue = draft.category || "未分组";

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
    const port = Math.min(65535, Math.max(1, Number(portText.trim()) || 22));
    const keepalive = Number(keepaliveText.trim());
    // 显式组装最终书签：不依赖父组件状态传播时序
    const finalDraft: Bookmark = {
      ...draft,
      port,
      hops: draft.hops.filter((id) => id),
      keepaliveInterval: keepalive > 0 ? keepalive : undefined,
      category: draft.category.trim(),
    };
    await onSave(finalDraft);
  }

  return (
    <div className="manager-form">
      <div className="manager-form-scroll">

      <Field label="标题">
        <input
          value={draft.title}
          onChange={(event) => onDraft({ ...draft, title: event.target.value })}
        />
      </Field>
      <Field label="主机">
        <input
          value={draft.host}
          onChange={(event) => onDraft({ ...draft, host: event.target.value })}
        />
      </Field>
      <Field label="端口">
        <input
          value={portText}
          inputMode="numeric"
          onChange={(event) => setPortText(event.target.value)}
        />
      </Field>
      <Field label="用户">
        <input
          value={draft.username}
          onChange={(event) => onDraft({ ...draft, username: event.target.value })}
        />
      </Field>
      <Field label="认证方式">
        <select
          value={draft.authKind}
          onChange={(event) =>
            onDraft({ ...draft, authKind: event.target.value as Bookmark["authKind"] })
          }
        >
          {AUTH_OPTIONS.map((option) => (
            <option key={option.key} value={option.key}>
              {option.label}
            </option>
          ))}
        </select>
      </Field>

      {draft.authKind === "password" && (
        <Field label="密码">
          <input
            type="password"
            value={password}
            onChange={(event) => onPassword(event.target.value)}
          />
        </Field>
      )}
      {draft.authKind === "key" && (
        <>
          <Field label="私钥路径">
            <input
              value={draft.keyPath ?? ""}
              placeholder="C:\\Users\\you\\.ssh\\id_ed25519"
              onChange={(event) => onDraft({ ...draft, keyPath: event.target.value })}
            />
          </Field>
          <Field label="口令">
            <input
              type="password"
              value={password}
              onChange={(event) => onPassword(event.target.value)}
            />
          </Field>
        </>
      )}

      <Field label="分类">
        <select
          value={categoryValue}
          onChange={(event) => {
            const value = event.target.value;
            if (value === "新建分类…") {
              onNewCategory();
              return;
            }
            onDraft({ ...draft, category: value === "未分组" ? "" : value });
          }}
        >
          <option value="未分组">未分组</option>
          {categories.map((name) => (
            <option key={name} value={name}>
              {name}
            </option>
          ))}
          <option value="新建分类…">新建分类…</option>
        </select>
      </Field>

      <div className="form-collapse">
        <button className="form-collapse-head" onClick={() => setHopsOpen((value) => !value)}>
          <span className={`manager-caret ${hopsOpen ? "open" : ""}`}>▸</span>
          跳板链
        </button>
        {hopsOpen && (
          <div className="form-collapse-body">
            <div className="form-hint">按顺序经跳板机连接目标主机，可引用已保存的主机</div>
            {draft.hops.length === 0 && <div className="form-hint">尚未添加跳板</div>}
            {draft.hops.map((hopId, index) => (
              <div className="hop-row" key={`${hopId}-${index}`}>
                <span className="hop-index">{index + 1}</span>
                <select
                  value={hopId}
                  onChange={(event) => {
                    const next = [...draft.hops];
                    next[index] = event.target.value;
                    setHops(next);
                  }}
                >
                  <option value="">选择跳板…</option>
                  {hopOptions(bookmarks, draft).map((option) => (
                    <option key={option.id} value={option.id}>
                      {option.label}
                    </option>
                  ))}
                </select>
                <button className="row-action" onClick={() => moveHop(index, -1)} aria-label="上移">
                  ↑
                </button>
                <button className="row-action" onClick={() => moveHop(index, 1)} aria-label="下移">
                  ↓
                </button>
                <button
                  className="row-action danger"
                  onClick={() => setHops(draft.hops.filter((_, i) => i !== index))}
                  aria-label="移除"
                >
                  ×
                </button>
              </div>
            ))}
            <button className="text-button" onClick={() => setHops([...draft.hops, ""])}>
              + 添加跳板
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
          高级
        </button>
        {advancedOpen && (
          <div className="form-collapse-body">
            <Field label="保活间隔">
              <div className="field-inline">
                <input
                  value={keepaliveText}
                  placeholder="跟随全局"
                  inputMode="numeric"
                  onChange={(event) => setKeepaliveText(event.target.value)}
                />
                <span className="form-hint">秒</span>
              </div>
            </Field>
          </div>
        )}
      </div>


      {error && <div className="modal-error">{error}</div>}
      </div>

      <div className="manager-actions">
        <span className="spacer" />
        <button onClick={onCancel}>取消</button>
        <button className="primary" onClick={() => void save()}>
          保存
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
