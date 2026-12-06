"""End-to-end test suite for Mobile LLM Profiler Python daemon, CLI, Perfetto & REST API."""

from __future__ import annotations

import zipfile
from io import BytesIO
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from mllm_profiler.api import create_app
from mllm_profiler.db import ProfilerStore
from mllm_profiler.harness.native_cli_harness import parse_llama_cli_timings
from mllm_profiler.models import DatasetItem, DeviceSnapshot, InferenceMetrics, ItemExecution, RunConfig
from mllm_profiler.orchestrator import DeviceManager, ExperimentOrchestrator, resolve_run_config
from mllm_profiler.reports import (
    build_comparison_report,
    export_run_bundle_bytes,
    export_run_csv,
    export_run_markdown,
)
from mllm_profiler.stats import (
    compute_itl_metrics,
    compute_rolling_tps,
    compute_summary,
    detect_drift_warnings,
    welch_ttest_p_value,
)
from mllm_profiler.sync import seed_defaults
from mllm_profiler.telemetry.perfetto import build_pbtx_config, generate_synthetic_perfetto_trace
from mllm_profiler.validators import run_p0_validators

SAMPLE_YAML_PATH = Path(__file__).resolve().parents[2] / "examples" / "sample_experiment.yaml"


def test_stats_summary_itl_and_significance() -> None:
    s = compute_summary([10.0, 12.0, 14.0, 16.0, 20.0])
    assert s is not None
    assert s.count == 5
    assert s.mean == 14.4
    assert s.p50 == 14.0
    assert s.min == 10.0
    assert s.max == 20.0
    assert s.p95 > s.p50

    itl = compute_itl_metrics([100.0, 150.0, 200.0, 260.0, 310.0])
    assert itl["itl_mean_ms"] == 52.5
    assert itl["itl_p50_ms"] == 50.0

    rolling = compute_rolling_tps([0.0, 250.0, 500.0, 750.0, 1000.0, 1250.0])
    assert len(rolling) >= 2

    p_diff = welch_ttest_p_value([10.0, 10.2, 9.8, 10.1, 9.9], [20.0, 20.3, 19.7, 20.1, 19.9])
    assert p_diff is not None and p_diff < 0.01
    p_same = welch_ttest_p_value([10.0, 10.5, 9.5, 10.0], [10.1, 10.4, 9.6, 9.9])
    assert p_same is not None and p_same > 0.5


def test_p0_validators_json_schema_contains_and_parity() -> None:
    item = DatasetItem(
        id="json_test",
        prompt="Return json",
        json_mode=True,
        json_schema={"type": "object", "required": ["topic", "quantized"]},
        expected_contains="mobile",
        regex_pattern=r'"quantized":\s*true',
        validators=["valid_json", "json_schema", "token_parity_vs_baseline"],
    )
    good = '{"topic": "mobile llm", "quantized": true}'
    scores = run_p0_validators(item, good, reference_output=good, json_mode_enabled=True)
    assert len(scores) == 5
    assert all(sc.passed for sc in scores)

    bad = '{"topic": "mobile llm"}'
    bad_scores = run_p0_validators(item, bad, reference_output=good, json_mode_enabled=True)
    by_name = {s.metric_name: s for s in bad_scores}
    assert by_name["valid_json"].passed is True
    assert by_name["json_schema"].passed is False


def test_config_inheritance_and_circular_detection() -> None:
    configs = {
        "base": {
            "harness": {"mode": "app", "flags": {"package_id": "dev.test"}},
            "engine": "llama_cpp",
            "backend": "vulkan",
            "threads": 4,
        },
        "native": {
            "extends": "base",
            "harness": {"mode": "native_cli", "flags": {"runner": "llama-cli"}},
        },
    }
    resolved = resolve_run_config(configs, "native", overrides={"threads": 6})
    assert resolved.harness.mode == "native_cli"
    assert resolved.harness.flags["runner"] == "llama-cli"
    assert resolved.harness.flags["package_id"] == "dev.test"
    assert resolved.backend == "vulkan"
    assert resolved.threads == 6

    with pytest.raises(ValueError, match="Circular"):
        resolve_run_config({"a": {"extends": "b"}, "b": {"extends": "a"}}, "a")


def test_llama_cli_parser_and_perfetto_pbtx() -> None:
    sample_stderr = """
    llama_perf_context_print:        load time =     842.15 ms
    llama_perf_context_print: prompt eval time =     312.40 ms /    64 tokens (    4.88 ms per token,   204.87 tokens per second)
    llama_perf_context_print:        eval time =    2150.00 ms /    80 runs   (   26.88 ms per token,    37.21 tokens per second)
    """
    m = parse_llama_cli_timings(sample_stderr, wall_elapsed_ms=3305.0, backend="vulkan")
    assert m.load_ms == 842.15
    assert m.prefill_ms == 312.40
    assert m.input_tokens == 64
    assert m.tokens_per_second == 37.21
    assert m.output_tokens == 80

    pbtx_power = build_pbtx_config("power_rails")
    assert "android.power" in pbtx_power
    assert "collect_power_rails: true" in pbtx_power
    assert "android.gpu.memory" in pbtx_power

    blob = generate_synthetic_perfetto_trace(
        [{"name": "mllm_prefill", "start_ms": 0.0, "end_ms": 120.0}],
        power_rails=["VDD_TPU"],
    )
    assert len(blob) > 32


@pytest.mark.asyncio
async def test_multi_phone_orchestrator_parallel_app_vs_native_and_oom(tmp_path: Path) -> None:
    store = ProfilerStore(home_dir=tmp_path)
    seed_defaults(store)
    dm = DeviceManager(store, enable_mock=True)
    events: list[dict] = []

    async def capture(ev: dict) -> None:
        events.append(ev)

    orch = ExperimentOrchestrator(store, dm, on_event=capture)

    # Also test OOM cell (Gemma 4 E4B Q8 on 6GB budget phone) alongside healthy parallel cells
    manifest_yaml = SAMPLE_YAML_PATH.read_text(encoding="utf-8") + (
        "\n      - { model: 'e4bQ8', config: 'app_llama_vulkan_q8kv', dataset: 'text_throughput' }\n"
    )
    manifest, _ = orch.parse_manifest(manifest_yaml)
    preflight = await orch.preflight(manifest, base_dir=SAMPLE_YAML_PATH.parent)
    assert preflight.valid is True
    assert any(i.code == "OOM_RISK" for i in preflight.issues)

    exp = await orch.start_experiment(manifest_yaml, base_dir=SAMPLE_YAML_PATH.parent, wait=True)
    assert exp.status in ("complete", "partial")
    assert len(exp.run_ids) == 8

    runs = [store.get_run(rid, include_items=True) for rid in exp.run_ids]
    loaded_runs = [r for r in runs if r is not None]
    oom_runs = [r for r in loaded_runs if r.status == "oom_killed"]
    assert len(oom_runs) == 1
    assert oom_runs[0].model_artifact.id == "e4bQ8"

    # Compare Mode A (`app`) vs Mode B (`native_cli`) on Pixel 10 Pro
    pixel_app = next(
        r
        for r in loaded_runs
        if r.device_snapshot.serial == "mock-pixel-10-pro"
        and r.config.harness.mode == "app"
        and r.config.engine == "llama_cpp"
        and r.dataset_id == "text_throughput"
    )
    pixel_native = next(
        r
        for r in loaded_runs
        if r.device_snapshot.serial == "mock-pixel-10-pro"
        and r.config.harness.mode == "native_cli"
    )
    assert pixel_app.summary_stats["tokens_per_second"].mean > 0
    # Peak cold decode speed on native CLI exceeds app wrapper, and wrapper TTFT overhead is lower
    assert (
        pixel_native.summary_stats["tokens_per_second"].max
        > pixel_app.summary_stats["tokens_per_second"].max
    )
    app_overhead = pixel_app.summary_stats["ttft_ms"].mean - pixel_app.summary_stats["engine_ttft_ms"].mean
    native_overhead = (
        pixel_native.summary_stats["ttft_ms"].mean
        - pixel_native.summary_stats["engine_ttft_ms"].mean
    )
    assert native_overhead < app_overhead
    assert any(it.trace is not None for it in pixel_app.items)

    # Verify Markdown, CSV, and .mllmrun.zip bundle exports
    md = export_run_markdown(pixel_app)
    assert "Google Pixel 10 Pro" in md
    assert "tokens_per_second" in md
    csv_text = export_run_csv(pixel_app)
    assert "mock-pixel-10-pro" in csv_text
    bundle_bytes = export_run_bundle_bytes(pixel_app, experiment_yaml=manifest_yaml)
    with zipfile.ZipFile(BytesIO(bundle_bytes), "r") as zf:
        names = zf.namelist()
        assert "run.json" in names
        assert "report.md" in names
        assert "items.csv" in names
        assert any(n.startswith("traces/") for n in names)

    # Verify Comparison Report
    cmp_rep = build_comparison_report([pixel_app, pixel_native])
    assert cmp_rep.baseline_run_id == pixel_app.id
    harness_diff = next(d for d in cmp_rep.provenance_diffs if d["field"] == "Harness Mode")
    assert harness_diff["differs"] is True
    assert len(cmp_rep.pareto_points) == 2


def test_drift_detection() -> None:
    cfg = RunConfig(backend="npu")
    dev = DeviceSnapshot(serial="s1", transport="usb", usb_powered=True)
    items = [
        ItemExecution(
            dataset_item_id="i1",
            metrics=InferenceMetrics(backend="gpu", thermal_status="MODERATE", tokens_per_second=12.0),
        )
    ]
    warnings = detect_drift_warnings(cfg, dev, items, actual_backend="gpu")
    assert any("Backend fallback" in w for w in warnings)
    assert any("USB-powered" in w for w in warnings)
    assert any("Thermal throttling" in w for w in warnings)


def test_fastapi_endpoints_end_to_end(tmp_path: Path) -> None:
    app = create_app(home_dir=tmp_path, enable_mock=True)
    client = TestClient(app)

    assert client.get("/api/health").json()["status"] == "ok"
    devs = client.get("/api/devices").json()
    assert len([d for d in devs if d["transport"] == "mock"]) == 3
    assert len(client.get("/api/models").json()) >= 8
    assert len(client.get("/api/datasets").json()) >= 3

    # Upload a custom JSONL dataset
    up = client.post(
        "/api/datasets",
        json={
            "id": "custom_smoke",
            "name": "Custom Smoke",
            "jsonl_content": '{"id":"s1","prompt":"Return JSON","json_mode":true}\n',
            "validators": ["valid_json"],
        },
    )
    assert up.status_code == 200
    assert up.json()["item_count"] == 1

    # Validate + Run sample manifest synchronously via API
    sample_yaml = client.get("/api/experiments/sample").json()["yaml"]
    val_resp = client.post("/api/experiments/validate", json={"manifest_yaml": sample_yaml})
    assert val_resp.status_code == 200
    assert val_resp.json()["valid"] is True

    run_resp = client.post(
        "/api/experiments/run", json={"manifest_yaml": sample_yaml, "wait": True}
    )
    assert run_resp.status_code == 200
    exp = run_resp.json()
    assert len(exp["run_ids"]) == 7

    first_run_id = exp["run_ids"][0]
    second_run_id = exp["run_ids"][1]
    run_detail = client.get(f"/api/runs/{first_run_id}").json()
    assert len(run_detail["items"]) > 0
    traced_item = next(it for it in run_detail["items"] if it["trace"] is not None)
    trace_resp = client.get(f"/api/traces/{traced_item['trace']['id']}/raw")
    assert trace_resp.status_code == 200
    assert len(trace_resp.content) > 20

    cmp_resp = client.post("/api/compare", json={"run_ids": [first_run_id, second_run_id]})
    assert cmp_resp.status_code == 200
    assert cmp_resp.json()["baseline_run_id"] == first_run_id

    md_resp = client.get(f"/api/runs/{first_run_id}/export?format=markdown")
    assert md_resp.status_code == 200
    assert "# Run Report" in md_resp.text
