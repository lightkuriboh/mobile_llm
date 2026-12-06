"""Statistical aggregation, ITL computation, significance testing, and drift checks."""

from __future__ import annotations

import math
from collections.abc import Iterable

from .models import (
    ComparisonMetricDelta,
    DeviceSnapshot,
    ItemExecution,
    MetricSummary,
    RunConfig,
)

HIGHER_IS_BETTER = {
    "tokens_per_second",
    "prefill_tps",
    "acceptance_rate_pct",
    "kv_hit_pct",
}


def compute_summary(values: Iterable[float | int | None]) -> MetricSummary | None:
    clean = sorted(
        float(v) for v in values if v is not None and math.isfinite(float(v)) and float(v) >= 0.0
    )
    if not clean:
        return None
    n = len(clean)
    mean = sum(clean) / n
    variance = sum((x - mean) ** 2 for x in clean) / n
    std = math.sqrt(max(0.0, variance))
    cv_pct = (std / mean * 100.0) if mean > 1e-9 else 0.0

    def percentile(p: float) -> float:
        idx = (n - 1) * p
        lo = math.floor(idx)
        hi = math.ceil(idx)
        if lo == hi:
            return clean[lo]
        return clean[lo] + (clean[hi] - clean[lo]) * (idx - lo)

    return MetricSummary(
        count=n,
        mean=round(mean, 3),
        std=round(std, 3),
        cv_pct=round(cv_pct, 2),
        min=round(clean[0], 3),
        p50=round(percentile(0.50), 3),
        p90=round(percentile(0.90), 3),
        p95=round(percentile(0.95), 3),
        p99=round(percentile(0.99), 3),
        max=round(clean[-1], 3),
    )


def compute_itl_metrics(token_timestamps_ms: list[float]) -> dict[str, float | None]:
    """Compute Inter-Token Latency (ITL / TPOT) statistics from token emit timestamps."""
    if len(token_timestamps_ms) < 2:
        return {"itl_mean_ms": None, "itl_p50_ms": None, "itl_p95_ms": None, "itl_p99_ms": None}
    deltas = [
        max(0.0, token_timestamps_ms[i] - token_timestamps_ms[i - 1])
        for i in range(1, len(token_timestamps_ms))
    ]
    summary = compute_summary(deltas)
    if summary is None:
        return {"itl_mean_ms": None, "itl_p50_ms": None, "itl_p95_ms": None, "itl_p99_ms": None}
    return {
        "itl_mean_ms": summary.mean,
        "itl_p50_ms": summary.p50,
        "itl_p95_ms": summary.p95,
        "itl_p99_ms": summary.p99,
    }


def compute_rolling_tps(
    token_timestamps_ms: list[float], window_ms: float = 1000.0
) -> list[dict[str, float]]:
    """Compute instantaneous rolling tokens/sec over time to expose mid-run throttling."""
    if len(token_timestamps_ms) < 2:
        return []
    start = token_timestamps_ms[0]
    end = token_timestamps_ms[-1]
    if end <= start:
        return []
    points: list[dict[str, float]] = []
    step = max(250.0, window_ms / 2.0)
    t = start + step
    while t <= end + step * 0.5:
        lo = max(start, t - window_ms)
        hi = min(end, t)
        span_s = max(0.05, (hi - lo) / 1000.0)
        count = sum(1 for ts in token_timestamps_ms if lo <= ts <= hi)
        points.append({"t_ms": round(hi, 1), "tps": round(count / span_s, 2)})
        t += step
    return points


def summarize_run_items(items: list[ItemExecution]) -> dict[str, MetricSummary]:
    """Aggregate all measured (non-warmup, completed) items into summary statistics."""
    measured = [it for it in items if not it.is_warmup and it.status == "complete"]
    metric_extractors = {
        "elapsed_ms": lambda it: it.metrics.elapsed_ms,
        "ttft_ms": lambda it: it.metrics.ttft_ms,
        "engine_ttft_ms": lambda it: it.metrics.engine_ttft_ms,
        "prefill_ms": lambda it: it.metrics.prefill_ms,
        "prefill_tps": lambda it: it.metrics.prefill_tps,
        "tokens_per_second": lambda it: it.metrics.tokens_per_second,
        "itl_mean_ms": lambda it: it.metrics.itl_mean_ms,
        "itl_p95_ms": lambda it: it.metrics.itl_p95_ms,
        "itl_p99_ms": lambda it: it.metrics.itl_p99_ms,
        "load_ms": lambda it: it.metrics.load_ms,
        "input_tokens": lambda it: it.metrics.input_tokens,
        "cached_prompt_tokens": lambda it: it.metrics.cached_prompt_tokens,
        "kv_hit_pct": lambda it: it.metrics.kv_hit_pct,
        "output_tokens": lambda it: it.metrics.output_tokens,
        "acceptance_rate_pct": lambda it: it.metrics.acceptance_rate_pct,
        "peak_rss_mb": lambda it: it.metrics.peak_rss_mb,
        "peak_pss_mb": lambda it: it.metrics.peak_pss_mb,
        "peak_temp_c": lambda it: it.metrics.peak_temp_c,
        "avg_power_w": lambda it: it.metrics.avg_power_w,
        "energy_mj_per_tok": lambda it: it.metrics.energy_mj_per_tok,
    }
    summaries: dict[str, MetricSummary] = {}
    for key, fn in metric_extractors.items():
        summary = compute_summary(fn(it) for it in measured)
        if summary is not None:
            summaries[key] = summary
    return summaries


def detect_drift_warnings(
    config: RunConfig,
    device: DeviceSnapshot,
    items: list[ItemExecution],
    actual_backend: str | None,
) -> list[str]:
    """Identify environmental or measurement drift conditions during a run."""
    warnings: list[str] = []
    if actual_backend and actual_backend.lower() != config.backend.lower():
        warnings.append(
            f"Backend fallback detected: requested '{config.backend.upper()}', "
            f"actual '{actual_backend.upper()}'."
        )
    if config.perfetto.preset == "native_alloc":
        warnings.append(
            "High-overhead Perfetto preset 'native_alloc' (heapprofd) active; "
            "exclude from pure throughput rankings."
        )
    if device.usb_powered is True and device.transport == "usb":
        warnings.append(
            "Device was USB-powered during run; battery temperature and battery-current "
            "power draw may reflect charging overhead (use Wireless ADB or ODPM rails)."
        )
    severe_states = {"MODERATE", "SEVERE", "CRITICAL", "EMERGENCY", "SHUTDOWN"}
    hit_states = {
        it.metrics.thermal_status
        for it in items
        if it.metrics.thermal_status in severe_states
    }
    if hit_states:
        warnings.append(
            f"Thermal throttling occurred mid-run (reached {', '.join(sorted(hit_states))})."
        )
    tps_vals = [
        it.metrics.tokens_per_second
        for it in items
        if not it.is_warmup and it.status == "complete" and it.metrics.tokens_per_second
    ]
    if len(tps_vals) >= 4:
        first_half = sum(tps_vals[: len(tps_vals) // 2]) / (len(tps_vals) // 2)
        second_half = sum(tps_vals[len(tps_vals) // 2 :]) / (len(tps_vals) - len(tps_vals) // 2)
        if first_half > 0 and (first_half - second_half) / first_half > 0.12:
            drop = ((first_half - second_half) / first_half) * 100.0
            warnings.append(
                f"Throughput decayed by {drop:.1f}% across the run "
                f"({first_half:.1f} → {second_half:.1f} tok/s), indicating thermal/DVFS drift."
            )
    oom_count = sum(1 for it in items if it.status == "oom_killed")
    if oom_count > 0:
        warnings.append(f"{oom_count} item(s) terminated with Android OOM kill (LMKD).")
    return warnings


def welch_ttest_p_value(a: list[float], b: list[float]) -> float | None:
    """Two-sided Welch's t-test p-value (normal approximation with df correction, no scipy)."""
    if len(a) < 3 or len(b) < 3:
        return None
    na, nb = len(a), len(b)
    ma = sum(a) / na
    mb = sum(b) / nb
    va = sum((x - ma) ** 2 for x in a) / (na - 1)
    vb = sum((x - mb) ** 2 for x in b) / (nb - 1)
    se = math.sqrt(va / na + vb / nb)
    if se <= 1e-12:
        return 1.0 if abs(ma - mb) <= 1e-12 else 0.0001
    t_stat = abs(ma - mb) / se
    # Welch-Satterthwaite degrees of freedom
    num = (va / na + vb / nb) ** 2
    den = ((va / na) ** 2) / (na - 1) + ((vb / nb) ** 2) / (nb - 1)
    df = num / den if den > 0 else float(na + nb - 2)
    # Cornish-Fisher / Hill z-transform approximation for Student-t two-sided p-value
    z = t_stat * (1.0 - 1.0 / (4.0 * max(df, 1.0))) / math.sqrt(
        1.0 + (t_stat * t_stat) / (2.0 * max(df, 1.0))
    )
    p = math.erfc(z / math.sqrt(2.0))
    return round(max(0.0, min(1.0, p)), 4)


def compare_metric_lists(
    metric: str, baseline_vals: list[float], candidate_vals: list[float]
) -> ComparisonMetricDelta:
    direction = "higher_better" if metric in HIGHER_IS_BETTER else "lower_better"
    if not baseline_vals or not candidate_vals:
        return ComparisonMetricDelta(metric=metric, direction=direction)
    b_mean = sum(baseline_vals) / len(baseline_vals)
    c_mean = sum(candidate_vals) / len(candidate_vals)
    delta_pct = ((c_mean - b_mean) / b_mean * 100.0) if b_mean > 1e-9 else None
    ratio = (c_mean / b_mean) if b_mean > 1e-9 else None
    p_val = welch_ttest_p_value(baseline_vals, candidate_vals)
    significant = p_val is not None and p_val < 0.05

    verdict: str = "neutral"
    if delta_pct is not None and abs(delta_pct) >= 3.0:
        if direction == "higher_better":
            verdict = "improved" if delta_pct > 0 else "regressed"
        else:
            verdict = "improved" if delta_pct < 0 else "regressed"

    return ComparisonMetricDelta(
        metric=metric,
        baseline_mean=round(b_mean, 3),
        candidate_mean=round(c_mean, 3),
        delta_pct=round(delta_pct, 2) if delta_pct is not None else None,
        ratio=round(ratio, 3) if ratio is not None else None,
        p_value=p_val,
        significant=significant,
        direction=direction,  # type: ignore[arg-type]
        verdict=verdict,  # type: ignore[arg-type]
    )
