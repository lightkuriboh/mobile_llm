import { useCallback, useEffect, useMemo, useState } from "react";
import { downloadRunExport, openTraceInPerfettoUi, profilerApi } from "../api/client";
import { MultiTrackChart } from "../components/MultiTrackChart";
import { SortableTable, type SortableColumn } from "../components/SortableTable";
import type { ItemExecution, MetricSummary, RunRecord } from "../types/profiler";

interface ReportViewProps {
  runs: RunRecord[];
  selectedRunId: string | null;
  onSelectRun: (runId: string) => void;
}

interface StatRow {
  metric: string;
  summary: MetricSummary;
}

export function ReportView({ runs, selectedRunId, onSelectRun }: ReportViewProps) {
  const [detail, setDetail] = useState<RunRecord | null>(null);
  const [selectedItemIdx, setSelectedItemIdx] = useState(0);
  const [notice, setNotice] = useState<{ text: string; isError: boolean } | null>(null);
  const [loadErr, setLoadErr] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [exporting, setExporting] = useState<string | null>(null);

  const activeId = selectedRunId || runs[0]?.id || null;

  useEffect(() => {
    if (!activeId) {
      setDetail(null);
      setLoadErr(null);
      setLoading(false);
      return;
    }
    const controller = new AbortController();
    setLoading(true);
    setLoadErr(null);
    profilerApi
      .runDetail(activeId, controller.signal)
      .then((r) => {
        if (controller.signal.aborted) return;
        setDetail(r);
        const firstMeasured = r.items.findIndex((it) => !it.is_warmup);
        setSelectedItemIdx(firstMeasured >= 0 ? firstMeasured : 0);
      })
      .catch((err) => {
        if (controller.signal.aborted) return;
        setDetail(null);
        setLoadErr(`Failed to load run details for ${activeId}: ${String(err)}`);
      })
      .finally(() => {
        if (!controller.signal.aborted) setLoading(false);
      });
    return () => controller.abort();
  }, [activeId]);

  const handleOpenPerfetto = useCallback(
    async (traceId: string, startSec?: number, endSec?: number) => {
      setNotice({
        text: "Streaming local trace bytes to Perfetto UI (zero cloud upload)…",
        isError: false,
      });
      try {
        const msg = await openTraceInPerfettoUi(
          traceId,
          `${detail?.cell_label ?? "Mobile LLM Trace"} (${traceId})`,
          startSec,
          endSec
        );
        setNotice({ text: msg, isError: false });
      } catch (err) {
        setNotice({
          text: err instanceof Error ? err.message : String(err),
          isError: true,
        });
      }
    },
    [detail?.cell_label]
  );

  const handleExport = useCallback(
    async (format: "markdown" | "csv" | "bundle") => {
      if (!detail || exporting) return;
      setExporting(format);
      try {
        await downloadRunExport(detail.id, format);
        setNotice({ text: `Exported ${detail.id} (${format}).`, isError: false });
      } catch (err) {
        setNotice({
          text: err instanceof Error ? err.message : String(err),
          isError: true,
        });
      } finally {
        setExporting(null);
      }
    },
    [detail, exporting]
  );

  const statRows = useMemo<StatRow[]>(
    () =>
      detail
        ? Object.entries(detail.summary_stats).map(([metric, summary]) => ({ metric, summary }))
        : [],
    [detail]
  );

  const statColumns = useMemo<SortableColumn<StatRow>[]>(
    () => [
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
    ],
    []
  );

  const itemColumns = useMemo<SortableColumn<ItemExecution>[]>(
    () => [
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
            <div
              style={{
                fontSize: 11.5,
                color: "var(--text-muted)",
                maxWidth: 280,
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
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
          <span className={`badge ${it.status === "complete" ? "ok" : "err"}`}>{it.status}</span>
        ),
      },
      {
        key: "ttft",
        label: "TTFT (ms)",
        numeric: true,
        sortValue: (it) => it.metrics.ttft_ms ?? null,
        render: (it) =>
          typeof it.metrics.ttft_ms === "number" ? it.metrics.ttft_ms.toFixed(0) : "—",
      },
      {
        key: "tps",
        label: "Decode (tok/s)",
        numeric: true,
        sortValue: (it) => it.metrics.tokens_per_second ?? null,
        render: (it) =>
          typeof it.metrics.tokens_per_second === "number"
            ? it.metrics.tokens_per_second.toFixed(2)
            : "—",
      },
      {
        key: "kv",
        label: "KV Hit",
        numeric: true,
        sortValue: (it) => it.metrics.cached_prompt_tokens ?? null,
        render: (it) => {
          const cached = it.metrics.cached_prompt_tokens;
          if (!cached) return "0";
          const pct =
            typeof it.metrics.kv_hit_pct === "number"
              ? ` (${it.metrics.kv_hit_pct.toFixed(0)}%)`
              : "";
          return `${cached}${pct}`;
        },
      },
      {
        key: "rss",
        label: "Peak RSS",
        numeric: true,
        sortValue: (it) => it.metrics.peak_rss_mb ?? null,
        render: (it) =>
          typeof it.metrics.peak_rss_mb === "number" && it.metrics.peak_rss_mb > 0
            ? `${it.metrics.peak_rss_mb.toFixed(0)} MB`
            : "—",
      },
      {
        key: "validators",
        label: "P0 Checks / Perfetto",
        sortable: false,
        render: (it) => (
          <div className="actions-row">
            {it.evaluations.map((ev, idx) => {
              const cls = ev.passed === true ? "ok" : ev.passed === false ? "err" : "";
              const label =
                ev.passed === true
                  ? "PASS"
                  : ev.passed === false
                    ? "FAIL"
                    : typeof ev.score === "number"
                      ? ev.score.toFixed(2)
                      : "N/A";
              return (
                <span key={`${ev.metric_name}-${idx}`} className={`badge ${cls}`}>
                  {ev.metric_name}: {label}
                </span>
              );
            })}
            {it.trace && (
              <button
                type="button"
                className="btn sm perfetto"
                onClick={(e) => {
                  e.stopPropagation();
                  void handleOpenPerfetto(it.trace!.id);
                }}
              >
                Perfetto ↗
              </button>
            )}
          </div>
        ),
      },
    ],
    [handleOpenPerfetto]
  );

  if (runs.length === 0) {
    return (
      <div className="card" style={{ textAlign: "center", padding: 36, color: "var(--text-muted)" }}>
        No profiling runs recorded yet. Launch an experiment from the <strong>Matrix Builder</strong>{" "}
        tab to generate reports and Perfetto traces.
      </div>
    );
  }

  const activeItem: ItemExecution | undefined = detail?.items[selectedItemIdx];
  const statusBadgeCls =
    detail?.status === "complete"
      ? "ok"
      : detail?.status === "oom_killed" || detail?.status === "failed"
        ? "err"
        : "warn";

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
              <button
                type="button"
                className="btn sm"
                disabled={exporting !== null}
                onClick={() => void handleExport("markdown")}
              >
                Export MD
              </button>
              <button
                type="button"
                className="btn sm"
                disabled={exporting !== null}
                onClick={() => void handleExport("csv")}
              >
                Export CSV
              </button>
              <button
                type="button"
                className="btn sm"
                disabled={exporting !== null}
                onClick={() => void handleExport("bundle")}
              >
                Export .mllmrun.zip
              </button>
            </>
          )}
        </div>
      </div>

      {notice && (
        <div
          className={`alert ${notice.isError ? "err" : "ok"}`}
          style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8 }}
        >
          <span>{notice.text}</span>
          <button type="button" className="btn sm" onClick={() => setNotice(null)}>
            Dismiss
          </button>
        </div>
      )}

      {loadErr ? (
        <div className="alert err">{loadErr}</div>
      ) : loading || !detail ? (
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
                <span className={`badge ${statusBadgeCls}`}>{detail.status.toUpperCase()}</span>
              </div>
            </div>
            <div className="grid-3" style={{ fontSize: 12 }}>
              <div>
                <div style={{ fontWeight: 700, marginBottom: 4 }}>Attached Hardware</div>
                <div>
                  {detail.device_snapshot.model} ({detail.device_snapshot.serial})
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  SoC: {detail.device_snapshot.soc} · {detail.device_snapshot.cpu_cores} cores
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  GPU: {detail.device_snapshot.gpu_renderer} (Vulkan{" "}
                  {detail.device_snapshot.vulkan_version})
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  NPU: {detail.device_snapshot.npu_info} · RAM{" "}
                  {(detail.device_snapshot.total_ram_mb / 1024).toFixed(1)} GB
                </div>
              </div>
              <div>
                <div style={{ fontWeight: 700, marginBottom: 4 }}>Software & Engine Versions</div>
                <div className="mono">
                  {detail.software_snapshot.os_version} (API {detail.software_snapshot.sdk_int})
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  Kernel: {detail.software_snapshot.kernel_version} · SELinux:{" "}
                  {detail.software_snapshot.selinux_mode}
                </div>
                <div className="mono" style={{ color: "var(--text-muted)" }}>
                  Engine:{" "}
                  {detail.software_snapshot.engine_versions[detail.config.engine] ||
                    detail.software_snapshot.harness_version}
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
                      {typeof it.metrics.tokens_per_second === "number"
                        ? `${it.metrics.tokens_per_second.toFixed(1)} tok/s`
                        : it.status}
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
                columns={statColumns}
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
              columns={itemColumns}
            />
          </div>
        </>
      )}
    </div>
  );
}
