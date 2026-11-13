import TelemetryRail from "./TelemetryRail";

export type RailTarget = {
  username: string;
  host: string;
  port: number;
  isLocal: boolean;
  /// 跳板层数（书签连接）
  hopCount: number;
  status: string;
};

type Props = {
  target: RailTarget | null;
  telemetry: { sessionId: number; clientKey: string } | null;
  onOpenSettings: () => void;
};

export default function RailView({ target, telemetry, onOpenSettings }: Props) {
  const phase =
    target === null
      ? "closed"
      : target.status === "已连接"
        ? "connected"
        : target.status.startsWith("正在")
          ? "connecting"
          : "closed";

  return (
    <aside className="rail">
      <div className="rail-block">
        <div className="rail-caption">
          TARGET
          {phase !== "closed" && <span className={`phase-dot ${phase}`} />}
        </div>
        {target === null ? (
          <div className="rail-empty">无活动会话</div>
        ) : (
          <div className="rail-kv">
            <span>用户</span>
            <b>{target.username || "--"}</b>
            <span>主机</span>
            <b>{target.isLocal ? "本地" : target.host}</b>
            <span>地址</span>
            <b className="accent">
              {target.isLocal
                ? "PTY"
                : `${target.port === 22 ? target.host : `${target.host}:${target.port}`}${
                    target.hopCount > 0 ? ` · 经 ${target.hopCount} 跳` : ""
                  }`}
            </b>
          </div>
        )}
      </div>

      {telemetry && <TelemetryRail sessionId={telemetry.sessionId} clientKey={telemetry.clientKey} />}

      <div className="rail-spacer" />
      <div className="rail-footer">Squall v1.1.0</div>
      <button className="rail-settings" onClick={onOpenSettings}>
        设置
      </button>
    </aside>
  );
}
