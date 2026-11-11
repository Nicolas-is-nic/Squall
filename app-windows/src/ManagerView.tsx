import { useMemo, useState } from "react";
import type { Bookmark } from "./types";

type Props = {
  bookmarks: Bookmark[];
  draft: Bookmark;
  password: string;
  error: string;
  onDraft: (bookmark: Bookmark) => void;
  onPassword: (password: string) => void;
  onSave: () => Promise<boolean>;
  onDelete: (id: string) => void;
  onConnect: (bookmark: Bookmark) => void;
  onClose: () => void;
  onCancel: () => void;
  onNewHost: () => void;
};

export default function ManagerView({
  bookmarks,
  draft,
  password,
  error,
  onDraft,
  onPassword,
  onSave,
  onDelete,
  onConnect,
  onClose,
  onCancel,
  onNewHost,
}: Props) {
  const [search, setSearch] = useState("");
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({});
  const [editing, setEditing] = useState(false);

  const groups = useMemo(() => {
    const keyword = search.trim().toLowerCase();
    const map = new Map<string, Bookmark[]>();
    for (const bookmark of bookmarks) {
      if (keyword) {
        const text = `${bookmark.title} ${bookmark.host} ${bookmark.username}`.toLowerCase();
        if (!text.includes(keyword)) continue;
      }
      const category = bookmark.category || "未分组";
      const list = map.get(category) ?? [];
      list.push(bookmark);
      map.set(category, list);
    }
    return [...map.entries()].sort((a, b) => a[0].localeCompare(b[0]));
  }, [bookmarks, search]);

  return (
    <div className="manager-overlay">
      <div className="manager-panel">
        <div className="manager-toolbar">
          <button
            className="manager-tool"
            onClick={() => {
              onNewHost();
              setEditing(true);
            }}
          >
            + 主机
          </button>
          <button className="manager-tool" disabled title="暂未实现">
            + 文件夹
          </button>
          <button className="manager-tool" disabled title="暂未实现">
            导出
          </button>
          <button className="manager-tool" disabled title="暂未实现">
            导入
          </button>
          <input
            className="manager-search"
            value={search}
            onChange={(event) => setSearch(event.target.value)}
            placeholder="搜索主机"
          />
        </div>

        <div className={`manager-body ${editing ? "editing" : ""}`}>
          <div className="manager-tree">
            {groups.length === 0 && <div className="manager-empty">暂无主机</div>}
            {groups.map(([category, items]) => {
              const isCollapsed = collapsed[category] ?? false;
              return (
                <div className="manager-group" key={category}>
                  <div
                    className="manager-folder"
                    onClick={() =>
                      setCollapsed((prev) => ({ ...prev, [category]: !isCollapsed }))
                    }
                  >
                    <span className="manager-caret">{isCollapsed ? "›" : "⌄"}</span>
                    <FolderIcon />
                    <span className="manager-folder-name">{category}</span>
                    <span className="manager-folder-count">{items.length}</span>
                  </div>
                  {!isCollapsed &&
                    items.map((bookmark) => (
                      <div
                        key={bookmark.id}
                        className={`manager-host ${draft.id === bookmark.id ? "selected" : ""}`}
                        onClick={() => {
                          onDraft({ ...bookmark, tags: [...bookmark.tags] });
                          setEditing(true);
                        }}
                        onDoubleClick={() => onConnect(bookmark)}
                      >
                        <HostIcon />
                        <span className="manager-host-name">{bookmark.title}</span>
                        <span className="manager-host-user">{bookmark.username}</span>
                      </div>
                    ))}
                </div>
              );
            })}
          </div>

          {editing && (
            <div className="manager-form">
              <div className="manager-form-title">{draft.id ? "编辑主机" : "新建主机"}</div>
              <label>
                标题
                <input
                  value={draft.title}
                  onChange={(event) => onDraft({ ...draft, title: event.target.value })}
                />
              </label>
              <label>
                主机
                <input
                  value={draft.host}
                  onChange={(event) => onDraft({ ...draft, host: event.target.value })}
                />
              </label>
              <div className="manager-row2">
                <label>
                  端口
                  <input
                    value={draft.port}
                    inputMode="numeric"
                    onChange={(event) =>
                      onDraft({ ...draft, port: Number(event.target.value) || 0 })
                    }
                  />
                </label>
                <label>
                  用户
                  <input
                    value={draft.username}
                    onChange={(event) => onDraft({ ...draft, username: event.target.value })}
                  />
                </label>
              </div>
              <label>
                分类
                <input
                  value={draft.category}
                  onChange={(event) => onDraft({ ...draft, category: event.target.value })}
                />
              </label>
              <div className="manager-section">
                <div className="manager-section-title">跳板链</div>
                <div className="manager-section-hint">暂未实现，当前直连目标机。</div>
              </div>
              {error && <div className="modal-error">{error}</div>}
              <div className="manager-actions">
                {draft.id && (
                  <button className="danger" onClick={() => onDelete(draft.id)}>
                    删除
                  </button>
                )}
                <span className="spacer" />
                <button onClick={onClose}>取消</button>
                <button className="primary" onClick={onSave}>
                  保存
                </button>
              </div>
            </div>
          )}
        </div>

        <div className="manager-foot">双击连接</div>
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
