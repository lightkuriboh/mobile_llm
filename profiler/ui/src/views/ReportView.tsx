import { useEffect, useState } from "react";
import { openTraceInPerfettoUi, profilerApi } from "../api/client";
import { MultiTrackChart } from "../components/MultiTrackChart";
import { SortableTable } from "../components/SortableTable";
import type { ItemExecution, MetricSummary, RunRecord } from "../types/profiler";

interface ReportViewProps {
  runs: RunRecord[];
  selectedRunId: string | null;
  onSelectRun: (runId: string) => void;
}

export function ReportView({ runs, selectedRunId, onSelectRun }: ReportViewProps) {
  const [detail, setDetail] = useState<RunRecord | null>(null);
  const [selectedItemIdx, setSelectedItemIdx] = useState(0);
  const [perfettoNotice, setPerfettoNotice] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);

  const activeId = selectedRunId || runs[0]?.id || null;

  useEffect(() => {
    if (!activeId) {
      setDetail(null);
      return;
    }
    setLoading(true);
    profilerApi
      .runDetail(activeId)
      .then((r) => {
        setDetail(r);
        const firstMeasured = r.items.findIndex((it) => !it.is_warmup);
        setSelectedItemIdx(firstMeasured >= 0 ? firstMeasured : 0);
      })
      .finally(() => setLoading(false));
  }, [activeId]);

  const handleOpenPerfetto = async (traceId: string, startSec?: number, endSec?: number) => {
    setPerfettoNotice("Streaming local trace bytes to Perfetto UI (zero cloud upload)…");
    try {
      const msg = await openTraceInPerfettoUi(
        traceId,
        `${detail?.cell_label ?? "Mobile LLM Trace"} (${traceId})`,
        startSec,
        endSec
      );
      setPerfettoNotice(msg);
    } catch (err) {
      setPerfettoNotice(String(err));
    }
  };

  if (runs.length === 0) {
    return (
      <div className="card" style={{ textAlign: "center", padding: 36, color: "var(--text-muted)" }}>
        No profiling runs recorded yet. Launch an experiment from the <strong>Matrix Builder</strong>{" "}
        tab to generate reports and Perfetto traces.
      </div>
    );
  }

  const statRows: Array<{ metric: string; summary: MetricSummary }> = detail
    ? Object.entries(detail.summary_stats).map(([metric, summary]) => ({ metric, summary }))
    : [];
  const activeItem: ItemExecution | undefined = detail?.items[selectedItemIdx];

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 14 }}>
      <div className="page-header" style={{ marginBottom: 0 }}>
        <div>
          <h1>Run Report & Perfetto Trace Explorer</h1>
          <p>
            Full hardware, software, accelerator, and config provenance paired with percentile
            statistics, synchronized telemetry, and one-click Perfetto UI deep-linking.
          </p>
        </div>
        <div className="actions-row">
          <select
            aria-label="Select recorded run"
            className="select"
            style={{ width: 340 }}
            value={activeId || ""}
            onChange={(e) => onSelectRun(e.target.value)}
          >
            {runs.map((r) => (
              <option key={r.id} value={r.id}>
                [{r.status.toUpperCase()}] {r.cell_label}
              </option>
            ))}
          </select>
          {detail && (
            <>
              <a className="btn sm" href={profilerApi.exportUrl(detail.id, "markdown")} download>
                Export MD
              </a>
              <a className="btn sm" href={profilerApi.exportUrl(detail.id, "csv")} download>
                Export CSV
              </a>
              <a className="btn sm" href={profilerApi.exportUrl(detail.id, "bundle")} download>
                Export .mllmrun.zip
              </a>
            </>
          )}
        </div>
      </div>

      {perfettoNotice && (
        <div className="alert ok" style={{ display: "flex", justifyContent: "space-between" }}>
          <span>{perfettoNotice}</span>
          <button type="button" className="btn sm" onClick={() => setPerfettoNotice(null)}>
            Dismiss
          </button>
        </div>
      )}

      {loading || !detail ? (
        <div className="card">Loading run provenance and telemetry…</div>
      ) : (
        <>
          {/* Provenance Snapshot */}
          <div className="card">
            <div className="card-title">
              <span>Provenance Snapshot — {detail.cell_label}</span>
              <div className="actions-row">
                <span className="badge accent mono">harness: {detail.config.harness.mode}</span>
                <span className="badge mono">
                  {detail.config.engine} · {(detail.actual_backend || detail.config.backend).toUpperCase()}
                </span>
                <span className="badge purple mono">Perfetto: {detail.config.perfetto.preset}</span>
                <span className={`badge ${detail.status === "complete" ? "ok" : detail.status === "oom_killed" ? "err" : "warn"}`}>
                  {detail.status.toUpperCase()}
                </span>
              </div>
            </div>
            <div className="grid-3" style={{ fontSize: 12 }}>
              <div>
                <div style={{ fontWeight: 700, marginBottom: 4 }}>Attached Hardware</div>
                <div>{detail.device_snapshot.model} ({detail.device_snapshot.serial})</div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  SoC: {detail.device_snapshot.soc} · {detail.device_snapshot.cpu_cores} cores
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  GPU: {detail.device_snapshot.gpu_renderer} (Vulkan {detail.device_snapshot.vulkan_version})
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  NPU: {detail.device_snapshot.npu_info} · RAM {(detail.device_snapshot.total_ram_mb / 1024).toFixed(1)} GB
                </div>
              </div>
              <div>
                <div style={{ fontWeight: 700, marginBottom: 4 }}>Software & Engine Versions</div>
                <div className="mono">
                  {detail.software_snapshot.os_version} (API {detail.software_snapshot.sdk_int})
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  Kernel: {detail.software_snapshot.kernel_version} · SELinux: {detail.software_snapshot.selinux_mode}
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  Engine: {detail.software_snapshot.engine_versions[detail.config.engine] || detail.software_snapshot.harness_version}
                </div>
              </div>
              <div>
                <div style={{ fontWeight: 700, marginBottom: 4 }}>Model, Config & Dataset</div>
                <div>
                  {detail.model_artifact.label} ({detail.model_artifact.quant})
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  ctx={detail.config.context_window} · out={detail.config.max_output_tokens} · thr=
                  {detail.config.threads || "auto"} · KV={detail.config.kv_cache_type.toUpperCase()} ·
                  spec={detail.config.speculative_mode}
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  Dataset: {detail.dataset_name} ({detail.dataset_sha256.slice(0, 10)}) · P0 Valid:{" "}
                  {detail.validation_pass_rate_pct !== null
                    ? `${detail.validation_pass_rate_pct.toFixed(1)}%`
                    : "N/A"}
                </div>
              </div>
            </div>
            {detail.drift_warnings.length > 0 && (
              <div className="alert warn" style={{ marginTop: 10, marginBottom: 0 }}>
                <strong>Environment & Drift Warnings:</strong>
                <ul style={{ margin: "4px 0 0", paddingLeft: 18 }}>
                  {detail.drift_warnings.map((w, i) => (
                    <li key={i}>{w}</li>
                  ))}
                </ul>
              </div>
            )}
          </div>

          {/* KPI Strip */}
          <div className="kpi-strip">
            <div className="kpi-card">
              <div className="kpi-label">Decode Throughput</div>
              <div className="kpi-value mono">
                {detail.summary_stats.tokens_per_second
                  ? `${detail.summary_stats.tokens_per_second.mean.toFixed(2)} tok/s`
                  : "—"}
              </div>
              <div className="kpi-sub mono">
                P50 {detail.summary_stats.tokens_per_second?.p50.toFixed(2) ?? "—"} · CV{" "}
                {detail.summary_stats.tokens_per_second?.cv_pct.toFixed(1) ?? "—"}%
              </div>
            </div>
            <div className="kpi-card">
              <div className="kpi-label">App TTFT</div>
              <div className="kpi-value mono">
                {detail.summary_stats.ttft_ms
                  ? `${detail.summary_stats.ttft_ms.mean.toFixed(0)} ms`
                  : "—"}
              </div>
              <div className="kpi-sub mono">
                P95 {detail.summary_stats.ttft_ms?.p95.toFixed(0) ?? "—"} ms
              </div>
            </div>
            <div className="kpi-card">
              <div className="kpi-label">ITL P95 / P99</div>
              <div className="kpi-value mono">
                {detail.summary_stats.itl_p95_ms
                  ? `${detail.summary_stats.itl_p95_ms.mean.toFixed(1)} ms`
                  : "—"}
              </div>
              <div className="kpi-sub mono">
                P99 {detail.summary_stats.itl_p99_ms?.mean.toFixed(1) ?? "—"} ms
              </div>
            </div>
            <div className="kpi-card">
              <div className="kpi-label">Peak RSS / PSS</div>
              <div className="kpi-value mono">
                {detail.summary_stats.peak_rss_mb
                  ? `${detail.summary_stats.peak_rss_mb.max.toFixed(0)} MB`
                  : "—"}
              </div>
              <div className="kpi-sub mono">
                PSS {detail.summary_stats.peak_pss_mb?.max.toFixed(0) ?? "—"} MB
              </div>
            </div>
            <div className="kpi-card">
              <div className="kpi-label">Thermal / Energy</div>
              <div className="kpi-value mono">
                {detail.summary_stats.peak_temp_c
                  ? `${detail.summary_stats.peak_temp_c.max.toFixed(1)}°C`
                  : "—"}
              </div>
              <div className="kpi-sub mono">
                {detail.summary_stats.energy_mj_per_tok
                  ? `${detail.summary_stats.energy_mj_per_tok.mean.toFixed(0)} mJ/tok`
                  : "—"}
              </div>
            </div>
          </div>

          {/* Synchronized Multi-Track Chart */}
          {activeItem && (
            <div className="card">
              <div className="card-title">
                <span>Synchronized System Health, ITL & Perfetto Timeline</span>
                <select
                  aria-label="Select item timeline"
                  className="select"
                  style={{ width: 320 }}
                  value={selectedItemIdx}
                  onChange={(e) => setSelectedItemIdx(Number(e.target.value))}
                >
                  {detail.items.map((it, i) => (
                    <option key={it.id} value={i}>
                      #{i + 1} {it.is_warmup ? "[WARMUP] " : ""}
                      {it.dataset_item_id} (T{it.turn_index + 1}, Iter {it.iteration}) ·{" "}
                      {it.metrics.tokens_per_second?.toFixed(1) ?? it.status} tok/s
                      {it.trace ? " · [Perfetto]" : ""}
                    </option>
                  ))}
                </select>
              </div>
              <MultiTrackChart item={activeItem} onOpenPerfetto={handleOpenPerfetto} />
            </div>
          )}

          {/* Percentile Summary Table */}
          {statRows.length > 0 && (
            <div className="card">
              <SortableTable
                caption="Statistical Summary Across Measured Items"
                rows={statRows}
                rowKey={(r) => r.metric}
                columns={[
                  {
                    key: "metric",
                    label: "Metric",
                    sortValue: (r) => r.metric,
                    render: (r) => <span className="mono">{r.metric}</span>,
                  },
                  {
                    key: "count",
                    label: "N",
                    numeric: true,
                    sortValue: (r) => r.summary.count,
                    render: (r) => r.summary.count,
                  },
                  {
                    key: "mean",
                    label: "Mean",
                    numeric: true,
                    sortValue: (r) => r.summary.mean,
                    render: (r) => r.summary.mean.toFixed(2),
                  },
                  {
                    key: "std",
                    label: "Std",
                    numeric: true,
                    sortValue: (r) => r.summary.std,
                    render: (r) => r.summary.std.toFixed(2),
                  },
                  {
                    key: "cv",
                    label: "CV%",
                    numeric: true,
                    sortValue: (r) => r.summary.cv_pct,
                    render: (r) => `${r.summary.cv_pct.toFixed(1)}%`,
                  },
                  {
                    key: "p50",
                    label: "P50",
                    numeric: true,
                    sortValue: (r) => r.summary.p50,
                    render: (r) => r.summary.p50.toFixed(2),
                  },
                  {
                    key: "p90",
                    label: "P90",
                    numeric: true,
                    sortValue: (r) => r.summary.p90,
                    render: (r) => r.summary.p90.toFixed(2),
                  },
                  {
                    key: "p95",
                    label: "P95",
                    numeric: true,
                    sortValue: (r) => r.summary.p95,
                    render: (r) => r.summary.p95.toFixed(2),
                  },
                  {
                    key: "p99",
                    label: "P99",
                    numeric: true,
                    sortValue: (r) => r.summary.p99,
                    render: (r) => r.summary.p99.toFixed(2),
                  },
                ]}
              />
            </div>
          )}

          {/* Per-Item Execution Drill-Down */}
          <div className="card">
            <SortableTable
              caption={`Per-Item / Per-Turn Executions (${detail.items.length}) — click any row to load its timeline`}
              rows={detail.items}
              rowKey={(it) => it.id}
              onRowClick={(it) => {
                const idx = detail.items.findIndex((x) => x.id === it.id);
                if (idx >= 0) setSelectedItemIdx(idx);
              }}
              columns={[
                {
                  key: "item",
                  label: "Item / Turn",
                  sortValue: (it) => `${it.dataset_item_id}_${it.turn_index}_${it.iteration}`,
                  render: (it) => (
                    <div>
                      <strong className="mono">{it.dataset_item_id}</strong>{" "}
                      <span className="badge mono">
                        T{it.turn_index + 1} · {it.is_warmup ? "Warmup" : `Iter ${it.iteration}`}
                      </span>
                      <div style={{ fontSize: 11.5, color: "var(--text-muted)", maxWidth: 280, overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
                        {it.output_text || it.error_message || it.prompt_preview}
                      </div>
                    </div>
                  ),
                },
                {
                  key: "status",
                  label: "Status",
                  sortValue: (it) => it.status,
                  render: (it) => (
                    <span className={`badge ${it.status === "complete" ? "ok" : "err"}`}>
                      {it.status}
                    </span>
                  ),
                },
                {
                  key: "ttft",
                  label: "TTFT (ms)",
                  numeric: true,
                  sortValue: (it) => it.metrics.ttft_ms ?? -1,
                  render: (it) => it.metrics.ttft_ms?.toFixed(0) ?? "—",
                },
                {
                  key: "tps",
                  label: "Decode (tok/s)",
                  numeric: true,
                  sortValue: (it) => it.metrics.tokens_per_second ?? -1,
                  render: (it) => it.metrics.tokens_per_second?.toFixed(2) ?? "—",
                },
                {
                  key: "kv",
                  label: "KV Hit",
                  numeric: true,
                  sortValue: (it) => it.metrics.cached_prompt_tokens ?? 0,
                  render: (it) =>
                    it.metrics.cached_prompt_tokens
                      ? `${it.metrics.cached_prompt_tokens} (${it.metrics.kv_hit_pct?.toFixed(0)}%)`
                      : "0",
                },
                {
                  key: "rss",
                  label: "Peak RSS",
                  numeric: true,
                  sortValue: (it) => it.metrics.peak_rss_mb ?? 0,
                  render: (it) =>
                    it.metrics.peak_rss_mb ? `${it.metrics.peak_rss_mb.toFixed(0)} MB` : "—",
                },
                {
                  key: "validators",
                  label: "P0 Checks / Perfetto",
                  sortable: false,
                  render: (it) => (
                    <div className="actions-row">
                      {it.evaluations.map((ev, idx) => (
                        <span key={idx} className={`badge ${ev.passed ? "ok" : "err"}`}>
                          {ev.metric_name}: {ev.passed ? "PASS" : "FAIL"}
                        </span>
                      ))}
                      {it.trace && (
                        <button
                          type="button"
                          className="btn sm perfetto"
                          onClick={(e) => {
                            e.stopPropagation();
                            handleOpenPerfetto(it.trace!.id);
                          }}
                        >
                          Perfetto ↗
                        </button>
                      )}
                    </div>
                  ),
                },
              ]}
            />
          </div>
        </>
      )}
    </div>
  );
}
