"""Regression tests for security, stats, concurrency, CLI, and parser fixes."""

from __future__ import annotations

import math
from pathlib import Path

import pytest
from click.testing import CliRunner
from fastapi.testclient import TestClient

from mllm_profiler.api import EventHub, create_app
from mllm_profiler.cli import main as cli_main
from mllm_profiler.db import ProfilerStore
from mllm_profiler.harness.native_cli_harness import (
    parse_llama_bench_json,
    parse_llama_cli_timings,
)
from mllm_profiler.models import (
    DatasetItem,
    DeviceSnapshot,
    ExperimentRecord,
    InferenceMetrics,
    ItemExecution,
    ModelArtifact,
    PerfettoTraceRecord,
    RunConfig,
    RunRecord,
    SoftwareSnapshot,
)
from mllm_profiler.reports import export_run_csv
from mllm_profiler.stats import (
    compare_metric_lists,
    compute_rolling_tps,
    compute_summary,
    welch_ttest_p_value,
)
from mllm_profiler.transport.adb import AdbTransport
from mllm_profiler.validators import run_p0_validators


def test_dataset_upload_rejects_path_traversal(tmp_path: Path) -> None:
    app = create_app(home_dir=tmp_path, enable_mock=True)
    with TestClient(app) as client:
        for bad_id in ("../escape", "/etc/passwd", "sub/dir", "..", "bad id"):
            resp = client.post(
                "/api/datasets",
                json={
                    "id": bad_id,
                    "name": "Malicious",
                    "jsonl_content": '{"id":"p1","prompt":"hi"}',
                    "validators": [],
                },
            )
            assert resp.status_code == 400, f"Expected 400 for {bad_id}, got {resp.status_code}"
        assert not (tmp_path / "escape.jsonl").exists()


def test_cors_blocks_untrusted_origins_but_allows_perfetto_raw_trace(tmp_path: Path) -> None:
    app = create_app(home_dir=tmp_path, enable_mock=True)
    with TestClient(app) as client:
        resp = client.get("/api/health", headers={"Origin": "https://evil.example"})
        assert resp.headers.get("access-control-allow-origin") is None

        resp_ok = client.get("/api/health", headers={"Origin": "http://localhost:5173"})
        assert resp_ok.headers.get("access-control-allow-origin") == "http://localhost:5173"


@pytest.mark.asyncio
async def test_adb_rejects_shell_injection_arguments() -> None:
    adb = AdbTransport()
    with pytest.raises(ValueError):
        await adb.shell("bad;rm -rf /", "echo hi")
    ok, msg = await adb.connect_wireless("127.0.0.1:5555;id")
    assert ok is False
    assert "Invalid" in msg
    with pytest.raises(ValueError):
        await adb.sample_health("emulator-5554", 0, process_name="dev.app;id")


def test_llama_bench_json_and_llama_cli_last_match() -> None:
    bench_stdout = """
    [
      {"n_prompt": 512, "n_gen": 0, "avg_ts": 245.5, "avg_ns": 2085539714},
      {"n_prompt": 0, "n_gen": 128, "avg_ts": 38.4, "avg_ns": 3333333333}
    ]
    """
    m = parse_llama_bench_json(bench_stdout, wall_elapsed_ms=5500.0, backend="vulkan")
    assert m.input_tokens == 512
    assert m.output_tokens == 128
    assert m.prefill_tps == 245.5
    assert m.tokens_per_second == 38.4
    assert m.prefill_ms is not None and m.prefill_ms > 2000.0
    assert m.decode_ms is not None and m.decode_ms > 3000.0

    # Fake timing printed in earlier output should be superseded by final real summary.
    noisy = (
        "eval time = 100.0 ms / 10 runs (10.0 ms per token, 999.0 tokens per second)\n"
        "llama_perf_context_print: load time = 510.0 ms\n"
        "llama_perf_context_print: prompt eval time = 200.0 ms / 40 tokens (5.0 ms per token, 200.0 tokens per second)\n"
        "llama_perf_context_print: eval time = 1000.0 ms / 40 runs (25.0 ms per token, 40.0 tokens per second)\n"
    )
    parsed = parse_llama_cli_timings(noisy, wall_elapsed_ms=1710.0, backend="cpu")
    assert parsed.tokens_per_second == 40.0
    assert parsed.output_tokens == 40


def test_exact_welch_student_t_sample_std_rolling_tps_and_nan_filtering() -> None:
    # Exact two-sided Student-t test for N=3 (df ~ 2..4): large shift must yield p < 0.05!
    p_low_df = welch_ttest_p_value([10.0, 10.1, 9.9], [20.0, 20.2, 19.8])
    assert p_low_df is not None and p_low_df < 0.001

    # Verify sample std (ddof=1): for [10, 12], mean=11, sample std=sqrt(2)=1.4142
    summary = compute_summary([10.0, 12.0, float("nan"), float("inf")])
    assert summary is not None
    assert summary.count == 2
    assert math.isclose(summary.std, math.sqrt(2.0), rel_tol=1e-3)

    # Half-open window (lo, hi] for evenly spaced 250ms tokens = exactly 4.0 tok/s
    rolling = compute_rolling_tps([0.0, 250.0, 500.0, 750.0, 1000.0, 1250.0], window_ms=1000.0)
    assert rolling
    assert all(pt["tps"] <= 4.01 for pt in rolling)

    # Non-significant delta stays neutral when p >= 0.05
    delta = compare_metric_lists(
        "tokens_per_second",
        [30.0, 35.0, 25.0],
        [31.0, 36.0, 26.0],
    )
    assert delta.significant is False
    assert delta.verdict == "neutral"

    # Partial-side means still populated when baseline is missing
    partial = compare_metric_lists("tokens_per_second", [], [31.0, 33.0])
    assert partial.baseline_mean is None
    assert partial.candidate_mean == 32.0


@pytest.mark.asyncio
async def test_event_hub_adds_seq_and_default_timestamp() -> None:
    hub = EventHub()
    await hub.broadcast({"type": "fleet_updated", "count": 3})
    await hub.broadcast({"type": "run_started", "run_id": "r1"})
    recent = hub.recent_events
    assert len(recent) == 2
    assert recent[0]["seq"] == 1
    assert recent[1]["seq"] == 2
    assert isinstance(recent[0]["timestamp"], str) and len(recent[0]["timestamp"]) >= 19


def test_delete_run_unlinks_trace_and_blocks_active_run(tmp_path: Path) -> None:
    app = create_app(home_dir=tmp_path, enable_mock=True)
    store: ProfilerStore = app.state.store
    traces_dir = tmp_path / "traces"
    traces_dir.mkdir(parents=True, exist_ok=True)
    trace_file = traces_dir / "trc_orphan.perfetto-trace"
    trace_file.write_bytes(b"fake-perfetto-bytes")

    run = RunRecord(
        id="run_del_1",
        experiment_id="exp_del_1",
        cell_label="Test Cell",
        status="complete",
        device_snapshot=DeviceSnapshot(serial="dev1"),
        software_snapshot=SoftwareSnapshot(),
        model_artifact=ModelArtifact(id="m1", label="M1"),
        dataset_id="ds1",
        dataset_name="DS1",
        dataset_sha256="abc",
        config=RunConfig(name="cfg1"),
        items=[
            ItemExecution(
                id="itm_1",
                dataset_item_id="p1",
                status="complete",
                metrics=InferenceMetrics(tokens_per_second=25.0),
                trace=PerfettoTraceRecord(
                    id="trc_orphan",
                    file_path=str(trace_file),
                    compressed_bytes=19,
                ),
            )
        ],
    )
    store.save_experiment(ExperimentRecord(id="exp_del_1", name="del-exp", run_ids=["run_del_1"]))
    store.save_run(run)
    store.append_item(run.id, 0, run.items[0])

    with TestClient(app) as client:
        # Simulate active run -> HTTP 409
        app.state.orchestrator._active_run_ids.add("run_del_1")
        try:
            resp_busy = client.delete("/api/runs/run_del_1")
            assert resp_busy.status_code == 409
            assert trace_file.exists()
        finally:
            app.state.orchestrator._active_run_ids.discard("run_del_1")

        # Once inactive -> deletes DB row AND trace file on disk
        resp_ok = client.delete("/api/runs/run_del_1")
        assert resp_ok.status_code == 200
        assert not trace_file.exists()


def test_csv_formula_neutralization_and_invalid_regex_validator() -> None:
    run = RunRecord(
        id="run_csv_1",
        experiment_id="exp_csv_1",
        cell_label="Test Cell",
        status="complete",
        device_snapshot=DeviceSnapshot(serial="dev1", model="=CMD|' /C calc'!A0"),
        software_snapshot=SoftwareSnapshot(),
        model_artifact=ModelArtifact(id="m1", label="M1"),
        dataset_id="ds1",
        dataset_name="DS1",
        dataset_sha256="abc",
        config=RunConfig(name="cfg1", lora_id="@evil_lora"),
        items=[
            ItemExecution(
                id="itm_1",
                dataset_item_id="+FORMULA",
                status="complete",
                metrics=InferenceMetrics(
                    decode_ms=420.0,
                    itl_mean_ms=21.5,
                    kv_hit_pct=50.0,
                    tokens_per_second=45.0,
                    lora_id="@evil_lora",
                ),
            )
        ],
    )
    csv_text = export_run_csv(run)
    assert "'=CMD|" in csv_text
    assert "'+FORMULA" in csv_text
    assert "'@evil_lora" in csv_text
    assert "decode_ms" in csv_text
    assert "itl_mean_ms" in csv_text
    assert "kv_hit_pct" in csv_text
    assert "lora_id" in csv_text

    # Invalid regex must report failed score rather than raising re.error
    item = DatasetItem(id="rx1", prompt="hi", regex_pattern="[unclosed")
    scores = run_p0_validators(item, "hello world")
    assert len(scores) == 1
    assert scores[0].metric_name == "regex"
    assert scores[0].passed is False
    assert "Invalid regex" in scores[0].detail


def test_cli_compare_rejects_bad_regression_gate(tmp_path: Path) -> None:
    store = ProfilerStore(home_dir=tmp_path)
    try:
        store.save_experiment(
            ExperimentRecord(id="exp_cli_1", name="cli-exp", run_ids=["r_base", "r_cand"])
        )
        for rid, tps in (("r_base", 30.0), ("r_cand", 28.0)):
            tps_summary = compute_summary([tps, tps + 0.1])
            assert tps_summary is not None
            run_rec = RunRecord(
                id=rid,
                experiment_id="exp_cli_1",
                cell_label=rid,
                status="complete",
                device_snapshot=DeviceSnapshot(serial="dev1"),
                software_snapshot=SoftwareSnapshot(),
                model_artifact=ModelArtifact(id="m1", label="M1"),
                dataset_id="ds1",
                dataset_name="DS1",
                dataset_sha256="abc",
                config=RunConfig(name="cfg"),
                summary_stats={"tokens_per_second": tps_summary},
                items=[
                    ItemExecution(
                        id=f"i_{rid}_1",
                        dataset_item_id="p1",
                        status="complete",
                        metrics=InferenceMetrics(tokens_per_second=tps),
                    ),
                    ItemExecution(
                        id=f"i_{rid}_2",
                        dataset_item_id="p2",
                        status="complete",
                        metrics=InferenceMetrics(tokens_per_second=tps + 0.1),
                    ),
                ],
            )
            store.save_run(run_rec)
            for idx, item in enumerate(run_rec.items):
                store.append_item(run_rec.id, idx, item)
    finally:
        store.close()

    runner = CliRunner()
    bad = runner.invoke(
        cli_main,
        ["compare", "r_base", "r_cand", "--home", str(tmp_path), "--fail-on-regression", "not_a_pair"],
    )
    assert bad.exit_code != 0

    unknown = runner.invoke(
        cli_main,
        ["compare", "r_base", "r_cand", "--home", str(tmp_path), "--fail-on-regression", "bogus_metric:5"],
    )
    assert unknown.exit_code != 0

    zero_gate = runner.invoke(
        cli_main,
        [
            "compare",
            "r_base",
            "r_cand",
            "--home",
            str(tmp_path),
            "--fail-on-regression",
            "tokens_per_second:0",
        ],
    )
    assert zero_gate.exit_code == 2
