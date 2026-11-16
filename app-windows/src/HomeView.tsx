import { useState } from "react";
import { useT } from "./L10n";
import type { Bookmark } from "./types";

type Props = {
  bookmarks: Bookmark[];
  onConnect: (bookmark: Bookmark) => void;
  onLocal: () => void;
  onOpenManager: () => void;
  onNewHost: () => void;
};

/// RECENT 排序（对齐 macOS BookmarkStore.recentSorted）：
/// lastConnectedAt 倒序，从未连接过的排最后（同时间保持既有创建序，稳定排序），取前 5
export function recentSorted(list: Bookmark[], limit = 5): Bookmark[] {
  return [...list]
    .sort((a, b) => (b.lastConnectedAt ?? Number.NEGATIVE_INFINITY) - (a.lastConnectedAt ?? Number.NEGATIVE_INFINITY))
    .slice(0, limit);
}

/// 主页（1.3.0：输入框由快速连接改为纯搜索过滤；RECENT 按真实连接时间）
export default function HomeView({ bookmarks, onConnect, onLocal, onOpenManager, onNewHost }: Props) {
  const t = useT();
  const [showAll, setShowAll] = useState(true);
  const [filterText, setFilterText] = useState("");

  // 先取当前模式结果集，再在其上过滤（RECENT 模式下过滤的是最近 5 条）
  const base = showAll ? bookmarks : recentSorted(bookmarks);
  const keyword = filterText.trim().toLowerCase();
  const items = keyword
    ? base.filter(
        (item) =>
          item.title.toLowerCase().includes(keyword) ||
          item.host.toLowerCase().includes(keyword) ||
          item.username.toLowerCase().includes(keyword),
      )
    : base;
  // 有书签但过滤无命中：显示「无匹配主机」（区别于无书签空态）
  const noMatch = bookmarks.length > 0 && items.length === 0;

  return (
    <div className="home-page">
      <div className="home-inner">
        <div className="home-head">
          <h1>{t("home.quickConnect")}</h1>
          <p>{t("home.quickConnectHint")}</p>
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
              {t("home.localTerminal")}
            </button>
            <button className="hint-btn" onClick={onNewHost}>
              {t("home.newHost")}
            </button>
          </div>

          <div className="qc-quick">
            <span className="qc-arrow">›</span>
            <input
              value={filterText}
              onChange={(event) => setFilterText(event.target.value)}
              placeholder={t("home.search.ph")}
              aria-label={t("home.search.ph")}
            />
            {filterText !== "" && (
              <button
                className="qc-clear"
                aria-label={t("home.clearSearch")}
                onClick={() => setFilterText("")}
              >
                ×
              </button>
            )}
          </div>

          {noMatch ? (
            <div className="qc-empty qc-nomatch">{t("home.noMatch")}</div>
          ) : items.length === 0 ? (
            <div className="qc-empty">
              <div className="qc-empty-title">{t("home.noHosts")}</div>
              <div className="qc-empty-sub">{t("home.noHostsHint")}</div>
              <div className="qc-empty-actions">
                <button className="primary" onClick={onOpenManager}>
                  {t("home.openManager")}
                </button>
                <button onClick={onNewHost}>{t("home.newHost")}</button>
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
                    {bookmark.port ? `:${bookmark.port}` : ""}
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
