import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { useEffect, useRef, useState } from "react";

type Sample = {
  cpu_pct?: number;
  mem_used_mb?: number;
  mem_total_mb?: number;
  err?: string;
};

type Props = {
  sessionId: number;
  clientKey: string;
  title: string;
  onClose: () => void;
};

const MAX_SAMPLES = 120;

export default function TelemetryDialog({ sessionId, clientKey, title, onClose }: Props) {
  const [samples, setSamples] = useState<Sample[]>([]);
  const [error, setError] = useState("");
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;

  useEffect(() => {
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
            reason?: string;
            message?: string;
          };
          if (envelope.type === "session_closed") {
            onCloseRef.current();
            return;
          }
          if (envelope.type !== "telemetry_sample") return;
          const payload = (envelope.payload ?? {}) as Sample;
          setSamples((prev) => [...prev, payload].slice(-MAX_SAMPLES));
        } catch {
          // 事件格式异常时忽略。
        }
      },
    ).then((fn) => {
      if (disposed) {
        fn();
        return;
      }
      unlisten = fn;
      void invoke("telemetry_start", { sessionId, intervalSecs: 2 }).catch((e) =>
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
  const memPercent = memUsed !== null && memTotal ? Math.min(100, (memUsed / memTotal) * 100) : 0;
  const points = samples
    .filter((item) => typeof item.cpu_pct === "number")
    .slice(-60)
    .map((item, index, list) => {
      const x = list.length <= 1 ? 0 : (index / (list.length - 1)) * 360;
      const y = 80 - (Math.min(100, Math.max(0, item.cpu_pct ?? 0)) / 100) * 80;
      return `${x.toFixed(1)},${y.toFixed(1)}`;
    })
    .join(" ");

  return (
    <div className="modal-backdrop">
      <div className="modal telemetry">
        <div className="sftp-head">
          <h2>遥测 · {title}</h2>
          <button onClick={onClose}>关闭</button>
        </div>

        {error && <div className="modal-error">{error}</div>}
        {latest?.err && <div className="modal-error">{latest.err}</div>}

        <div className="telemetry-grid">
          <div className="metric">
            <span className="metric-label">CPU</span>
            <span className="metric-value">{cpu === null ? "--" : `${cpu.toFixed(1)}%`}</span>
          </div>
          <div className="metric">
            <span className="metric-label">内存</span>
            <span className="metric-value">
              {memUsed === null || memTotal === null
                ? "--"
                : `${formatMb(memUsed)} / ${formatMb(memTotal)}`}
            </span>
          </div>
          <div className="metric">
            <span className="metric-label">采样</span>
            <span className="metric-value">{samples.length} 点 / 2s</span>
          </div>
        </div>

        <div className="telemetry-section">
          <div className="telemetry-caption">CPU 趋势</div>
          <svg className="sparkline" viewBox="0 0 360 80" preserveAspectRatio="none">
            <line x1="0" y1="80" x2="360" y2="80" stroke="#2a3140" strokeWidth="1" />
            <line x1="0" y1="40" x2="360" y2="40" stroke="#1f2530" strokeWidth="1" />
            {points && <polyline points={points} fill="none" stroke="#f5a623" strokeWidth="1.5" />}
          </svg>
        </div>

        <div className="telemetry-section">
          <div className="telemetry-caption">内存占用</div>
          <div className="mem-bar">
            <div className="mem-fill" style={{ width: `${memPercent}%` }} />
          </div>
          <div className="hint">
            {memUsed === null || memTotal === null
              ? "等待采样..."
              : `已用 ${formatMb(memUsed)}，共 ${formatMb(memTotal)}`}
          </div>
        </div>

        <div className="modal-actions">
          <button onClick={() => setSamples([])}>清空</button>
        </div>
      </div>
    </div>
  );
}

function formatMb(value: number): string {
  if (value < 1024) return `${Math.round(value)} MB`;
  return `${(value / 1024).toFixed(1)} GB`;
}
