"""Report generation, cross-run comparison, diff matrix, and reproducible bundle exports."""

from __future__ import annotations

import csv
import io
import math
import zipfile
from pathlib import Path
from typing import Any

from .models import ComparisonReport, RunRecord
from .stats import compare_metric_lists

_CSV_FORMULA_PREFIXES = ("=", "+", "-", "@", "\t", "\r")


def _safe_csv_cell(value: Any) -> Any:
    if isinstance(value, str) and value.startswith(_CSV_FORMULA_PREFIXES):
        return f"'{value}"
    return value


def _md_cell(value: str) -> str:
    return value.replace("|", "\\|").replace("\r", " ").replace("\n", " ")

COMPARE_METRICS = [
    "tokens_per_second",
    "ttft_ms",
    "engine_ttft_ms",
    "prefill_ms",
    "prefill_tps",
    "itl_p95_ms",
    "itl_p99_ms",
    "elapsed_ms",
    "peak_rss_mb",
    "peak_pss_mb",
    "avg_power_w",
    "energy_mj_per_tok",
    "acceptance_rate_pct",
]


def export_run_markdown(run: RunRecord) -> str:
    dev = run.device_snapshot
    sw = run.software_snapshot
    cfg = run.config
    lines = [
        f"# Run Report — {_md_cell(run.cell_label)}",
        "",
        "## Provenance Snapshot",
        "",
        "| Field | Value |",
        "| --- | --- |",
        f"| **Run ID / Status** | `{_md_cell(run.id)}` · **{run.status.upper()}** |",
        f"| **Device** | {_md_cell(dev.model)} (`{_md_cell(dev.serial)}`, {dev.transport}) · SoC: {_md_cell(dev.soc)} |",
        f"| **CPU / GPU / NPU** | {dev.cpu_cores} cores ({_md_cell(', '.join(dev.cpu_isa) or 'arm64')}) · {_md_cell(dev.gpu_renderer)} (Vulkan {_md_cell(dev.vulkan_version)}) · NPU: {_md_cell(dev.npu_info)} |",
        f"| **Memory** | {dev.total_ram_mb:.0f} MB total ({dev.avail_ram_mb:.0f} MB avail at start) |",
        f"| **OS & Kernel** | {_md_cell(sw.os_version)} (API {sw.sdk_int}) · Kernel `{_md_cell(sw.kernel_version)}` · SELinux: {_md_cell(sw.selinux_mode)} |",
        f"| **Harness Mode** | `{cfg.harness.mode}` (`{cfg.engine}` · requested `{cfg.backend.upper()}` → actual `{(run.actual_backend or cfg.backend).upper()}`) |",
        f"| **Model** | {_md_cell(run.model_artifact.label)} (`{run.model_artifact.format}` · `{_md_cell(run.model_artifact.quant)}` · SHA-256 `{run.model_artifact.sha256[:12] or 'custom'}`) |",
        f"| **Config** | ctx={cfg.context_window}, out={cfg.max_output_tokens}, threads={cfg.threads or 'auto'}, kv={cfg.kv_cache_type}, flash_attn={cfg.flash_attention}, spec={cfg.speculative_mode}, perfetto={cfg.perfetto.preset} |",
        f"| **Dataset** | {_md_cell(run.dataset_name)} (`{run.dataset_sha256[:12]}`) · Validation Pass: {f'{run.validation_pass_rate_pct:.1f}%' if run.validation_pass_rate_pct is not None else 'N/A'} |",
        "",
    ]
    if run.drift_warnings:
        lines.append("### Drift & Environment Warnings")
        for w in run.drift_warnings:
            lines.append(f"- {w}")
        lines.append("")

    lines += [
        "## Statistical Summary (Measured Items)",
        "",
        "| Metric | N | Mean | Std | CV% | Min | P50 | P90 | P95 | P99 | Max |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for metric, s in run.summary_stats.items():
        lines.append(
            f"| `{metric}` | {s.count} | {s.mean:.2f} | {s.std:.2f} | {s.cv_pct:.1f}% "
            f"| {s.min:.2f} | {s.p50:.2f} | {s.p90:.2f} | {s.p95:.2f} | {s.p99:.2f} | {s.max:.2f} |"
        )
    return "\n".join(lines) + "\n"


def export_run_csv(run: RunRecord) -> str:
    buf = io.StringIO()
    writer = csv.writer(buf)
    writer.writerow(
        [
            "run_id",
            "device_serial",
            "device_model",
            "soc",
            "model_id",
            "engine",
            "harness_mode",
            "requested_backend",
            "actual_backend",
            "dataset_item_id",
            "turn_index",
            "iteration",
            "is_warmup",
            "status",
            "elapsed_ms",
            "load_ms",
            "prefill_ms",
            "prefill_tps",
            "ttft_ms",
            "engine_ttft_ms",
            "decode_ms",
            "tokens_per_second",
            "itl_mean_ms",
            "itl_p50_ms",
            "itl_p95_ms",
            "itl_p99_ms",
            "input_tokens",
            "cached_prompt_tokens",
            "kv_hit_pct",
            "output_tokens",
            "speculative_mode",
            "draft_tokens",
            "accepted_draft_tokens",
            "acceptance_rate_pct",
            "lora_id",
            "peak_rss_mb",
            "peak_pss_mb",
            "peak_temp_c",
            "thermal_status",
            "avg_power_w",
            "energy_mj_per_tok",
            "trace_id",
        ]
    )
    for it in run.items:
        m = it.metrics
        row = [
            run.id,
            run.device_snapshot.serial,
            run.device_snapshot.model,
            run.device_snapshot.soc,
            run.model_artifact.id,
            run.config.engine,
            run.config.harness.mode,
            run.config.backend,
            m.backend,
            it.dataset_item_id,
            it.turn_index,
            it.iteration,
            it.is_warmup,
            it.status,
            m.elapsed_ms,
            m.load_ms,
            m.prefill_ms,
            m.prefill_tps,
            m.ttft_ms,
            m.engine_ttft_ms,
            m.decode_ms,
            m.tokens_per_second,
            m.itl_mean_ms,
            m.itl_p50_ms,
            m.itl_p95_ms,
            m.itl_p99_ms,
            m.input_tokens,
            m.cached_prompt_tokens,
            m.kv_hit_pct,
            m.output_tokens,
            m.speculative_mode,
            m.draft_tokens,
            m.accepted_draft_tokens,
            m.acceptance_rate_pct,
            m.lora_id,
            m.peak_rss_mb,
            m.peak_pss_mb,
            m.peak_temp_c,
            m.thermal_status,
            m.avg_power_w,
            m.energy_mj_per_tok,
            it.trace.id if it.trace else "",
        ]
        writer.writerow([_safe_csv_cell(c) for c in row])
    return buf.getvalue()


def export_run_bundle_bytes(run: RunRecord, experiment_yaml: str = "") -> bytes:
    """Create a reproducible `.mllmrun.zip` archive with provenance, CSV, Markdown, and traces."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("run.json", run.model_dump_json(indent=2))
        zf.writestr("report.md", export_run_markdown(run))
        zf.writestr("items.csv", export_run_csv(run))
        if experiment_yaml:
            zf.writestr("experiment.yaml", experiment_yaml)
        for it in run.items:
            if it.trace and Path(it.trace.file_path).exists():
                zf.write(it.trace.file_path, arcname=f"traces/{Path(it.trace.file_path).name}")
    return buf.getvalue()


def _extract_item_metric(run: RunRecord, metric: str) -> list[float]:
    vals: list[float] = []
    for it in run.items:
        if it.is_warmup or it.status != "complete":
            continue
        v = getattr(it.metrics, metric, None)
        if v is not None:
            fv = float(v)
            if math.isfinite(fv):
                vals.append(fv)
    return vals


def build_comparison_report(runs: list[RunRecord]) -> ComparisonReport:
    if not runs:
        raise ValueError("At least one run is required for comparison.")
    baseline = runs[0]

    # Provenance diff rows highlighting every attribute that differs across selected runs
    attr_extractors: list[tuple[str, Any]] = [
        ("Device", lambda r: f"{r.device_snapshot.model} ({r.device_snapshot.soc})"),
        ("RAM (MB)", lambda r: f"{r.device_snapshot.total_ram_mb:.0f}"),
        ("OS / API", lambda r: f"{r.software_snapshot.os_version} (API {r.software_snapshot.sdk_int})"),
        ("Harness Mode", lambda r: r.config.harness.mode),
        ("Engine", lambda r: r.config.engine),
        ("Actual Backend", lambda r: (r.actual_backend or r.config.backend).upper()),
        ("Model", lambda r: f"{r.model_artifact.label} ({r.model_artifact.quant})"),
        ("Context / Output", lambda r: f"{r.config.context_window} / {r.config.max_output_tokens}"),
        ("Threads", lambda r: str(r.config.threads or "auto")),
        ("KV Cache", lambda r: r.config.kv_cache_type.upper()),
        ("Speculative", lambda r: r.config.speculative_mode),
        ("Perfetto Preset", lambda r: r.config.perfetto.preset),
        ("Dataset", lambda r: r.dataset_name),
    ]
    provenance_diffs: list[dict[str, Any]] = []
    for label, fn in attr_extractors:
        values = {r.id: fn(r) for r in runs}
        differs = len(set(values.values())) > 1
        provenance_diffs.append({"field": label, "differs": differs, "values": values})

    metric_table: dict[str, dict[str, Any]] = {}
    for metric in COMPARE_METRICS:
        row = {r.id: r.summary_stats.get(metric) for r in runs}
        if any(v is not None for v in row.values()):
            metric_table[metric] = row

    deltas_vs_baseline: dict[str, list[Any]] = {}
    for cand in runs[1:]:
        deltas = []
        for metric in metric_table:
            b_vals = _extract_item_metric(baseline, metric)
            c_vals = _extract_item_metric(cand, metric)
            deltas.append(compare_metric_lists(metric, b_vals, c_vals))
        deltas_vs_baseline[cand.id] = deltas

    pareto_points = [
        {
            "run_id": r.id,
            "label": r.cell_label,
            "device": r.device_snapshot.alias or r.device_snapshot.model,
            "harness_mode": r.config.harness.mode,
            "engine": r.config.engine,
            "backend": r.actual_backend or r.config.backend,
            "tokens_per_second": r.summary_stats["tokens_per_second"].mean
            if "tokens_per_second" in r.summary_stats
            else None,
            "ttft_ms": r.summary_stats["ttft_ms"].mean if "ttft_ms" in r.summary_stats else None,
            "peak_rss_mb": r.summary_stats["peak_rss_mb"].mean
            if "peak_rss_mb" in r.summary_stats
            else None,
            "energy_mj_per_tok": r.summary_stats["energy_mj_per_tok"].mean
            if "energy_mj_per_tok" in r.summary_stats
            else None,
        }
        for r in runs
    ]

    return ComparisonReport(
        baseline_run_id=baseline.id,
        run_ids=[r.id for r in runs],
        provenance_diffs=provenance_diffs,
        metric_table=metric_table,
        deltas_vs_baseline=deltas_vs_baseline,
        pareto_points=pareto_points,
    )
