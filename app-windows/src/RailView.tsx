import TelemetryRail from "./TelemetryRail";
import { useT } from "./L10n";
import type { PanePhase } from "./types";

export type RailTarget = {
  username: string;
  host: string;
  port: number;
  isLocal: boolean;
  /// 跳板层数（书签连接）
  hopCount: number;
  /// 连接相位（枚举判定，勿与显示文案耦合）
  phase: PanePhase;
  /// 状态明细（断开原因/重连进度，已翻译；空 = 不显示）
  detail?: string;
};

type Props = {
  target: RailTarget | null;
  telemetry: { sessionId: number; clientKey: string } | null;
  onOpenSettings: () => void;
};

export default function RailView({ target, telemetry, onOpenSettings }: Props) {
  const t = useT();
  const phase = target === null ? "closed" : target.phase;

  return (
    <aside className="rail">
      <div className="rail-block">
        <div className="rail-caption">
          TARGET
          {phase !== "closed" && <span className={`phase-dot ${phase}`} />}
        </div>
        {target === null ? (
          <div className="rail-empty">{t("rail.noSession")}</div>
        ) : (
          <>
            <div className="rail-kv">
              <span>{t("rail.user")}</span>
              <b>{target.username || "--"}</b>
              <span>{t("rail.host")}</span>
              <b>{target.isLocal ? t("rail.local") : target.host}</b>
              <span>{t("rail.address")}</span>
              <b className="accent">
                {target.isLocal
                  ? "PTY"
                  : `${target.port === 22 ? target.host : `${target.host}:${target.port}`}${
                      target.hopCount > 0 ? ` ${t("rail.hops", target.hopCount)}` : ""
                    }`}
              </b>
            </div>
            {target.detail && <div className="rail-detail" title={target.detail}>{target.detail}</div>}
          </>
        )}
      </div>

      {telemetry && <TelemetryRail sessionId={telemetry.sessionId} clientKey={telemetry.clientKey} />}

      <div className="rail-spacer" />
      <div className="rail-footer">Squall v1.2.0</div>
      <button className="rail-settings" onClick={onOpenSettings}>
        {t("rail.settings")}
      </button>
    </aside>
  );
}
