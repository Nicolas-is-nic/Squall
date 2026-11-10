import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { open as openDialog, save as saveDialog } from "@tauri-apps/plugin-dialog";
import { useEffect, useRef, useState } from "react";

type Entry = {
  name: string;
  is_dir: boolean;
  is_symlink: boolean;
  size: number;
  permissions: number;
  mtime: number;
};

type Transfer = {
  taskId: number;
  name: string;
  transferred: number;
  total: number;
  done: boolean;
  ok?: boolean;
  message?: string;
  speed?: number;
};

type Props = {
  sessionId: number;
  clientKey: string;
  title: string;
  onClose: () => void;
  embedded?: boolean;
};

export default function SftpDialog({
  sessionId,
  clientKey,
  title,
  onClose,
  embedded = false,
}: Props) {
  const [path, setPath] = useState("");
  const [entries, setEntries] = useState<Entry[]>([]);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const [transfers, setTransfers] = useState<Transfer[]>([]);
  const listTaskRef = useRef<number | null>(null);
  const loadingRef = useRef(false);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;

  async function list(target: string) {
    loadingRef.current = true;
    setLoading(true);
    setError("");
    try {
      const taskId = await invoke<number>("sftp_task_new", {
        sessionId,
        taskJson: JSON.stringify({ kind: "list", path: target }),
      });
      listTaskRef.current = taskId;
    } catch (e) {
      setLoading(false);
      loadingRef.current = false;
      setError(String(e));
    }
  }

  useEffect(() => {
    let disposed = false;
    void (async () => {
      try {
        const raw = await invoke<string>("sftp_call", {
          sessionId,
          opJson: JSON.stringify({ op: "realpath", path: "." }),
        });
        const parsed = JSON.parse(raw) as { path?: string };
        const home = parsed.path || "/";
        if (disposed) return;
        setPath(home);
        await list(home);
      } catch (e) {
        if (disposed) return;
        setError(String(e));
        setPath("/");
        await list("/");
      }
    })();
    return () => {
      disposed = true;
    };
  }, [sessionId]);

  useEffect(() => {
    let unlisten: (() => void) | undefined;
    void listen<{ session_id: number; client_key: string; event: string }>(
      "squall://event",
      (event) => {
        if (event.payload.client_key !== clientKey) return;
        try {
          const envelope = JSON.parse(event.payload.event) as {
            type?: string;
            payload?: Record<string, unknown>;
            reason?: string;
            message?: string;
          };
          if (envelope.type === "session_closed") {
            onCloseRef.current();
            return;
          }
          const payload = (envelope.payload ?? {}) as {
            task_id?: number;
            transferred?: number;
            total?: number;
            speed_bps?: number;
            ok?: boolean;
            message?: string;
            data?: { path?: string; entries?: Entry[] };
          };
          if (envelope.type === "sftp_task_progress" && typeof payload.task_id === "number") {
            setTransfers((prev) =>
              prev.map((item) =>
                item.taskId === payload.task_id
                  ? {
                      ...item,
                      transferred: payload.transferred ?? item.transferred,
                      total: payload.total ?? item.total,
                      speed: payload.speed_bps ?? item.speed,
                    }
                  : item,
              ),
            );
          } else if (envelope.type === "sftp_task_done" && typeof payload.task_id === "number") {
            if (payload.task_id === listTaskRef.current || (loadingRef.current && payload.data)) {
              listTaskRef.current = null;
              setLoading(false);
              loadingRef.current = false;
              if (payload.ok) {
                const data = payload.data;
                if (data?.path) setPath(data.path);
                const items = (data?.entries ?? []).slice();
                items.sort(
                  (a, b) => Number(b.is_dir) - Number(a.is_dir) || a.name.localeCompare(b.name),
                );
                setEntries(items);
              } else {
                setError(payload.message || "列目录失败");
              }
            } else {
              setTransfers((prev) =>
                prev.map((item) =>
                  item.taskId === payload.task_id
                    ? {
                        ...item,
                        done: true,
                        ok: !!payload.ok,
                        message: payload.message ?? (payload.ok ? "" : "传输失败"),
                      }
                    : item,
                ),
              );
            }
          }
        } catch {
          // 事件格式异常时忽略。
        }
      },
    ).then((fn) => {
      unlisten = fn;
    });
    return () => {
      unlisten?.();
    };
  }, [clientKey]);

  async function upload() {
    try {
      const selected = await openDialog({ multiple: true, title: "选择要上传的文件" });
      const paths = Array.isArray(selected) ? selected : selected ? [selected] : [];
      for (const local of paths) {
        const name = baseName(local);
        const remote = joinRemote(path, name);
        const taskId = await invoke<number>("sftp_task_new", {
          sessionId,
          taskJson: JSON.stringify({ kind: "upload", local, remote }),
        });
        setTransfers((prev) => [
          ...prev,
          { taskId, name, transferred: 0, total: 0, done: false },
        ]);
      }
    } catch (e) {
      setError(String(e));
    }
  }

  async function download(entry: Entry) {
    try {
      const target = await saveDialog({ defaultPath: entry.name });
      if (!target) return;
      const taskId = await invoke<number>("sftp_task_new", {
        sessionId,
        taskJson: JSON.stringify({
          kind: "download",
          remote: joinRemote(path, entry.name),
          local: target,
        }),
      });
      setTransfers((prev) => [
        ...prev,
        { taskId, name: entry.name, transferred: 0, total: entry.size, done: false },
      ]);
    } catch (e) {
      setError(String(e));
    }
  }

  function cancel(taskId: number) {
    void invoke("transfer_cancel", { sessionId, taskId }).catch((e) => setError(String(e)));
  }

  return (
    <div className={embedded ? "sftp-embedded" : "modal-backdrop"}>
      <div className="modal sftp">
        <div className="sftp-head">
          <h2>SFTP · {title}</h2>
          <button onClick={onClose}>关闭</button>
        </div>

        <div className="sftp-path">
          <button onClick={() => void list(parentOf(path))} title="上级目录">
            ..
          </button>
          <input
            value={path}
            onChange={(event) => setPath(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") void list(path);
            }}
          />
          <button onClick={() => void list(path)}>刷新</button>
          <button className="primary" onClick={() => void upload()}>
            上传
          </button>
        </div>

        {error && <div className="modal-error">{error}</div>}

        <div className="sftp-list">
          {loading && <div className="hint">加载中...</div>}
          {!loading && entries.length === 0 && <div className="hint">空目录</div>}
          {entries.map((entry) => (
            <div
              key={entry.name}
              className="sftp-row"
              onDoubleClick={() => {
                if (entry.is_dir) void list(joinRemote(path, entry.name));
                else void download(entry);
              }}
            >
              <span className="sftp-name">
                {entry.is_dir ? "[目录] " : "      "}
                {entry.name}
                {entry.is_symlink ? " →" : ""}
              </span>
              <span className="sftp-size">{entry.is_dir ? "" : formatSize(entry.size)}</span>
              <button
                onClick={() => {
                  if (entry.is_dir) void list(joinRemote(path, entry.name));
                  else void download(entry);
                }}
              >
                {entry.is_dir ? "进入" : "下载"}
              </button>
            </div>
          ))}
        </div>

        <div className="sftp-transfers">
          {transfers.map((item) => (
            <div className="transfer-row" key={item.taskId}>
              <span className="transfer-name">{item.name}</span>
              <span className="transfer-state">
                {item.done
                  ? item.ok
                    ? "完成"
                    : `失败${item.message ? `：${item.message}` : ""}`
                  : `${percent(item)}%${item.speed ? ` · ${formatSpeed(item.speed)}` : ""}`}
              </span>
              {!item.done && <button onClick={() => cancel(item.taskId)}>取消</button>}
            </div>
          ))}
        </div>
      </div>
    </div>
  );
}

function joinRemote(base: string, name: string): string {
  if (!base || base === "/") return `/${name}`;
  return `${base.replace(/\/+$/, "")}/${name}`;
}

function parentOf(path: string): string {
  const clean = path.replace(/\/+$/, "");
  const index = clean.lastIndexOf("/");
  return index <= 0 ? "/" : clean.slice(0, index);
}

function baseName(path: string): string {
  const parts = path.split(/[\\/]/);
  return parts[parts.length - 1] || path;
}

function percent(item: Transfer): number {
  if (!item.total) return 0;
  return Math.min(100, Math.floor((item.transferred / item.total) * 100));
}

function formatSize(size: number): string {
  if (size < 1024) return `${size} B`;
  if (size < 1024 * 1024) return `${(size / 1024).toFixed(1)} KB`;
  if (size < 1024 * 1024 * 1024) return `${(size / 1024 / 1024).toFixed(1)} MB`;
  return `${(size / 1024 / 1024 / 1024).toFixed(2)} GB`;
}

function formatSpeed(speed: number): string {
  if (speed < 1024) return `${speed} B/s`;
  if (speed < 1024 * 1024) return `${(speed / 1024).toFixed(1)} KB/s`;
  return `${(speed / 1024 / 1024).toFixed(1)} MB/s`;
}
