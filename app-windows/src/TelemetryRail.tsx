import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { useEffect, useState } from "react";

type Sample = {
  cpu_pct?: number;
  mem_used_mb?: number;
  mem_total_mb?: number;
  err?: string;
};

type Props = {
  sessionId: number;
  clientKey: string;
};

const MAX_SAMPLES = 60;
/// 采样间隔（秒）：与 macOS 端一致
const SAMPLE_INTERVAL_SECS = 10;

/// 错误文案本地化：不把核心错误码直接晾在侧栏
function friendlyError(raw: string): string {
  if (/1001|无遥测通道/.test(raw)) return "遥测通道未就绪";
  if (/panic/i.test(raw)) return "采样异常";
  return "遥测不可用";
}
export default function TelemetryRail({ sessionId, clientKey }: Props) {
  const [samples, setSamples] = useState<Sample[]>([]);
  const [error, setError] = useState("");


  useEffect(() => {
    setSamples([]);
    let disposed = false;
    let unlisten: (() => void) | undefined;

    void listen<{ session_id: number; client_key: string; event: string }>(
      "squall://event",
      (event) => {
        if (event.payload.client_key !== clientKey) return;
        try {
          const envelope = JSON.parse(event.payload.event) as {
            type?: string;
            payload?: Record<string, unknown>;
          };
          if (envelope.type !== "telemetry_sample") return;
          const payload = (envelope.payload ?? {}) as Sample;
          setSamples((prev) => [...prev, payload].slice(-MAX_SAMPLES));
        } catch {
          // 忽略异常事件。
        }
      },
    ).then((fn) => {
      if (disposed) {
        fn();
        return;
      }
      unlisten = fn;
      void invoke("telemetry_start", { sessionId, intervalSecs: SAMPLE_INTERVAL_SECS }).catch((e) =>
        setError(String(e)),
      );
    });

    return () => {
      disposed = true;
      unlisten?.();
      void invoke("telemetry_stop", { sessionId }).catch(() => {});
    };
  }, [sessionId, clientKey]);

  const latest = samples.length > 0 ? samples[samples.length - 1] : null;
  const cpu = typeof latest?.cpu_pct === "number" ? latest.cpu_pct : null;
  const memUsed = typeof latest?.mem_used_mb === "number" ? latest.mem_used_mb : null;
  const memTotal = typeof latest?.mem_total_mb === "number" ? latest.mem_total_mb : null;
  // 同一窗口内按采样点位置生成折线：CPU% 与内存占用% 共用 0-100 量纲，同图双线渲染
  const recent = samples.slice(-40);
  const memPercentOf = (item: Sample): number | null => {
    if (typeof item.mem_used_mb !== "number"
      || typeof item.mem_total_mb !== "number"
      || item.mem_total_mb <= 0) return null;
    return Math.min(100, Math.max(0, (item.mem_used_mb / item.mem_total_mb) * 100));
  };
  const toPoints = (value: (item: Sample) => number | null): string =>
    recent
      .map((item, index) => {
        const pct = value(item);
        if (pct === null) return null;
        const x = recent.length <= 1 ? 0 : (index / (recent.length - 1)) * 160;
        const y = 44 - (pct / 100) * 44;
        return `${x.toFixed(1)},${y.toFixed(1)}`;
      })
      .filter((point): point is string => point !== null)
      .join(" ");
  const cpuPoints = toPoints((item) =>
    typeof item.cpu_pct === "number" ? Math.min(100, Math.max(0, item.cpu_pct)) : null);
  const memPoints = toPoints(memPercentOf);

  return (
    <div className="rail-block">
      <div className="rail-caption">TREND</div>
      {error && !latest && <div className="rail-error">{friendlyError(error)}</div>}
      {!error && !latest && <div className="rail-empty">等待采样</div>}
      <div className="rail-metrics">
        <span style={{ color: "#f5a623" }}>CPU</span>
        <b style={{ color: "#f5a623" }}>{cpu === null ? "--" : `${cpu.toFixed(0)}%`}</b>
        <span style={{ color: "#5aa9e6" }}>MEM</span>
        <b style={{ color: "#5aa9e6" }}>
          {memUsed === null || memTotal === null
            ? "--"
            : `${Math.round(memUsed)}/${Math.round(memTotal)}M`}
        </b>
      </div>
      <svg className="rail-spark" viewBox="0 0 160 44" preserveAspectRatio="none">
        <line x1="0" y1="44" x2="160" y2="44" stroke="#1f2530" strokeWidth="1" />
        {cpuPoints && <polyline points={cpuPoints} fill="none" stroke="#f5a623" strokeWidth="1.2" />}
        {memPoints && <polyline points={memPoints} fill="none" stroke="#5aa9e6" strokeWidth="1.2" />}
      </svg>
      {latest?.err && <div className="rail-error">{friendlyError(latest.err)}</div>}
    </div>
  );
}
