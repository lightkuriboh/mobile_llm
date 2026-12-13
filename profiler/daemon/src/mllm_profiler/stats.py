"""Statistical aggregation, ITL computation, significance testing, and drift checks."""

from __future__ import annotations

import bisect
import math
from collections import defaultdict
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

_GPU_BACKEND_ALIASES = {"gpu", "vulkan", "opencl", "metal"}


def compute_summary(values: Iterable[float | int | None]) -> MetricSummary | None:
    clean = sorted(
        float(v) for v in values if v is not None and math.isfinite(float(v)) and float(v) >= 0.0
    )
    if not clean:
        return None
    n = len(clean)
    mean = sum(clean) / n
    variance = sum((x - mean) ** 2 for x in clean) / (n - 1) if n > 1 else 0.0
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
    finite_ts = [float(x) for x in token_timestamps_ms if math.isfinite(float(x))]
    if len(finite_ts) < 2:
        return {"itl_mean_ms": None, "itl_p50_ms": None, "itl_p95_ms": None, "itl_p99_ms": None}
    deltas = [
        max(0.0, finite_ts[i] - finite_ts[i - 1])
        for i in range(1, len(finite_ts))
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
    finite_ts = sorted(float(x) for x in token_timestamps_ms if math.isfinite(float(x)))
    if len(finite_ts) < 2:
        return []
    start = finite_ts[0]
    end = finite_ts[-1]
    if end <= start:
        return []
    points: list[dict[str, float]] = []
    step = max(250.0, window_ms / 2.0)
    t = start + step
    while t < end:
        lo = max(start, t - window_ms)
        hi = t
        span_s = max(0.05, (hi - lo) / 1000.0)
        # Half-open (lo, hi] counts tokens generated during the window without
        # double-counting the baseline token at lo.
        count = bisect.bisect_right(finite_ts, hi) - bisect.bisect_right(finite_ts, lo)
        points.append({"t_ms": round(hi, 1), "tps": round(count / span_s, 2)})
        t += step
    lo = max(start, end - window_ms)
    span_s = max(0.05, (end - lo) / 1000.0)
    count = bisect.bisect_right(finite_ts, end) - bisect.bisect_right(finite_ts, lo)
    points.append({"t_ms": round(end, 1), "tps": round(count / span_s, 2)})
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


def _backends_match(requested: str, actual: str) -> bool:
    req = requested.lower()
    act = actual.lower()
    if req == act:
        return True
    return req in _GPU_BACKEND_ALIASES and act in _GPU_BACKEND_ALIASES


def detect_drift_warnings(
    config: RunConfig,
    device: DeviceSnapshot,
    items: list[ItemExecution],
    actual_backend: str | None,
) -> list[str]:
    """Identify environmental or measurement drift conditions during a run."""
    warnings: list[str] = []
    if actual_backend and not _backends_match(config.backend, actual_backend):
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

    measured = [
        it
        for it in items
        if not it.is_warmup
        and it.status == "complete"
        and it.metrics.tokens_per_second is not None
        and math.isfinite(it.metrics.tokens_per_second)
        and it.metrics.tokens_per_second > 0
    ]
    # Prefer apples-to-apples repeat comparison on identical (item, turn) pairs
    # so varying prompt lengths do not masquerade as thermal drift.
    by_prompt: dict[tuple[str, int], list[float]] = defaultdict(list)
    for it in measured:
        by_prompt[(it.dataset_item_id, it.turn_index)].append(float(it.metrics.tokens_per_second or 0.0))

    repeated_groups = [vals for vals in by_prompt.values() if len(vals) >= 2]
    if repeated_groups:
        early = [vals[0] for vals in repeated_groups]
        late = [vals[-1] for vals in repeated_groups]
        first_mean = sum(early) / len(early)
        last_mean = sum(late) / len(late)
        if first_mean > 0 and (first_mean - last_mean) / first_mean > 0.12:
            drop = ((first_mean - last_mean) / first_mean) * 100.0
            warnings.append(
                f"Throughput decayed by {drop:.1f}% across repeat iterations "
                f"({first_mean:.1f} → {last_mean:.1f} tok/s), indicating thermal/DVFS drift."
            )
    elif len(measured) >= 4:
        tps_vals = [float(it.metrics.tokens_per_second or 0.0) for it in measured]
        mid = len(tps_vals) // 2
        first_half = sum(tps_vals[:mid]) / mid
        second_half = sum(tps_vals[mid:]) / (len(tps_vals) - mid)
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


def _betacf(a: float, b: float, x: float) -> float:
    """Modified Lentz's algorithm for the incomplete beta continued fraction."""
    max_iter = 200
    eps = 3.0e-12
    fpmin = 1.0e-300
    qab = a + b
    qap = a + 1.0
    qam = a - 1.0
    c = 1.0
    d = 1.0 - qab * x / qap
    if abs(d) < fpmin:
        d = fpmin
    d = 1.0 / d
    h = d
    for m in range(1, max_iter + 1):
        m2 = 2 * m
        aa = m * (b - m) * x / ((qam + m2) * (a + m2))
        d = 1.0 + aa * d
        if abs(d) < fpmin:
            d = fpmin
        c = 1.0 + aa / c
        if abs(c) < fpmin:
            c = fpmin
        d = 1.0 / d
        h *= d * c
        aa = -(a + m) * (qab + m) * x / ((a + m2) * (qap + m2))
        d = 1.0 + aa * d
        if abs(d) < fpmin:
            d = fpmin
        c = 1.0 + aa / c
        if abs(c) < fpmin:
            c = fpmin
        d = 1.0 / d
        delta = d * c
        h *= delta
        if abs(delta - 1.0) < eps:
            break
    return h


def _regularized_incomplete_beta(a: float, b: float, x: float) -> float:
    """Regularized incomplete beta function I_x(a, b) with pure stdlib math."""
    if x <= 0.0:
        return 0.0
    if x >= 1.0:
        return 1.0
    bt = math.exp(
        math.lgamma(a + b)
        - math.lgamma(a)
        - math.lgamma(b)
        + a * math.log(x)
        + b * math.log(1.0 - x)
    )
    if x < (a + 1.0) / (a + b + 2.0):
        return bt * _betacf(a, b, x) / a
    return 1.0 - bt * _betacf(b, a, 1.0 - x) / b


def welch_ttest_p_value(a: list[float], b: list[float]) -> float | None:
    """Exact two-sided Welch's t-test p-value using Student-t CDF via incomplete beta."""
    fa = [float(x) for x in a if math.isfinite(float(x))]
    fb = [float(x) for x in b if math.isfinite(float(x))]
    if len(fa) < 3 or len(fb) < 3:
        return None
    na, nb = len(fa), len(fb)
    ma = sum(fa) / na
    mb = sum(fb) / nb
    va = sum((x - ma) ** 2 for x in fa) / (na - 1)
    vb = sum((x - mb) ** 2 for x in fb) / (nb - 1)
    se = math.sqrt(va / na + vb / nb)
    if se <= 1e-12:
        return 1.0 if abs(ma - mb) <= 1e-12 else 0.0001
    t_stat = abs(ma - mb) / se
    # Welch-Satterthwaite degrees of freedom
    num = (va / na + vb / nb) ** 2
    den = ((va / na) ** 2) / (na - 1) + ((vb / nb) ** 2) / (nb - 1)
    df = num / den if den > 0 else float(na + nb - 2)
    df = max(df, 1e-6)
    x = df / (df + t_stat * t_stat)
    p = _regularized_incomplete_beta(df / 2.0, 0.5, x)
    return round(max(0.0, min(1.0, p)), 4)


def compare_metric_lists(
    metric: str, baseline_vals: list[float], candidate_vals: list[float]
) -> ComparisonMetricDelta:
    direction = "higher_better" if metric in HIGHER_IS_BETTER else "lower_better"
    b_clean = [float(x) for x in baseline_vals if math.isfinite(float(x))]
    c_clean = [float(x) for x in candidate_vals if math.isfinite(float(x))]
    b_mean = (sum(b_clean) / len(b_clean)) if b_clean else None
    c_mean = (sum(c_clean) / len(c_clean)) if c_clean else None
    if b_mean is None or c_mean is None:
        return ComparisonMetricDelta(
            metric=metric,
            baseline_mean=round(b_mean, 3) if b_mean is not None else None,
            candidate_mean=round(c_mean, 3) if c_mean is not None else None,
            direction=direction,  # type: ignore[arg-type]
        )
    delta_pct = ((c_mean - b_mean) / b_mean * 100.0) if b_mean > 1e-9 else None
    ratio = (c_mean / b_mean) if b_mean > 1e-9 else None
    p_val = welch_ttest_p_value(b_clean, c_clean)
    significant = p_val is not None and p_val < 0.05

    verdict: str = "neutral"
    if delta_pct is not None and abs(delta_pct) >= 3.0 and (p_val is None or significant):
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
