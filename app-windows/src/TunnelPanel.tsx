import { useEffect, useState } from "react";
import { useT, type Translate } from "./L10n";
import { invoke } from "@tauri-apps/api/core";
import type { TunnelConfig, TunnelRun } from "./types";

type Props = {
  sessionId: number;
  configs: TunnelConfig[];
  runs: TunnelRun[];
  /// 全部标签按会话号解析出的主机标签（查不到时只显示会话号，不借用当前焦点）
  sessionHosts: Record<number, string>;
  /// 创建中的配置 id：禁用重复启动与删除
  startingConfigIds: string[];
  onStart: (config: TunnelConfig) => void;
  onStop: (run: TunnelRun) => void;
  onRemove: (config: TunnelConfig) => void;
  onConfigs: (configs: TunnelConfig[]) => void;
  onToast: (kind: "ok" | "err" | "info", text: string) => void;
  onClose: () => void;
};

/// 配置路径：已保存配置值；端口 0 仅表示自动分配；D 动态模式不展示目标端
function configuredPath(config: TunnelConfig, t: Translate): string {
  const port = config.bind_port === 0 ? t("tunnel.portAutoAssign") : String(config.bind_port);
  const bind = `${config.bind_host}:${port}`;
  if (config.kind === "D") return `${config.kind} ${bind}`;
  return `${config.kind} ${bind} → ${config.dest_host}:${config.dest_port}`;
}

/// 配置名称：留空时按类型生成（D 不引用目标端）
function displayName(config: TunnelConfig, t: Translate): string {
  if (config.name) return config.name;
  if (config.kind === "D") {
    const port = config.bind_port === 0 ? t("tunnel.portAutoAssign") : String(config.bind_port);
    return `${config.kind} ${config.bind_host}:${port}`;
  }
  return `${config.kind} ${config.dest_host}:${config.dest_port}`;
}

/// 运行实例归属：实际 sessionId 查主机 + 会话编号；查不到主机时保留编号
function instanceLabel(run: TunnelRun, sessionHosts: Record<number, string>, t: Translate): string {
  const host = sessionHosts[run.sessionId];
  const session = t("tunnel.sessionNumber", run.sessionId);
  return host ? `${host} · ${session}` : session;
}

function stateLabel(state: string, t: Translate): string {
  if (state === "active" || state === "starting" || state === "failed" || state === "closed") {
    return t(`tunnel.state.${state}`);
  }
  return state;
}

/// 实际监听：active 直接显示 run.message 原值，缺失或未就绪时显示等待，禁止由配置端口推算
function listenText(run: TunnelRun | undefined, t: Translate): string {
  if (!run) return t("tunnel.notRunning");
  if (run.state === "active" || run.state === "starting") {
    return run.message || t("tunnel.waitingAddress");
  }
  return run.message || stateLabel(run.state, t);
}

function listenClass(run: TunnelRun | undefined): string {
  if (!run) return "";
  if (run.state === "active" && run.message) return "ok";
  if (run.state === "failed") return "err";
  return "";
}

/// 隧道管理面板（对齐 macOS TunnelPanelView）：配置增删改 + 按会话启停 + 状态展示
export default function TunnelPanel({
  configs,
  runs,
  sessionHosts,
  startingConfigIds,
  onStart,
  onStop,
  onRemove,
  onConfigs,
  onToast,
  onClose,
}: Props) {
  const [editing, setEditing] = useState<TunnelConfig | null>(null);
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);
  const t = useT();

  const confirmConfig = confirmDeleteId
    ? configs.find((config) => config.id === confirmDeleteId) ?? null
    : null;
  const confirmRun = confirmConfig
    ? runs.find((run) => run.configId === confirmConfig.id)
    : undefined;

  // 配置被删除或刷新后收起确认层
  useEffect(() => {
    if (confirmDeleteId && !confirmConfig) setConfirmDeleteId(null);
  }, [confirmDeleteId, confirmConfig]);

  // Esc 关闭（运行中删除确认层优先，其次编辑表单，最后面板）
  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      if (confirmDeleteId) {
        setConfirmDeleteId(null);
        return;
      }
      if (editing) {
        setEditing(null);
        return;
      }
      onClose();
    }
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [confirmDeleteId, editing, onClose]);

  async function commit(config: TunnelConfig) {
    const hadRun = runs.some((run) => run.configId === config.id);
    const saved = await invoke<TunnelConfig[]>("save_tunnel", { config });
    onConfigs(saved);
    setEditing(null);
    // 编辑保存只改配置，运行实例仍使用启动时的参数
    if (hadRun) onToast("info", t("tunnel.editKeepsRun"));
  }

  function requestDelete(config: TunnelConfig) {
    const run = runs.find((item) => item.configId === config.id);
    if (run) setConfirmDeleteId(config.id);
    else onRemove(config);
  }

  function confirmDelete() {
    if (!confirmConfig) return;
    const config = confirmConfig;
    setConfirmDeleteId(null);
    onRemove(config);
  }

  return (
    <>
      <div className="modal-backdrop" onClick={editing || confirmConfig ? undefined : onClose}>
        <div
          className="modal tunnel-panel"
          role="dialog"
          aria-modal="true"
          onClick={(event) => event.stopPropagation()}
        >
          <div className="tunnel-head">
            <h2>{t("tab.tunnel")}</h2>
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
              {t("tunnel.new")}
            </button>
            <button className="tunnel-close" onClick={onClose} aria-label={t("tunnel.close")}>
              ×
            </button>
          </div>

          {configs.length === 0 ? (
            <div className="sftp-hint tunnel-empty">{t("tunnel.empty")}</div>
          ) : (
            <div className="tunnel-list">
              {configs.map((config) => {
                const run = runs.find((item) => item.configId === config.id);
                const creating = startingConfigIds.includes(config.id);
                const active = run?.state === "active";
                const name = displayName(config, t);
                const runLabel = run ? instanceLabel(run, sessionHosts, t) : null;
                return (
                  <div className="tunnel-row" key={config.id}>
                    <div className="tunnel-row-head">
                      <span className="tunnel-kind">{config.kind}</span>
                      <span className="tunnel-name" title={name}>
                        {name}
                      </span>
                      {creating ? (
                        <span className="tunnel-state">{t("tunnel.creating")}</span>
                      ) : run ? (
                        <span className={`tunnel-state ${active ? "ok" : run.state === "failed" ? "err" : ""}`}>
                          {stateLabel(run.state, t)}
                        </span>
                      ) : null}
                      <div className="tunnel-actions">
                        {run ? (
                          <button
                            disabled={creating}
                            title={runLabel ? t("tunnel.stopTarget", runLabel) : undefined}
                            aria-label={runLabel ? t("tunnel.stopTarget", runLabel) : undefined}
                            onClick={() => onStop(run)}
                          >
                            {t("tunnel.stopSession", run.sessionId)}
                          </button>
                        ) : (
                          <button disabled={creating} onClick={() => onStart(config)}>
                            {t("tunnel.start")}
                          </button>
                        )}
                        <button disabled={creating} onClick={() => setEditing(config)}>
                          {t("common.edit")}
                        </button>
                        <button
                          className="danger-text"
                          disabled={creating}
                          onClick={() => requestDelete(config)}
                        >
                          {t("common.delete")}
                        </button>
                      </div>
                    </div>
                    <div className="tunnel-details">
                      <div className="tunnel-info-row">
                        <span className="tunnel-info-label">{t("tunnel.configPath")}</span>
                        <span className="tunnel-info-value tunnel-info-mono">{configuredPath(config, t)}</span>
                      </div>
                      <div className="tunnel-info-row">
                        <span className="tunnel-info-label">{t("tunnel.runningSession")}</span>
                        <span className="tunnel-info-value">
                          {run && runLabel
                            ? runLabel
                            : creating
                              ? t("tunnel.creating")
                              : t("tunnel.notRunning")}
                        </span>
                      </div>
                      <div className="tunnel-info-row">
                        <span className="tunnel-info-label">{t("tunnel.listenAddress")}</span>
                        <span className={`tunnel-info-value tunnel-info-mono ${listenClass(run)}`}>
                          {creating && !run ? t("tunnel.creating") : listenText(run, t)}
                        </span>
                      </div>
                    </div>
                  </div>
                );
              })}
            </div>
          )}

          {editing && (
            <TunnelEditSheet
              config={editing}
              running={runs.some((run) => run.configId === editing.id)}
              onCommit={(config) => void commit(config)}
              onCancel={() => setEditing(null)}
            />
          )}
        </div>
      </div>

      {confirmConfig && (
        <div
          className="modal-backdrop tunnel-confirm-backdrop"
          onClick={() => setConfirmDeleteId(null)}
        >
          <div
            className="modal tunnel-confirm"
            role="dialog"
            aria-modal="true"
            onClick={(event) => event.stopPropagation()}
          >
            <h2>
              {confirmRun ? t("tunnel.deleteRunningTitle") : t("tunnel.deleteTitle")}
            </h2>
            <p className="tunnel-confirm-text">
              {confirmRun
                ? t(
                    "tunnel.deleteRunningConfirm",
                    instanceLabel(confirmRun, sessionHosts, t),
                    displayName(confirmConfig, t),
                  )
                : t("tunnel.deleteConfirm", displayName(confirmConfig, t))}
            </p>
            <div className="modal-actions">
              <button onClick={() => setConfirmDeleteId(null)}>{t("common.cancel")}</button>
              <button className="danger" onClick={confirmDelete}>
                {t("common.delete")}
              </button>
            </div>
          </div>
        </div>
      )}
    </>
  );
}

/// 隧道编辑表单（D 类型无目标端；运行中保存只改配置，不改运行实例）
function TunnelEditSheet({
  config,
  running,
  onCommit,
  onCancel,
}: {
  config: TunnelConfig;
  running: boolean;
  onCommit: (config: TunnelConfig) => void;
  onCancel: () => void;
}) {
  const t = useT();
  const [kind, setKind] = useState<TunnelConfig["kind"]>(config.kind);
  const [name, setName] = useState(config.name);
  const [bindHost, setBindHost] = useState(config.bind_host);
  const [bindPort, setBindPort] = useState(config.bind_port === 0 ? "" : String(config.bind_port));
  const [destHost, setDestHost] = useState(config.dest_host);
  const [destPort, setDestPort] = useState(config.dest_port === 0 ? "" : String(config.dest_port));
  const [error, setError] = useState("");

  function submit() {
    if (!bindHost.trim()) {
      setError(t("tunnel.bindRequired"));
      return;
    }
    if (kind !== "D" && !destHost.trim()) {
      setError(t("tunnel.destRequired"));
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
        <h2>{t("tunnel.configTitle")}</h2>
        <label>
          {t("tunnel.field.type")}
          <select value={kind} onChange={(event) => setKind(event.target.value as TunnelConfig["kind"])}>
            <option value="L">{t("tunnel.kind.L")}</option>
            <option value="R">{t("tunnel.kind.R")}</option>
            <option value="D">{t("tunnel.kind.D")}</option>
          </select>
        </label>
        <label>
          {t("tunnel.field.name")}
          <input value={name} onChange={(event) => setName(event.target.value)} placeholder={t("tunnel.optional")} />
        </label>
        <div className="split">
          <label>
            {t("tunnel.field.bindHost")}
            <input value={bindHost} onChange={(event) => setBindHost(event.target.value)} placeholder="127.0.0.1" />
          </label>
          <label>
            {t("tunnel.field.bindPort")}
            <input
              value={bindPort}
              onChange={(event) => setBindPort(event.target.value)}
              inputMode="numeric"
              placeholder={t("tunnel.portAuto")}
            />
          </label>
        </div>
        <div className="split">
          <label>
            {t("tunnel.field.destHost")}
            <input
              value={destHost}
              onChange={(event) => setDestHost(event.target.value)}
              placeholder={kind === "D" ? t("tunnel.destDisabled") : "host"}
              disabled={kind === "D"}
            />
          </label>
          <label>
            {t("tunnel.field.destPort")}
            <input
              value={destPort}
              onChange={(event) => setDestPort(event.target.value)}
              inputMode="numeric"
              placeholder="22"
              disabled={kind === "D"}
            />
          </label>
        </div>
        {running && <p className="tunnel-hint">{t("tunnel.editKeepsRun")}</p>}
        {error && <div className="modal-error">{error}</div>}
        <div className="modal-actions">
          <button type="button" onClick={onCancel}>
            {t("common.cancel")}
          </button>
          <button type="submit" className="primary">
            {t("common.ok")}
          </button>
        </div>
      </form>
    </div>
  );
}
