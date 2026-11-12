import { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import type { TunnelConfig, TunnelRun } from "./types";

type Props = {
  sessionId: number;
  configs: TunnelConfig[];
  runs: TunnelRun[];
  onStart: (config: TunnelConfig) => void;
  onStop: (run: TunnelRun) => void;
  onRemove: (config: TunnelConfig) => void;
  onConfigs: (configs: TunnelConfig[]) => void;
  onClose: () => void;
};

/// 隧道管理面板（对齐 macOS TunnelPanelView）：配置增删改 + 按会话启停 + 状态展示
export default function TunnelPanel({ sessionId, configs, runs, onStart, onStop, onRemove, onConfigs, onClose }: Props) {
  const [editing, setEditing] = useState<TunnelConfig | null>(null);

  // Esc 关闭（编辑表单打开时先关表单）
  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      if (editing) {
        setEditing(null);
        return;
      }
      onClose();
    }
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [editing, onClose]);


  async function commit(config: TunnelConfig) {
    const saved = await invoke<TunnelConfig[]>("save_tunnel", { config });
    onConfigs(saved);
    setEditing(null);
  }

  return (
    <div className="modal-backdrop" onClick={editing ? undefined : onClose}>
      <div className="modal tunnel-panel" onClick={(event) => event.stopPropagation()}>
        <div className="tunnel-head">
          <h2>L/R/D 隧道</h2>
          <span className="spacer" />
          <button
            className="primary"
            onClick={() =>
              setEditing({
                id: crypto.randomUUID(),
                kind: "L",
                name: "",
                bind_host: "127.0.0.1",
                bind_port: 0,
                dest_host: "",
                dest_port: 22,
                bookmark_host: null,
              })
            }
          >
            新建隧道
          </button>
          <button className="tunnel-close" onClick={onClose} aria-label="关闭隧道面板">
            ×
          </button>
        </div>

        {configs.length === 0 ? (
          <div className="sftp-hint tunnel-empty">暂无隧道配置，点击「新建隧道」创建</div>
        ) : (
          <div className="tunnel-list">
            {configs.map((config) => {
              const run = runs.find((item) => item.configId === config.id);
              const active = run?.state === "active";
              return (
                <div className="tunnel-row" key={config.id}>
                  <span className="tunnel-kind">{config.kind}</span>
                  <div className="tunnel-info">
                    <span className="tunnel-name">
                      {config.name || `${config.kind} ${config.dest_host}:${config.dest_port}`}
                    </span>
                    <span className={`tunnel-summary ${active ? "ok" : ""}`}>{summary(config)}</span>
                  </div>
                  {run && (
                    <span className={`tunnel-state ${active ? "ok" : run.state === "failed" ? "err" : ""}`}>
                      {active ? run.message || "active" : run.state}
                    </span>
                  )}
                  <button onClick={() => (run ? onStop(run) : onStart(config))}>
                    {run ? "停止" : "启动"}
                  </button>
                  <button onClick={() => setEditing(config)}>编辑</button>
                  <button className="danger-text" onClick={() => onRemove(config)}>
                    删除
                  </button>
                </div>
              );
            })}
          </div>
        )}

        {editing && (
          <TunnelEditSheet
            config={editing}
            onCommit={(config) => void commit(config)}
            onCancel={() => setEditing(null)}
          />
        )}
      </div>
    </div>
  );
}

function summary(config: TunnelConfig): string {
  const bind = config.bind_port === 0 ? "auto" : String(config.bind_port);
  const dest = config.kind === "D" ? "" : ` → ${config.dest_host}:${config.dest_port}`;
  return `${config.kind} ${config.bind_host}:${bind}${dest}`;
}

/// 隧道编辑表单（D 类型无目标端）
function TunnelEditSheet({
  config,
  onCommit,
  onCancel,
}: {
  config: TunnelConfig;
  onCommit: (config: TunnelConfig) => void;
  onCancel: () => void;
}) {
  const [kind, setKind] = useState<TunnelConfig["kind"]>(config.kind);
  const [name, setName] = useState(config.name);
  const [bindHost, setBindHost] = useState(config.bind_host);
  const [bindPort, setBindPort] = useState(config.bind_port === 0 ? "" : String(config.bind_port));
  const [destHost, setDestHost] = useState(config.dest_host);
  const [destPort, setDestPort] = useState(config.dest_port === 0 ? "" : String(config.dest_port));
  const [error, setError] = useState("");

  function submit() {
    if (!bindHost.trim()) {
      setError("绑定地址不能为空");
      return;
    }
    if (kind !== "D" && !destHost.trim()) {
      setError("目标地址不能为空");
      return;
    }
    onCommit({
      ...config,
      kind,
      name: name.trim(),
      bind_host: bindHost.trim(),
      bind_port: Number(bindPort) || 0,
      dest_host: destHost.trim(),
      dest_port: Number(destPort) || 0,
    });
  }

  return (
    <div className="modal-backdrop" onClick={onCancel}>
      <form
        className="modal dialog"
        style={{ width: 420 }}
        onClick={(event) => event.stopPropagation()}
        onSubmit={(event) => {
          event.preventDefault();
          submit();
        }}
      >
        <h2>隧道配置</h2>
        <label>
          类型
          <select value={kind} onChange={(event) => setKind(event.target.value as TunnelConfig["kind"])}>
            <option value="L">L 本地转发</option>
            <option value="R">R 远程转发</option>
            <option value="D">D 动态 SOCKS</option>
          </select>
        </label>
        <label>
          名称
          <input value={name} onChange={(event) => setName(event.target.value)} placeholder="可选" />
        </label>
        <div className="split">
          <label>
            绑定地址
            <input value={bindHost} onChange={(event) => setBindHost(event.target.value)} placeholder="127.0.0.1" />
          </label>
          <label>
            绑定端口
            <input
              value={bindPort}
              onChange={(event) => setBindPort(event.target.value)}
              inputMode="numeric"
              placeholder="0 自动"
            />
          </label>
        </div>
        <div className="split">
          <label>
            目标地址
            <input
              value={destHost}
              onChange={(event) => setDestHost(event.target.value)}
              placeholder={kind === "D" ? "动态模式无需" : "host"}
              disabled={kind === "D"}
            />
          </label>
          <label>
            目标端口
            <input
              value={destPort}
              onChange={(event) => setDestPort(event.target.value)}
              inputMode="numeric"
              placeholder="22"
              disabled={kind === "D"}
            />
          </label>
        </div>
        {error && <div className="modal-error">{error}</div>}
        <div className="modal-actions">
          <button type="button" onClick={onCancel}>
            取消
          </button>
          <button type="submit" className="primary">
            确定
          </button>
        </div>
      </form>
    </div>
  );
}
