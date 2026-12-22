import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { useEffect, useState } from "react";
import { useT } from "./L10n";

type Sample = {
  cpu_pct?: number;
  mem_used_mb?: number;
  mem_total_mb?: number;
  err?: string;
};

/// 单个挂载点（Rust 已完成排序与截断，客户端只渲染顺序）
type DiskItem = {
  mount: string;
  fs: string;
  total_kb: number;
  avail_kb: number;
};

type DiskFrame = { items: DiskItem[]; omitted: number };

type Props = {
  sessionId: number;
  clientKey: string;
};

const MAX_SAMPLES = 60;
/// 采样间隔（秒）：与 macOS 端一致
const SAMPLE_INTERVAL_SECS = 10;
/// 磁盘水位阈值（与预览 HTML 一致）
const LEVEL_MID = 0.8;
const LEVEL_HIGH = 0.92;

/// 错误文案本地化：不把核心错误码直接晾在侧栏
function friendlyError(raw: string): string {
  // 返回文案键，由调用方 t() 翻译
  if (/1001|无遥测通道/.test(raw)) return "telemetry.noChannel";
  if (/panic/i.test(raw)) return "telemetry.panic";
  return "telemetry.unavailable";
}

/// KB → 自动单位（M 取整，G/T 保留 1 位小数，与 Mac 预览一致）
function formatKb(kb: number): string {
  const mb = kb / 1024;
  if (mb >= 1024 * 1024) return `${(mb / 1024 / 1024).toFixed(1)}T`;
  if (mb >= 1024) return `${(mb / 1024).toFixed(1)}G`;
  if (mb >= 1) return `${Math.round(mb)}M`;
  return `${Math.round(kb)}K`;
}

function levelOf(used: number): "lv-mid" | "lv-high" | "" {
  if (used >= LEVEL_HIGH) return "lv-high";
  if (used >= LEVEL_MID) return "lv-mid";
  return "";
}

/// 挂载点拆「父目录（可缩）+ 末段（完整）」：中部省略语义，末段区分度最高不截断
function mountHead(mount: string): string {
  const index = mount.lastIndexOf("/");
  return index <= 0 ? "" : mount.slice(0, index + 1);
}

function mountTail(mount: string): string {
  const index = mount.lastIndexOf("/");
  return index <= 0 ? mount : mount.slice(index + 1);
}

export default function TelemetryRail({ sessionId, clientKey }: Props) {
  const t = useT();
  const [samples, setSamples] = useState<Sample[]>([]);
  const [error, setError] = useState("");
  const [disks, setDisks] = useState<DiskFrame | null>(null);

  useEffect(() => {
    setSamples([]);
    setDisks(null);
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
          if (envelope.type === "telemetry_sample") {
            const payload = (envelope.payload ?? {}) as Sample;
            setSamples((prev) => [...prev, payload].slice(-MAX_SAMPLES));
            return;
          }
          if (envelope.type !== "telemetry_disks") return;
          const payload = envelope.payload ?? {};
          // err 非空：整块隐藏（unsupported/timeout/closed/panic）
          if (typeof payload.err === "string" && payload.err) {
            setDisks(null);
            return;
          }
          const list = Array.isArray(payload.disks) ? payload.disks : [];
          const items = list
            .map((raw) => raw as Record<string, unknown>)
            .map((raw) => ({
              mount: typeof raw.mount === "string" ? raw.mount : "",
              fs: typeof raw.fs === "string" ? raw.fs : "",
              total_kb: Number(raw.total_kb ?? 0),
              avail_kb: Number(raw.avail_kb ?? 0),
            }))
            // 缺字段、非数组、总量为 0 的单项逐条丢弃，不把半截数据塞进 UI
            .filter(
              (item) =>
                item.mount.length > 0 &&
                item.fs.length > 0 &&
                Number.isFinite(item.total_kb) &&
                item.total_kb > 0 &&
                Number.isFinite(item.avail_kb) &&
                item.avail_kb >= 0,
            );
          if (items.length === 0) {
            setDisks(null);
            return;
          }
          const omitted = Number(payload.omitted ?? 0);
          setDisks({ items: items.slice(0, 8), omitted: Number.isFinite(omitted) ? omitted : 0 });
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
    <>
      <div className="rail-block">
        <div className="rail-caption">TREND</div>
        {error && !latest && <div className="rail-error rail-telemetry-state">{t(friendlyError(error))}</div>}
        {!error && !latest && <div className="rail-empty rail-telemetry-state">{t("telemetry.waiting")}</div>}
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
        {latest?.err && <div className="rail-error rail-telemetry-state">{t(friendlyError(latest.err))}</div>}
      </div>

      {disks && disks.items.length > 0 && (
        <div className="rail-block">
          <div className="rail-caption">{t("rail.disk")}</div>
          <div className="rail-disks">
            {disks.items.map((disk) => {
              const used = 1 - disk.avail_kb / disk.total_kb;
              const level = levelOf(used);
              return (
                <div className={`disk-item ${level}`} key={`${disk.fs}:${disk.mount}`}>
                  <div className="disk-row">
                    <span className="disk-path" title={disk.fs}>
                      <span className="disk-head">{mountHead(disk.mount)}</span>
                      <span className="disk-tail">{mountTail(disk.mount)}</span>
                    </span>
                    <span className="disk-val">
                      {formatKb(disk.avail_kb)}/{formatKb(disk.total_kb)}
                    </span>
                  </div>
                  <div className="disk-bar">
                    <i style={{ width: `${Math.max(0, Math.min(100, used * 100)).toFixed(1)}%` }} />
                  </div>
                </div>
              );
            })}
          </div>
          {disks.omitted > 0 && (
            <div className="disk-more">{t("rail.disk.more", disks.omitted)}</div>
          )}
        </div>
      )}
    </>
  );
}
