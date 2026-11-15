import { useEffect, useState } from "react";
import { useT } from "./L10n";

/// 快速命令条目（localStorage 持久化）
export type QuickCommand = {
  id: string;
  name: string;
  command: string;
};

const STORAGE_KEY = "quickCommands";

export function loadQuickCommands(): QuickCommand[] {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    return raw ? (JSON.parse(raw) as QuickCommand[]) : [];
  } catch {
    return [];
  }
}

export function saveQuickCommands(commands: QuickCommand[]) {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(commands));
  } catch {
    // 忽略存储失败
  }
}

type Props = {
  broadcast: boolean;
  onSend: (command: string) => void;
  onClose: () => void;
};

/// 快速命令面板（对齐 macOS QuickCommandPanel）：搜索 + 增删 + 发送（可广播到全部会话）
export default function QuickCommandPanel({ broadcast, onSend, onClose }: Props) {
  const [commands, setCommands] = useState<QuickCommand[]>([]);
  const t = useT();
  const [search, setSearch] = useState("");
  const [newName, setNewName] = useState("");
  const [newCommand, setNewCommand] = useState("");

  useEffect(() => {
    setCommands(loadQuickCommands());
  }, []);

  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (event.key === "Escape") onClose();
    }
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);

  function persist(next: QuickCommand[]) {
    setCommands(next);
    saveQuickCommands(next);
  }

  function add() {
    const name = newName.trim();
    const command = newCommand.trim();
    if (!name || !command) return;
    persist([...commands, { id: crypto.randomUUID(), name, command }]);
    setNewName("");
    setNewCommand("");
  }

  const keyword = search.trim().toLowerCase();
  const filtered = keyword
    ? commands.filter(
        (item) =>
          item.name.toLowerCase().includes(keyword) || item.command.toLowerCase().includes(keyword),
      )
    : commands;

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div className="modal quickcmd-panel" onClick={(event) => event.stopPropagation()}>
        <div className="quickcmd-head">
          <h2>{t("quick.title")}</h2>
          {broadcast && <span className="quickcmd-broadcast">{t("quick.broadcast")}</span>}
          <span className="spacer" />
          <button className="tunnel-close" onClick={onClose} aria-label={t("quick.close")}>
            ×
          </button>
        </div>

        <div className="quickcmd-form">
          <input
            value={search}
            onChange={(event) => setSearch(event.target.value)}
            placeholder={t("quick.search")}
            style={{ width: 150 }}
          />
          <input
            value={newName}
            onChange={(event) => setNewName(event.target.value)}
            placeholder={t("quick.name")}
            style={{ width: 110 }}
          />
          <input
            value={newCommand}
            onChange={(event) => setNewCommand(event.target.value)}
            placeholder={t("quick.commandPlaceholder")}
            className="quickcmd-cmd-input"
            onKeyDown={(event) => {
              if (event.key === "Enter") add();
            }}
          />
          <button className="primary" onClick={add}>
            {t("quick.add")}
          </button>
        </div>

        {filtered.length === 0 ? (
          <div className="sftp-hint tunnel-empty">{t("quick.empty")}</div>
        ) : (
          <div className="quickcmd-list">
            {filtered.map((item) => (
              <div className="quickcmd-row" key={item.id}>
                <span className="quickcmd-name">{item.name}</span>
                <span className="quickcmd-text">{item.command}</span>
                <span className="spacer" />
                <button
                  onClick={() => {
                    onSend(item.command);
                    onClose();
                  }}
                >
                  {t("quick.send")}
                </button>
                <button
                  className="danger-text"
                  onClick={() => persist(commands.filter((entry) => entry.id !== item.id))}
                >
                  {t("quick.delete")}
                </button>
              </div>
            ))}
          </div>
        )}
      </div>
    </div>
  );
}
