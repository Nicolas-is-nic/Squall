import { useState } from "react";
import { useT } from "./L10n";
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
  const t = useT();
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
              value={quickText}
              onChange={(event) => setQuickText(event.target.value)}
              onKeyDown={(event) => {
                if (event.key === "Enter") submitQuickConnect();
              }}
              placeholder={t("home.placeholder")}
            />
          </div>

          {items.length === 0 ? (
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

/// 快速连接解析（对齐 macOS QuickConnectParser：user@host:port / ssh:// 前缀 / 尾部路径剥离 / IPv6 按原样）
function parseQuickConnect(raw: string): QuickTarget | null {
  let text = raw.trim();
  if (!text) return null;
  // ssh:// 前缀剥离（大小写不敏感）
  if (text.toLowerCase().startsWith("ssh://")) {
    text = text.slice(6);
  }
  // 尾部路径剥离（ssh://host/path）
  const slash = text.indexOf("/");
  if (slash >= 0) {
    text = text.slice(0, slash);
  }
  if (!text) return null;
  const at = text.lastIndexOf("@");
  const username = at >= 0 ? text.slice(0, at).trim() : "";
  const hostPort = at >= 0 ? text.slice(at + 1).trim() : text;
  if (!hostPort) return null;
  // IPv6 字面量（括号包裹）按原样处理；其余最后一个冒号后是有效端口才拆分
  let host = hostPort;
  let port = 22;
  if (!hostPort.startsWith("[")) {
    const colon = hostPort.lastIndexOf(":");
    if (colon >= 0) {
      const maybePort = hostPort.slice(colon + 1);
      // 严格纯数字校验（对齐 Swift UInt16 语义：拒绝空白、科学计数、十六进制、空串）
      if (!/^\d{1,5}$/.test(maybePort)) return null;
      const parsed = Number(maybePort);
      if (parsed < 1 || parsed > 65535) return null;
      port = parsed;
      host = hostPort.slice(0, colon);
    }
  }
  if (!host) return null;
  return { host, port, username };
}
