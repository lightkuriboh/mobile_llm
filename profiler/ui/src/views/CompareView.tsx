import { useEffect, useMemo, useState } from "react";
import { profilerApi } from "../api/client";
import type { ComparisonReport, RunRecord } from "../types/profiler";

interface CompareViewProps {
  runs: RunRecord[];
}

export function CompareView({ runs }: CompareViewProps) {
  const completedRuns = useMemo(
    () => runs.filter((r) => r.status === "complete" || r.status === "partial"),
    [runs]
  );
  const [selectedIds, setSelectedIds] = useState<string[]>([]);
  const [report, setReport] = useState<ComparisonReport | null>(null);
  const [paretoX, setParetoX] = useState<"peak_rss_mb" | "energy_mj_per_tok">("peak_rss_mb");
  const [err, setErr] = useState<string | null>(null);

  useEffect(() => {
    const validIds = new Set(completedRuns.map((r) => r.id));
    setSelectedIds((prev) => {
      const pruned = prev.filter((id) => validIds.has(id));
      if (pruned.length > 0) {
        return pruned.length === prev.length ? prev : pruned;
      }
      if (completedRuns.length >= 2) {
        return completedRuns.slice(0, Math.min(4, completedRuns.length)).map((r) => r.id);
      }
      return [];
    });
  }, [completedRuns]);

  const selectedKey = selectedIds.join(",");

  useEffect(() => {
    if (selectedIds.length < 2) {
      setReport(null);
      setErr(null);
      return;
    }
    const controller = new AbortController();
    setErr(null);
    profilerApi
      .compare(selectedIds, controller.signal)
      .then((res) => {
        if (!controller.signal.aborted) {
          setReport(res);
        }
      })
      .catch((e) => {
        if (!controller.signal.aborted) {
          setReport(null);
          setErr(String(e));
        }
      });
    return () => controller.abort();
  }, [selectedKey]);

  const toggleRun = (id: string) => {
    setSelectedIds((prev) =>
      prev.includes(id) ? prev.filter((x) => x !== id) : [...prev, id]
    );
  };

  const runById = useMemo(() => new Map(runs.map((r) => [r.id, r])), [runs]);

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 14 }}>
      <div className="page-header" style={{ marginBottom: 0 }}>
        <div>
          <h1>Cross-Device & App-vs-Native Comparison Lab</h1>
          <p>
            Select 2 or more runs to compare HW/SW/Config diffs, speedup ratios, Welch&apos;s t-test
            significance, and Speed vs. Memory / Energy Pareto frontiers.
          </p>
        </div>
      </div>

      <div className="card">
        <div className="card-title">
          <span>Select Runs to Compare (First selected = Baseline)</span>
          <span className="badge mono">{selectedIds.length} selected</span>
        </div>
        {completedRuns.length < 2 ? (
          <div style={{ color: "var(--text-muted)" }}>
            Run at least 2 completed configurations to enable side-by-side comparison.
          </div>
        ) : (
          <div style={{ display: "flex", flexWrap: "wrap", gap: 8 }}>
            {completedRuns.map((r) => {
              const active = selectedIds.includes(r.id);
              const isBase = selectedIds[0] === r.id;
              return (
                <button
                  key={r.id}
                  type="button"
                  className={active ? "btn sm primary" : "btn sm"}
                  onClick={() => toggleRun(r.id)}
                >
                  {isBase ? "[BASE] " : ""}
                  {r.cell_label}
                </button>
              );
            })}
          </div>
        )}
      </div>

      {err && <div className="alert err">{err}</div>}

      {report && (
        <>
          {/* Provenance Diff Matrix */}
          <div className="card">
            <div className="card-title">Provenance & Configuration Diff Matrix</div>
            <div className="table-wrapper">
              <table className="data-table">
                <thead>
                  <tr>
                    <th scope="col">Attribute</th>
                    {report.run_ids.map((rid, idx) => (
                      <th key={rid} scope="col">
                        {idx === 0 ? "Baseline: " : ""}
                        {runById.get(rid)?.cell_label ?? rid}
                      </th>
                    ))}
                  </tr>
                </thead>
                <tbody>
                  {report.provenance_diffs.map((row) => (
                    <tr
                      key={row.field}
                      style={
                        row.differs
                          ? { background: "color-mix(in srgb, var(--warn) 10%, transparent)" }
                          : undefined
                      }
                    >
                      <th scope="row">
                        {row.field}{" "}
                        {row.differs && (
                          <span className="badge warn" style={{ marginInlineStart: 6 }}>
                            DIFF
                          </span>
                        )}
                      </th>
                      {report.run_ids.map((rid) => (
                        <td key={rid} className="mono">
                          {row.values[rid] ?? "—"}
                        </td>
                      ))}
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>

          {/* Metric Deltas vs Baseline */}
          <div className="card">
            <div className="card-title">Performance Deltas vs. Baseline (Mean · Ratio · Welch p-value)</div>
            <div className="table-wrapper">
              <table className="data-table">
                <thead>
                  <tr>
                    <th scope="col">Metric</th>
                    <th scope="col" className="num">
                      Baseline Mean
                    </th>
                    {report.run_ids.slice(1).map((rid) => (
                      <th key={rid} scope="col" className="num">
                        {runById.get(rid)?.cell_label ?? rid}
                      </th>
                    ))}
                  </tr>
                </thead>
                <tbody>
                  {Object.keys(report.metric_table).map((metric) => {
                    const baseMean = report.metric_table[metric]?.[report.baseline_run_id]?.mean;
                    return (
                      <tr key={metric}>
                        <th scope="row" className="mono">
                          {metric}
                        </th>
                        <td className="num">
                          {typeof baseMean === "number" && Number.isFinite(baseMean)
                            ? baseMean.toFixed(2)
                            : "—"}
                        </td>
                        {report.run_ids.slice(1).map((rid) => {
                          const d = report.deltas_vs_baseline[rid]?.find((x) => x.metric === metric);
                          const candMean =
                            d?.candidate_mean ?? report.metric_table[metric]?.[rid]?.mean ?? null;
                          if (candMean === null || !Number.isFinite(candMean)) {
                            return (
                              <td key={rid} className="num">
                                —
                              </td>
                            );
                          }
                          const cls =
                            d?.verdict === "improved"
                              ? "ok"
                              : d?.verdict === "regressed"
                                ? "err"
                                : "";
                          return (
                            <td key={rid} className="num">
                              <div>{candMean.toFixed(2)}</div>
                              {d && (d.delta_pct !== null || d.p_value !== null) && (
                                <div style={{ fontSize: 11 }}>
                                  <span
                                    className={`badge ${cls}`}
                                    style={
                                      d.p_value !== null && !d.significant
                                        ? { opacity: 0.7 }
                                        : undefined
                                    }
                                  >
                                    {d.delta_pct !== null
                                      ? `${d.delta_pct >= 0 ? "+" : ""}${d.delta_pct.toFixed(1)}%`
                                      : "—"}{" "}
                                    ({d.ratio !== null ? `${d.ratio.toFixed(2)}×` : "—"})
                                    {d.significant ? " *" : ""}
                                  </span>
                                  {d.p_value !== null && (
                                    <span
                                      style={{
                                        marginInlineStart: 4,
                                        color: d.significant
                                          ? "var(--text-primary)"
                                          : "var(--text-muted)",
                                        fontWeight: d.significant ? 600 : 400,
                                      }}
                                    >
                                      p={d.p_value.toFixed(3)}
                                      {d.significant ? " (sig)" : " (ns)"}
                                    </span>
                                  )}
                                </div>
                              )}
                            </td>
                          );
                        })}
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          </div>

          {/* Pareto Frontier Scatter Plot */}
          <div className="card">
            <div className="card-title">
              <span>Pareto Frontier (Decode Tok/s vs. Resource Cost)</span>
              <div className="actions-row">
                <button
                  type="button"
                  className={paretoX === "peak_rss_mb" ? "btn sm primary" : "btn sm"}
                  onClick={() => setParetoX("peak_rss_mb")}
                >
                  X: Peak RSS (MB)
                </button>
                <button
                  type="button"
                  className={paretoX === "energy_mj_per_tok" ? "btn sm primary" : "btn sm"}
                  onClick={() => setParetoX("energy_mj_per_tok")}
                >
                  X: Energy (mJ/tok)
                </button>
              </div>
            </div>
            <ParetoChart points={report.pareto_points} xKey={paretoX} />
          </div>
        </>
      )}
    </div>
  );
}

function ParetoChart({
  points,
  xKey,
}: {
  points: ComparisonReport["pareto_points"];
  xKey: "peak_rss_mb" | "energy_mj_per_tok";
}) {
  const valid = points.filter(
    (p) =>
      typeof p.tokens_per_second === "number" &&
      Number.isFinite(p.tokens_per_second) &&
      typeof p[xKey] === "number" &&
      Number.isFinite(p[xKey]!)
  );
  if (valid.length === 0) {
    return <div style={{ color: "var(--text-muted)" }}>Insufficient points for Pareto plot.</div>;
  }
  const w = 740;
  const h = 240;
  const padL = 56;
  const padB = 42;
  const padT = 16;
  const padR = 24;
  let rawMaxX = 0;
  let rawMaxY = 0;
  for (const p of valid) {
    if (p[xKey]! > rawMaxX) rawMaxX = p[xKey]!;
    if (p.tokens_per_second! > rawMaxY) rawMaxY = p.tokens_per_second!;
  }
  const maxX = Math.max(1e-6, rawMaxX * 1.15);
  const maxY = Math.max(1e-6, rawMaxY * 1.15);
  const plotW = w - padL - padR;
  const plotH = h - padT - padB;
  const palette = ["var(--accent)", "var(--purple)", "var(--ok)", "var(--orange)", "var(--teal)"];

  return (
    <svg viewBox={`0 0 ${w} ${h}`} style={{ width: "100%", height: "auto", display: "block" }}>
      {[0, 0.5, 1].map((f) => {
        const y = padT + plotH * (1 - f);
        return (
          <g key={`y-${f}`}>
            <line x1={padL} y1={y} x2={w - padR} y2={y} stroke="var(--border)" strokeDasharray="3 3" />
            <text x={padL - 8} y={y + 4} textAnchor="end" fontSize="10.5" fill="var(--text-muted)" className="mono">
              {(maxY * f).toFixed(rawMaxY < 10 ? 1 : 0)} tok/s
            </text>
          </g>
        );
      })}
      {[0, 0.5, 1].map((f) => {
        const x = padL + plotW * f;
        return (
          <text
            key={`x-${f}`}
            x={x}
            y={padT + plotH + 14}
            textAnchor={f === 0 ? "start" : f === 1 ? "end" : "middle"}
            fontSize="10"
            fill="var(--text-muted)"
            className="mono"
          >
            {(maxX * f).toFixed(0)}
          </text>
        );
      })}
      <text x={padL + plotW / 2} y={h - 6} textAnchor="middle" fontSize="11" fill="var(--text-muted)">
        {xKey === "peak_rss_mb"
          ? "Peak RSS Memory (MB) — Lower is better ←"
          : "Energy per Token (mJ/tok) — Lower is better ←"}
      </text>
      {valid.map((p, idx) => {
        const cx = padL + Math.max(0, Math.min(1, p[xKey]! / maxX)) * plotW;
        const cy = padT + (1 - Math.max(0, Math.min(1, p.tokens_per_second! / maxY))) * plotH;
        const col = palette[idx % palette.length];
        const anchorEnd = cx > padL + plotW * 0.62;
        return (
          <g key={p.run_id}>
            <circle cx={cx} cy={cy} r={6.5} fill={col} stroke="var(--bg-surface)" strokeWidth={2} />
            <text
              x={anchorEnd ? cx - 9 : cx + 9}
              y={cy + 4}
              textAnchor={anchorEnd ? "end" : "start"}
              fontSize="11"
              fill="var(--text-primary)"
            >
              {p.device} · {p.harness_mode}/{p.backend} ({p.tokens_per_second?.toFixed(1)} tok/s)
            </text>
          </g>
        );
      })}
    </svg>
  );
}
