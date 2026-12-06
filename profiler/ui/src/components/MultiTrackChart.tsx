import { useMemo, useState } from "react";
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
  const width = 820;
  const padL = 56;
  const padR = 16;
  const plotW = width - padL - padR;

  const maxT = useMemo(() => {
    const candidates = [
      item.metrics.elapsed_ms || 1000,
      ...item.health_samples.map((s) => s.t_ms),
      ...item.token_timestamps_ms,
      ...(item.trace?.phase_markers.map((p) => p.end_ms) ?? []),
    ];
    return Math.max(200, ...candidates);
  }, [item]);

  const toX = (tMs: number) => padL + Math.max(0, Math.min(1, tMs / maxT)) * plotW;

  const itlPoints = useMemo<Array<[number, number]>>(() => {
    const pts: Array<[number, number]> = [];
    for (let i = 1; i < item.token_timestamps_ms.length; i++) {
      const dt = Math.max(0, item.token_timestamps_ms[i] - item.token_timestamps_ms[i - 1]);
      pts.push([item.token_timestamps_ms[i], dt]);
    }
    return pts;
  }, [item.token_timestamps_ms]);

  const ramMax = useMemo(() => {
    const vals = item.health_samples.flatMap((s) => [
      s.app_rss_mb,
      s.device_avail_ram_mb ?? 0,
      s.device_total_ram_mb ?? 0,
    ]);
    return Math.max(512, ...vals);
  }, [item.health_samples]);

  const itlMax = useMemo(
    () => Math.max(40, ...itlPoints.map((p) => p[1])) * 1.15,
    [itlPoints]
  );

  const renderTrack = (
    title: string,
    yUnit: string,
    maxY: number,
    seriesList: Series[],
    height = 108
  ) => {
    const padT = 10;
    const padB = 18;
    const plotH = height - padT - padB;
    const toY = (v: number) => padT + (1 - Math.max(0, Math.min(1, v / maxY))) * plotH;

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
            const relX = ((e.clientX - rect.left) / rect.width) * width;
            const frac = Math.max(0, Math.min(1, (relX - padL) / plotW));
            setHoverMs(frac * maxT);
          }}
          onMouseLeave={() => setHoverMs(null)}
        >
          {[0, 0.5, 1].map((f) => {
            const y = padT + plotH * (1 - f);
            const val = maxY * f;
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
            const d = s.points
              .map(([t, v], idx) => `${idx === 0 ? "M" : "L"} ${toX(t).toFixed(1)} ${toY(v).toFixed(1)}`)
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

  const memSeries: Series[] = [
    {
      label: "App RSS",
      color: "var(--accent)",
      points: item.health_samples.map((s) => [s.t_ms, s.app_rss_mb]),
    },
    ...(item.health_samples.some((s) => s.app_pss_mb !== null)
      ? [
          {
            label: "App PSS",
            color: "var(--purple)",
            points: item.health_samples
              .filter((s) => s.app_pss_mb !== null)
              .map((s): [number, number] => [s.t_ms, s.app_pss_mb!]),
          },
        ]
      : []),
    ...(item.health_samples.some((s) => s.device_avail_ram_mb !== null)
      ? [
          {
            label: "Device Free RAM",
            color: "var(--teal)",
            points: item.health_samples
              .filter((s) => s.device_avail_ram_mb !== null)
              .map((s): [number, number] => [s.t_ms, s.device_avail_ram_mb!]),
          },
        ]
      : []),
  ];

  const computeSeries: Series[] = [
    {
      label: "CPU %",
      color: "var(--teal)",
      points: item.health_samples
        .filter((s) => s.cpu_percent !== null)
        .map((s): [number, number] => [s.t_ms, s.cpu_percent!]),
    },
    ...(item.health_samples.some((s) => s.gpu_percent !== null)
      ? [
          {
            label: "GPU %",
            color: "var(--purple)",
            points: item.health_samples
              .filter((s) => s.gpu_percent !== null)
              .map((s): [number, number] => [s.t_ms, s.gpu_percent!]),
          },
        ]
      : []),
    ...(item.health_samples.some((s) => s.tpu_percent !== null)
      ? [
          {
            label: "Pixel TPU %",
            color: "var(--orange)",
            points: item.health_samples
              .filter((s) => s.tpu_percent !== null)
              .map((s): [number, number] => [s.t_ms, s.tpu_percent!]),
          },
        ]
      : []),
  ];

  const tempPowerSeries: Series[] = [
    ...(item.health_samples.some((s) => s.battery_temp_c !== null)
      ? [
          {
            label: "Battery °C",
            color: "var(--warn)",
            points: item.health_samples
              .filter((s) => s.battery_temp_c !== null)
              .map((s): [number, number] => [s.t_ms, s.battery_temp_c!]),
          },
        ]
      : []),
    ...(item.health_samples.some((s) => s.power_w !== null)
      ? [
          {
            label: "Power (W × 10)",
            color: "var(--err)",
            points: item.health_samples
              .filter((s) => s.power_w !== null)
              .map((s): [number, number] => [s.t_ms, (s.power_w ?? 0) * 10]),
          },
        ]
      : []),
  ];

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
          {hoverMs !== null ? `Cursor: ${(hoverMs / 1000).toFixed(2)} s` : `Total: ${(maxT / 1000).toFixed(2)} s`}
        </span>
      </div>

      {itlPoints.length > 0 &&
        renderTrack("Per-Token Inter-Token Latency (ITL / TPOT Spikes)", "ms", itlMax, [
          { label: "ITL (ms)", color: "var(--orange)", points: itlPoints },
        ])}
      {item.health_samples.length > 0 && renderTrack("Memory Over Time", "MB", ramMax, memSeries)}
      {item.health_samples.length > 0 && renderTrack("Compute Utilization", "%", 100, computeSeries)}
      {tempPowerSeries.length > 0 &&
        renderTrack("Thermal (°C) & Power (scaled ×10)", "", 75, tempPowerSeries, 96)}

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
            <strong>Perfetto Phase Slices ({item.trace.preset}) — click a slice to zoom in Perfetto UI</strong>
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
          <div style={{ position: "relative", height: 28, background: "var(--bg-elevated)", borderRadius: 6 }}>
            {item.trace.phase_markers.map((pm) => {
              const leftPct = Math.max(0, Math.min(98, (pm.start_ms / maxT) * 100));
              const widthPct = Math.max(2, Math.min(100 - leftPct, ((pm.end_ms - pm.start_ms) / maxT) * 100));
              const bg = pm.name.includes("load")
                ? "var(--warn)"
                : pm.name.includes("prefill")
                  ? "var(--purple)"
                  : "var(--accent)";
              return (
                <button
                  key={`${pm.name}-${pm.start_ms}`}
                  type="button"
                  title={`${pm.name}: ${pm.start_ms.toFixed(0)}ms → ${pm.end_ms.toFixed(0)}ms (click to zoom in Perfetto)`}
                  onClick={() =>
                    onOpenPerfetto?.(
                      item.trace!.id,
                      1 + pm.start_ms / 1000,
                      1 + pm.end_ms / 1000
                    )
                  }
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
          </div>
        </div>
      )}
    </div>
  );
}
