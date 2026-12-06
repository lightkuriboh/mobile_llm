import { useEffect, useState } from "react";
import { profilerApi } from "../api/client";
import type { ComparisonReport, RunRecord } from "../types/profiler";

interface CompareViewProps {
  runs: RunRecord[];
}

export function CompareView({ runs }: CompareViewProps) {
  const completedRuns = runs.filter((r) => r.status === "complete" || r.status === "partial");
  const [selectedIds, setSelectedIds] = useState<string[]>([]);
  const [report, setReport] = useState<ComparisonReport | null>(null);
  const [paretoX, setParetoX] = useState<"peak_rss_mb" | "energy_mj_per_tok">("peak_rss_mb");
  const [err, setErr] = useState<string | null>(null);

  useEffect(() => {
    if (selectedIds.length === 0 && completedRuns.length >= 2) {
      setSelectedIds(completedRuns.slice(0, Math.min(4, completedRuns.length)).map((r) => r.id));
    }
  }, [completedRuns.length]);

  useEffect(() => {
    if (selectedIds.length < 2) {
      setReport(null);
      return;
    }
    setErr(null);
    profilerApi
      .compare(selectedIds)
      .then(setReport)
      .catch((e) => setErr(String(e)));
  }, [selectedIds.join(",")]);

  const toggleRun = (id: string) => {
    setSelectedIds((prev) =>
      prev.includes(id) ? prev.filter((x) => x !== id) : [...prev, id]
    );
  };

  const runById = new Map(runs.map((r) => [r.id, r]));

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
                          {row.values[rid]}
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
                    const baseMean = report.metric_table[metric][report.baseline_run_id]?.mean;
                    return (
                      <tr key={metric}>
                        <th scope="row" className="mono">
                          {metric}
                        </th>
                        <td className="num">{baseMean !== undefined ? baseMean.toFixed(2) : "—"}</td>
                        {report.run_ids.slice(1).map((rid) => {
                          const d = report.deltas_vs_baseline[rid]?.find((x) => x.metric === metric);
                          if (!d || d.candidate_mean === null) {
                            return (
                              <td key={rid} className="num">
                                —
                              </td>
                            );
                          }
                          const cls =
                            d.verdict === "improved"
                              ? "ok"
                              : d.verdict === "regressed"
                                ? "err"
                                : "";
                          return (
                            <td key={rid} className="num">
                              <div>{d.candidate_mean.toFixed(2)}</div>
                              <div style={{ fontSize: 11 }}>
                                <span className={`badge ${cls}`}>
                                  {d.delta_pct !== null
                                    ? `${d.delta_pct >= 0 ? "+" : ""}${d.delta_pct.toFixed(1)}%`
                                    : "—"}{" "}
                                  ({d.ratio !== null ? `${d.ratio.toFixed(2)}×` : "—"})
                                </span>
                                {d.p_value !== null && (
                                  <span style={{ marginInlineStart: 4, color: "var(--text-muted)" }}>
                                    p={d.p_value.toFixed(3)}
                                  </span>
                                )}
                              </div>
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
  const valid = points.filter((p) => p.tokens_per_second !== null && p[xKey] !== null);
  if (valid.length === 0) {
    return <div style={{ color: "var(--text-muted)" }}>Insufficient points for Pareto plot.</div>;
  }
  const w = 740;
  const h = 230;
  const padL = 56;
  const padB = 34;
  const padT = 16;
  const padR = 24;
  const maxX = Math.max(...valid.map((p) => p[xKey]!)) * 1.15;
  const maxY = Math.max(...valid.map((p) => p.tokens_per_second!)) * 1.15;
  const palette = ["var(--accent)", "var(--purple)", "var(--ok)", "var(--orange)", "var(--teal)"];

  return (
    <svg viewBox={`0 0 ${w} ${h}`} style={{ width: "100%", height: "auto", display: "block" }}>
      {[0, 0.5, 1].map((f) => {
        const y = padT + (h - padT - padB) * (1 - f);
        return (
          <g key={f}>
            <line x1={padL} y1={y} x2={w - padR} y2={y} stroke="var(--border)" strokeDasharray="3 3" />
            <text x={padL - 8} y={y + 4} textAnchor="end" fontSize="10.5" fill="var(--text-muted)" className="mono">
              {(maxY * f).toFixed(0)} tok/s
            </text>
          </g>
        );
      })}
      <text x={(padL + w - padR) / 2} y={h - 6} textAnchor="middle" fontSize="11" fill="var(--text-muted)">
        {xKey === "peak_rss_mb" ? "Peak RSS Memory (MB) — Lower is better ←" : "Energy per Token (mJ/tok) — Lower is better ←"}
      </text>
      {valid.map((p, idx) => {
        const cx = padL + (p[xKey]! / maxX) * (w - padL - padR);
        const cy = padT + (1 - p.tokens_per_second! / maxY) * (h - padT - padB);
        const col = palette[idx % palette.length];
        return (
          <g key={p.run_id}>
            <circle cx={cx} cy={cy} r={6.5} fill={col} stroke="var(--bg-surface)" strokeWidth={2} />
            <text x={cx + 9} y={cy + 4} fontSize="11" fill="var(--text-primary)">
              {p.device} · {p.harness_mode}/{p.backend} ({p.tokens_per_second?.toFixed(1)} tok/s)
            </text>
          </g>
        );
      })}
    </svg>
  );
}
