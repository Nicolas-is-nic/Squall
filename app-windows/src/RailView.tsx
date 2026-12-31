import { useEffect, useState } from "react";
import TelemetryRail from "./TelemetryRail";
import { useT } from "./L10n";
import type { PanePhase } from "./types";

export type RailTarget = {
  /// 当前活动窗格稳定标识：展开态按窗格隔离，不随其他窗格串用
  id: string;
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
  disconnected: Pick<RailTarget, "id" | "detail"> | null;
  onDismissDetail: () => void;
  telemetry: { sessionId: number; clientKey: string } | null;
  onOpenWorkspaces: () => void;
  onOpenSettings: () => void;
};

export default function RailView({ target, disconnected, onDismissDetail, telemetry, onOpenWorkspaces, onOpenSettings }: Props) {
  const t = useT();
  const phase = target === null ? "closed" : target.phase;
  const detail = target?.detail ?? disconnected?.detail ?? "";
  /// 长断开原因默认两行摘要，可键盘展开为完整可选文本；
  /// 展开态绑定「窗格标识 + 当前原因」：普通重渲染保留，切窗格或原因变化自动复位
  const detailKey = `${target?.id ?? disconnected?.id ?? ""}\u0000${detail}`;
  const [expandedKey, setExpandedKey] = useState<string | null>(null);
  useEffect(() => {
    setExpandedKey(null);
  }, [detailKey]);
  const expanded = !!detail && expandedKey === detailKey;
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
        )}
        {detail && (
          <div className={`rail-detail-wrap ${expanded ? "expanded" : ""}`}>
            <div
              className={`rail-detail ${expanded ? "expanded" : ""}`}
              title={detail}
              tabIndex={expanded ? 0 : undefined}
              aria-label={expanded ? t("rail.detail.expandedLabel") : undefined}
            >
              {detail}
            </div>
            <button
              type="button"
              className="rail-detail-toggle"
              aria-expanded={expanded}
              onClick={() => setExpandedKey((value) => (value === detailKey ? null : detailKey))}
            >
              {expanded ? t("rail.detail.collapse") : t("rail.detail.expand")}
            </button>
            {disconnected && (
              <button type="button" className="rail-detail-toggle" onClick={onDismissDetail}>
                {t("common.close")}
              </button>
            )}
          </div>
        )}
      </div>

      {telemetry && <TelemetryRail sessionId={telemetry.sessionId} clientKey={telemetry.clientKey} />}

      <div className="rail-spacer" />
      <div className="rail-footer">Squall v2.4.1</div>
      <div className="rail-actions">
        <button className="rail-settings" onClick={onOpenWorkspaces}>{t("workspace.title")}</button>
        <button className="rail-settings" onClick={onOpenSettings}>{t("rail.settings")}</button>
      </div>
    </aside>
  );
}
