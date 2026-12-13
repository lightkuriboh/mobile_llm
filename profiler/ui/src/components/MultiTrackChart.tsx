import { useEffect, useMemo, useRef, useState } from "react";
import type { ItemExecution } from "../types/profiler";

interface MultiTrackChartProps {
  item: ItemExecution;
  onOpenPerfetto?: (traceId: string, startSec?: number, endSec?: number) => void;
}

interface Series {
  label: string;
  color: string;
  points: Array<[number, number]>;
}

function maxFinite(floor: number, values: Iterable<number>): number {
  let m = floor;
  for (const v of values) {
    if (Number.isFinite(v) && v > m) {
      m = v;
    }
  }
  return m;
}

/**
 * Synchronized multi-track SVG chart correlating:
 * 1. Decode ITL (ms) & Rolling Tok/s
 * 2. Memory (App RSS / PSS / Device Free RAM MB)
 * 3. Compute Utilization (CPU / GPU / Pixel TPU %)
 * 4. Thermal (°C) & Power (W)
 * 5. Perfetto Inference Phase Markers (clickable to deep-link zoomed Perfetto UI)
 */
export function MultiTrackChart({ item, onOpenPerfetto }: MultiTrackChartProps) {
  const [hoverMs, setHoverMs] = useState<number | null>(null);
  const rafRef = useRef<number | null>(null);
  const width = 820;
  const padL = 56;
  const padR = 16;
  const plotW = width - padL - padR;

  useEffect(() => {
    return () => {
      if (rafRef.current !== null) {
        window.cancelAnimationFrame(rafRef.current);
      }
    };
  }, []);

  const scheduleHover = (nextMs: number | null) => {
    if (rafRef.current !== null) {
      window.cancelAnimationFrame(rafRef.current);
    }
    rafRef.current = window.requestAnimationFrame(() => {
      rafRef.current = null;
      setHoverMs(nextMs);
    });
  };

  // Older persisted records may store token_timestamps_ms starting after load_ms.
  // Align them onto the shared timeline without double-shifting records already anchored at t=0.
  const tokenOffsetMs = useMemo(() => {
    const loadMs = item.metrics.load_ms ?? 0;
    const firstTok = item.token_timestamps_ms[0];
    if (
      Number.isFinite(loadMs) &&
      loadMs > 0 &&
      typeof firstTok === "number" &&
      Number.isFinite(firstTok) &&
      firstTok < loadMs * 0.9
    ) {
      return loadMs;
    }
    return 0;
  }, [item.metrics.load_ms, item.token_timestamps_ms]);

  const maxT = useMemo(() => {
    let m = 200;
    if (Number.isFinite(item.metrics.elapsed_ms) && item.metrics.elapsed_ms > m) {
      m = item.metrics.elapsed_ms;
    }
    for (const s of item.health_samples) {
      if (Number.isFinite(s.t_ms) && s.t_ms > m) m = s.t_ms;
    }
    for (const ts of item.token_timestamps_ms) {
      const shifted = ts + tokenOffsetMs;
      if (Number.isFinite(shifted) && shifted > m) m = shifted;
    }
    if (item.rolling_tps) {
      for (const p of item.rolling_tps) {
        const shifted = p.t_ms + tokenOffsetMs;
        if (Number.isFinite(shifted) && shifted > m) m = shifted;
      }
    }
    if (item.trace) {
      for (const p of item.trace.phase_markers) {
        if (Number.isFinite(p.end_ms) && p.end_ms > m) m = p.end_ms;
      }
    }
    return m;
  }, [item, tokenOffsetMs]);

  const toX = (tMs: number) => {
    if (!Number.isFinite(tMs) || maxT <= 0) return padL;
    return padL + Math.max(0, Math.min(1, tMs / maxT)) * plotW;
  };

  const itlPoints = useMemo<Array<[number, number]>>(() => {
    const pts: Array<[number, number]> = [];
    for (let i = 1; i < item.token_timestamps_ms.length; i++) {
      const curr = item.token_timestamps_ms[i];
      const prev = item.token_timestamps_ms[i - 1];
      if (!Number.isFinite(curr) || !Number.isFinite(prev)) continue;
      const dt = Math.max(0, curr - prev);
      pts.push([curr + tokenOffsetMs, dt]);
    }
    return pts;
  }, [item.token_timestamps_ms, tokenOffsetMs]);

  const rollingTpsSeries = useMemo<Series[]>(() => {
    if (!item.rolling_tps || item.rolling_tps.length === 0) return [];
    const pts: Array<[number, number]> = [];
    for (const p of item.rolling_tps) {
      if (Number.isFinite(p.t_ms) && Number.isFinite(p.tps)) {
        pts.push([p.t_ms + tokenOffsetMs, p.tps]);
      }
    }
    return pts.length > 0 ? [{ label: "Rolling Tok/s", color: "var(--ok)", points: pts }] : [];
  }, [item.rolling_tps, tokenOffsetMs]);

  const rollingTpsMax = useMemo(() => {
    if (rollingTpsSeries.length === 0) return 10;
    return maxFinite(10, rollingTpsSeries[0].points.map((p) => p[1])) * 1.15;
  }, [rollingTpsSeries]);

  const memSeries = useMemo<Series[]>(() => {
    const out: Series[] = [
      {
        label: "App RSS",
        color: "var(--accent)",
        points: item.health_samples
          .filter((s) => Number.isFinite(s.t_ms) && Number.isFinite(s.app_rss_mb))
          .map((s): [number, number] => [s.t_ms, s.app_rss_mb]),
      },
    ];
    const pssPts = item.health_samples
      .filter((s) => Number.isFinite(s.t_ms) && s.app_pss_mb !== null && Number.isFinite(s.app_pss_mb))
      .map((s): [number, number] => [s.t_ms, s.app_pss_mb!]);
    if (pssPts.length > 0) {
      out.push({ label: "App PSS", color: "var(--purple)", points: pssPts });
    }
    const availPts = item.health_samples
      .filter(
        (s) =>
          Number.isFinite(s.t_ms) &&
          s.device_avail_ram_mb !== null &&
          Number.isFinite(s.device_avail_ram_mb)
      )
      .map((s): [number, number] => [s.t_ms, s.device_avail_ram_mb!]);
    if (availPts.length > 0) {
      out.push({ label: "Device Free RAM", color: "var(--teal)", points: availPts });
    }
    return out;
  }, [item.health_samples]);

  // Scale Y-axis strictly to plotted memory series (excluding unplotted device_total_ram_mb).
  const ramMax = useMemo(() => {
    let m = 512;
    for (const s of memSeries) {
      for (const [, v] of s.points) {
        if (Number.isFinite(v) && v > m) m = v;
      }
    }
    return m * 1.1;
  }, [memSeries]);

  const itlMax = useMemo(
    () => maxFinite(40, itlPoints.map((p) => p[1])) * 1.15,
    [itlPoints]
  );

  const computeSeries = useMemo<Series[]>(() => {
    const out: Series[] = [
      {
        label: "CPU %",
        color: "var(--teal)",
        points: item.health_samples
          .filter((s) => Number.isFinite(s.t_ms) && s.cpu_percent !== null && Number.isFinite(s.cpu_percent))
          .map((s): [number, number] => [s.t_ms, s.cpu_percent!]),
      },
    ];
    const gpuPts = item.health_samples
      .filter((s) => Number.isFinite(s.t_ms) && s.gpu_percent !== null && Number.isFinite(s.gpu_percent))
      .map((s): [number, number] => [s.t_ms, s.gpu_percent!]);
    if (gpuPts.length > 0) {
      out.push({ label: "GPU %", color: "var(--purple)", points: gpuPts });
    }
    const tpuPts = item.health_samples
      .filter((s) => Number.isFinite(s.t_ms) && s.tpu_percent !== null && Number.isFinite(s.tpu_percent))
      .map((s): [number, number] => [s.t_ms, s.tpu_percent!]);
    if (tpuPts.length > 0) {
      out.push({ label: "Pixel TPU %", color: "var(--orange)", points: tpuPts });
    }
    return out;
  }, [item.health_samples]);

  const tempPowerSeries = useMemo<Series[]>(() => {
    const out: Series[] = [];
    const tempPts = item.health_samples
      .filter(
        (s) =>
          Number.isFinite(s.t_ms) &&
          s.battery_temp_c !== null &&
          Number.isFinite(s.battery_temp_c)
      )
      .map((s): [number, number] => [s.t_ms, s.battery_temp_c!]);
    if (tempPts.length > 0) {
      out.push({ label: "Battery °C", color: "var(--warn)", points: tempPts });
    }
    const powerPts = item.health_samples
      .filter((s) => Number.isFinite(s.t_ms) && s.power_w !== null && Number.isFinite(s.power_w))
      .map((s): [number, number] => [s.t_ms, s.power_w! * 10]);
    if (powerPts.length > 0) {
      out.push({ label: "Power (W × 10)", color: "var(--err)", points: powerPts });
    }
    return out;
  }, [item.health_samples]);

  const tempPowerMax = useMemo(() => {
    let m = 75;
    for (const s of tempPowerSeries) {
      for (const [, v] of s.points) {
        if (Number.isFinite(v) && v > m) m = v;
      }
    }
    return m > 75 ? Math.ceil((m * 1.1) / 10) * 10 : 75;
  }, [tempPowerSeries]);

  const traceBaseSec = useMemo<number | null>(() => {
    const sql = item.trace?.extracted_sql_metrics;
    if (!sql) return null;
    if (typeof sql.trace_start_sec === "number" && Number.isFinite(sql.trace_start_sec)) {
      return sql.trace_start_sec;
    }
    if (sql.processor === "synthetic_mock_sql") {
      return 1;
    }
    return null;
  }, [item.trace]);

  const renderTrack = (
    title: string,
    yUnit: string,
    maxY: number,
    seriesList: Series[],
    height = 108
  ) => {
    const safeMaxY = Number.isFinite(maxY) && maxY > 0 ? maxY : 1;
    const padT = 10;
    const padB = 18;
    const plotH = height - padT - padB;
    const toY = (v: number) => {
      if (!Number.isFinite(v)) return padT + plotH;
      return padT + (1 - Math.max(0, Math.min(1, v / safeMaxY))) * plotH;
    };

    return (
      <div
        key={title}
        style={{
          border: "1px solid var(--border)",
          borderRadius: 8,
          padding: "8px 10px 4px",
          background: "var(--bg-canvas)",
        }}
      >
        <div
          style={{
            display: "flex",
            justifyContent: "space-between",
            alignItems: "center",
            flexWrap: "wrap",
            gap: 8,
            marginBottom: 4,
            fontSize: 11.5,
          }}
        >
          <strong>{title}</strong>
          <div style={{ display: "flex", gap: 12, flexWrap: "wrap" }}>
            {seriesList.map((s) => (
              <span key={s.label} style={{ display: "inline-flex", alignItems: "center", gap: 5 }}>
                <span
                  style={{ width: 10, height: 3, background: s.color, display: "inline-block" }}
                />
                <span>{s.label}</span>
              </span>
            ))}
          </div>
        </div>
        <svg
          viewBox={`0 0 ${width} ${height}`}
          style={{ width: "100%", height: "auto", display: "block" }}
          onMouseMove={(e) => {
            const rect = e.currentTarget.getBoundingClientRect();
            if (rect.width <= 0) return;
            const relX = ((e.clientX - rect.left) / rect.width) * width;
            const frac = Math.max(0, Math.min(1, (relX - padL) / plotW));
            scheduleHover(frac * maxT);
          }}
          onMouseLeave={() => scheduleHover(null)}
        >
          {[0, 0.5, 1].map((f) => {
            const y = padT + plotH * (1 - f);
            const val = safeMaxY * f;
            const lbl =
              yUnit === "MB" && val >= 1024
                ? `${(val / 1024).toFixed(1)}G`
                : `${val.toFixed(yUnit === "W" ? 1 : 0)}${yUnit}`;
            return (
              <g key={f}>
                <line
                  x1={padL}
                  y1={y}
                  x2={padL + plotW}
                  y2={y}
                  stroke="var(--border)"
                  strokeDasharray="3 3"
                />
                <text
                  x={padL - 6}
                  y={y + 3}
                  textAnchor="end"
                  fontSize="10"
                  fill="var(--text-muted)"
                  className="mono"
                >
                  {lbl}
                </text>
              </g>
            );
          })}
          {[0, 0.25, 0.5, 0.75, 1].map((f) => (
            <text
              key={f}
              x={padL + plotW * f}
              y={height - 3}
              textAnchor={f === 0 ? "start" : f === 1 ? "end" : "middle"}
              fontSize="10"
              fill="var(--text-muted)"
              className="mono"
            >
              {((maxT * f) / 1000).toFixed(2)}s
            </text>
          ))}
          {seriesList.map((s) => {
            if (s.points.length === 0) return null;
            if (s.points.length === 1) {
              const [t, v] = s.points[0];
              return (
                <circle
                  key={s.label}
                  cx={toX(t)}
                  cy={toY(v)}
                  r={3.5}
                  fill={s.color}
                />
              );
            }
            const d = s.points
              .map(
                ([t, v], idx) => `${idx === 0 ? "M" : "L"} ${toX(t).toFixed(1)} ${toY(v).toFixed(1)}`
              )
              .join(" ");
            return (
              <path
                key={s.label}
                d={d}
                fill="none"
                stroke={s.color}
                strokeWidth="2"
                strokeLinejoin="round"
              />
            );
          })}
          {hoverMs !== null && (
            <line
              x1={toX(hoverMs)}
              y1={padT}
              x2={toX(hoverMs)}
              y2={padT + plotH}
              stroke="var(--accent)"
              strokeWidth="1"
              strokeDasharray="2 2"
            />
          )}
        </svg>
      </div>
    );
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
      <div
        style={{
          display: "flex",
          justifyContent: "space-between",
          alignItems: "center",
          fontSize: 12,
          color: "var(--text-muted)",
        }}
      >
        <span>
          Synchronized Timeline ({item.dataset_item_id} · Turn {item.turn_index + 1} · Iter{" "}
          {item.iteration})
        </span>
        <span className="mono">
          {hoverMs !== null
            ? `Cursor: ${(hoverMs / 1000).toFixed(2)} s`
            : `Total: ${(maxT / 1000).toFixed(2)} s`}
        </span>
      </div>

      {itlPoints.length > 0 &&
        renderTrack("Per-Token Inter-Token Latency (ITL / TPOT Spikes)", "ms", itlMax, [
          { label: "ITL (ms)", color: "var(--orange)", points: itlPoints },
        ])}
      {rollingTpsSeries.length > 0 &&
        renderTrack("Rolling Decode Throughput", "t/s", rollingTpsMax, rollingTpsSeries, 96)}
      {item.health_samples.length > 0 && renderTrack("Memory Over Time", "MB", ramMax, memSeries)}
      {item.health_samples.length > 0 && renderTrack("Compute Utilization", "%", 100, computeSeries)}
      {tempPowerSeries.length > 0 &&
        renderTrack("Thermal (°C) & Power (scaled ×10)", "", tempPowerMax, tempPowerSeries, 96)}

      {item.trace && item.trace.phase_markers.length > 0 && (
        <div
          style={{
            border: "1px solid var(--border)",
            borderRadius: 8,
            padding: "8px 10px",
            background: "var(--bg-canvas)",
          }}
        >
          <div
            style={{
              display: "flex",
              justifyContent: "space-between",
              alignItems: "center",
              marginBottom: 8,
              fontSize: 11.5,
            }}
          >
            <strong>
              Perfetto Phase Slices ({item.trace.preset}) — click a slice to open in Perfetto UI
            </strong>
            {onOpenPerfetto && (
              <button
                type="button"
                className="btn sm perfetto"
                onClick={() => onOpenPerfetto(item.trace!.id)}
              >
                Open Full Trace in Perfetto UI ↗
              </button>
            )}
          </div>
          <div
            style={{
              position: "relative",
              height: 28,
              background: "var(--bg-elevated)",
              borderRadius: 6,
              marginLeft: `${(padL / width) * 100}%`,
              marginRight: `${(padR / width) * 100}%`,
            }}
          >
            {item.trace.phase_markers.map((pm) => {
              const startMs = Number.isFinite(pm.start_ms) ? pm.start_ms : 0;
              const endMs = Number.isFinite(pm.end_ms) ? Math.max(startMs, pm.end_ms) : startMs;
              const leftPct = Math.max(0, Math.min(98, (startMs / maxT) * 100));
              const widthPct = Math.max(
                2,
                Math.min(100 - leftPct, ((endMs - startMs) / maxT) * 100)
              );
              const bg = pm.name.includes("load")
                ? "var(--warn)"
                : pm.name.includes("prefill")
                  ? "var(--purple)"
                  : "var(--accent)";
              return (
                <button
                  key={`${pm.name}-${startMs}`}
                  type="button"
                  title={`${pm.name}: ${startMs.toFixed(0)}ms → ${endMs.toFixed(0)}ms (click to open in Perfetto)`}
                  onClick={() => {
                    if (!onOpenPerfetto) return;
                    if (traceBaseSec !== null) {
                      onOpenPerfetto(
                        item.trace!.id,
                        traceBaseSec + startMs / 1000,
                        traceBaseSec + endMs / 1000
                      );
                    } else {
                      onOpenPerfetto(item.trace!.id);
                    }
                  }}
                  style={{
                    position: "absolute",
                    left: `${leftPct}%`,
                    width: `${widthPct}%`,
                    top: 3,
                    height: 22,
                    border: 0,
                    borderRadius: 4,
                    background: bg,
                    color: "#fff",
                    fontSize: 10.5,
                    fontWeight: 600,
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                    padding: "0 5px",
                    cursor: "pointer",
                  }}
                >
                  {pm.name.replace("mllm_", "")}
                </button>
              );
            })}
            {hoverMs !== null && (
              <div
                aria-hidden="true"
                style={{
                  position: "absolute",
                  top: 0,
                  bottom: 0,
                  left: `${Math.max(0, Math.min(100, (hoverMs / maxT) * 100))}%`,
                  width: 1,
                  background: "var(--accent)",
                  pointerEvents: "none",
                }}
              />
            )}
          </div>
        </div>
      )}
    </div>
  );
}
