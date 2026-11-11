import { useState } from "react";
import type { Bookmark } from "./types";

type QuickTarget = { host: string; port: number; username: string };

type Props = {
  bookmarks: Bookmark[];
  onConnect: (bookmark: Bookmark) => void;
  onLocal: () => void;
  onOpenManager: () => void;
  onNewHost: () => void;
  onQuickConnect: (target: QuickTarget) => void;
};

export default function HomeView({ bookmarks, onConnect, onLocal, onOpenManager, onNewHost, onQuickConnect }: Props) {
  const [showAll, setShowAll] = useState(true);
  const [quickText, setQuickText] = useState("");
  const items = showAll ? bookmarks : bookmarks.slice(0, 5);

  function submitQuickConnect() {
    const parsed = parseQuickConnect(quickText);
    if (!parsed) return;
    onQuickConnect(parsed);
    setQuickText("");
  }

  return (
    <div className="home-page">
      <div className="home-inner">
        <div className="home-head">
          <h1>快速连接</h1>
          <p>选择主机立即建立连接</p>
        </div>

        <div className="qc-panel">
          <div className="qc-toolbar">
            <span className="qc-cap">{showAll ? "ALL HOSTS" : "RECENT"}</span>
            <span className="qc-count">{items.length}</span>
            <span className="spacer" />
            <button className="hint-btn" onClick={() => setShowAll((value) => !value)}>
              {showAll ? "RECENT" : "ALL HOSTS"}
            </button>
            <button className="hint-btn" onClick={onLocal}>
              本地终端
            </button>
            <button className="hint-btn" onClick={onNewHost}>
              新建主机
            </button>
          </div>

          <div className="qc-quick">
            <span className="qc-arrow">›</span>
            <input
              value={quickText}
              onChange={(event) => setQuickText(event.target.value)}
              onKeyDown={(event) => {
                if (event.key === "Enter") submitQuickConnect();
              }}
              placeholder="user@host 快速连接"
            />
          </div>

          {items.length === 0 ? (
            <div className="qc-empty">
              <div className="qc-empty-title">暂无主机</div>
              <div className="qc-empty-sub">添加主机后可在此快速连接</div>
              <div className="qc-empty-actions">
                <button className="primary" onClick={onOpenManager}>
                  打开连接管理器
                </button>
                <button onClick={onNewHost}>新建主机</button>
              </div>
            </div>
          ) : (
            <div className="qc-list">
              {items.map((bookmark) => (
                <div
                  className="qc-row"
                  key={bookmark.id}
                  onClick={() => onConnect(bookmark)}
                  role="button"
                >
                  <span className="qc-dot" />
                  <span className="qc-name">{bookmark.title}</span>
                  <span className="qc-addr">
                    {bookmark.host}
                    {bookmark.port && bookmark.port !== 22 ? `:${bookmark.port}` : ""}
                  </span>
                  <span className="spacer" />
                  <span className="qc-user">{bookmark.username}</span>
                </div>
              ))}
            </div>
          )}
        </div>
      </div>
    </div>
  );
}

function parseQuickConnect(raw: string): QuickTarget | null {
  const text = raw.trim();
  if (!text) return null;
  const at = text.lastIndexOf("@");
  const username = at >= 0 ? text.slice(0, at).trim() : "";
  const rest = at >= 0 ? text.slice(at + 1).trim() : text;
  if (!rest) return null;
  const colon = rest.lastIndexOf(":");
  const host = colon > 0 ? rest.slice(0, colon) : rest;
  const port = colon > 0 ? Number(rest.slice(colon + 1)) || 22 : 22;
  if (!host) return null;
  return { host, port, username };
}
