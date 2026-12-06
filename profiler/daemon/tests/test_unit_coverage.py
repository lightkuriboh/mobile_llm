"""Comprehensive unit tests targeting 90%+ coverage across all daemon modules."""

from __future__ import annotations

import asyncio
import struct
from pathlib import Path
from typing import Any
from unittest.mock import AsyncMock, MagicMock, patch

import httpx
import pytest
from click.testing import CliRunner
from fastapi.testclient import TestClient

from mllm_profiler.api import create_app
from mllm_profiler.cli import main as cli_main
from mllm_profiler.db import ProfilerStore
from mllm_profiler.harness.app_harness import AppHarnessAdapter
from mllm_profiler.harness.native_cli_harness import NativeCliHarnessAdapter
from mllm_profiler.models import (
    DatasetItem,
    DatasetTurn,
    DeviceSnapshot,
    HarnessConfig,
    HygienePolicy,
    ModelArtifact,
    PerfettoConfig,
    RunConfig,
)
from mllm_profiler.orchestrator import DeviceManager, ExperimentOrchestrator
from mllm_profiler.reports import build_comparison_report
from mllm_profiler.stats import (
    compare_metric_lists,
    compute_itl_metrics,
    compute_rolling_tps,
    compute_summary,
    welch_ttest_p_value,
)
from mllm_profiler.sync import (
    ArtifactSyncManager,
    compute_file_sha256,
    inspect_gguf_header,
    load_jsonl_dataset,
    seed_defaults,
)
from mllm_profiler.telemetry.collector import HealthCollector
from mllm_profiler.telemetry.perfetto import PerfettoManager, build_pbtx_config
from mllm_profiler.transport.adb import AdbTransport, _map_thermal_status, _parse_kb, _safe_int
from mllm_profiler.transport.ios_stub import IosTransportStub
from mllm_profiler.transport.mock import MockTransport
from mllm_profiler.validators import (
    run_p0_validators,
    validate_exact_match,
    validate_json,
    validate_json_schema,
    validate_regex,
    validate_token_parity,
)

# ---------------------------------------------------------------------------
# 1. ADB Transport Unit Tests (Mocked Subprocess)
# ---------------------------------------------------------------------------


def test_adb_helper_parsers() -> None:
    assert _parse_kb("MemTotal:       16384000 kB") == 16384000
    assert _parse_kb("no digits") == 0
    assert _safe_int("temperature: 345") == 345
    assert _safe_int("abc") is None
    assert _map_thermal_status("0") == "NONE"
    assert _map_thermal_status("3") == "SEVERE"
    assert _map_thermal_status("MODERATE") == "MODERATE"
    assert _map_thermal_status("weird") == "UNKNOWN"


@pytest.mark.asyncio
async def test_adb_transport_discovery_probe_health_hygiene_and_sync(tmp_path: Path) -> None:
    adb = AdbTransport(adb_path="/usr/bin/env")

    async def fake_run_adb(args: list[str], timeout_sec: float = 30.0) -> tuple[int, str, str]:
        if args == ["devices", "-l"]:
            return (
                0,
                "List of devices attached\n"
                "USB12345               device product:mustang model:Pixel_10\n"
                "192.168.1.9:5555       device product:pa3q\n"
                "emulator-5554          device product:sdk_gphone\n"
                "OFFLINE1               offline\n",
                "",
            )
        if args[:2] == ["connect", "192.168.1.9:5555"]:
            return 0, "connected to 192.168.1.9:5555", ""
        if len(args) >= 3 and args[2] == "tcpip":
            return 0, "restarting in TCP mode port: 5555", ""
        if len(args) >= 3 and args[2] in ("push", "pull", "forward"):
            return 0, "", ""
        if len(args) >= 4 and args[2] == "shell":
            cmd = args[3]
            if "ro.product.manufacturer" in cmd:
                return (
                    0,
                    "ro.product.manufacturer=Google\n"
                    "ro.product.brand=google\n"
                    "ro.product.model=Pixel 10 Pro\n"
                    "ro.product.device=mustang\n"
                    "ro.soc.model=Tensor G5\n"
                    "ro.hardware=mustang\n"
                    "ro.product.cpu.abilist=arm64-v8a\n"
                    "ro.build.fingerprint=google/mustang/release-keys\n",
                    "",
                )
            if "nproc;" in cmd:
                return (
                    0,
                    "8\n"
                    "Features : fp asimd asimddp i8mm bf16 sve2\n"
                    "CORE:820000:2150000:1400000\n"
                    "CORE:820000:2150000:1400000\n"
                    "CORE:940000:3050000:2200000\n"
                    "CORE:1050000:3780000:2900000\n",
                    "",
                )
            if "MemTotal|MemAvailable|SwapTotal" in cmd:
                return (
                    0,
                    "MemTotal:       16384000 kB\n"
                    "MemAvailable:   10240000 kB\n"
                    "SwapTotal:       4096000 kB\n"
                    "/dev/block/dm-0 200000000 50000000 150000000 25% /data\n"
                    "GLES: Imagination PowerVR DXT\n"
                    "feature:android.hardware.vulkan.version=4206877\n"
                    "/dev/edgetpu\n"
                    "level: 85\n"
                    "temperature: 335\n"
                    "status: 2\n"
                    "USB powered: true\n"
                    "Current status: 0\n",
                    "",
                )
            if "ro.build.version.release" in cmd:
                return (
                    0,
                    "rel=16\nsdk=36\nfp=google/mustang\npatch=2026-11-05\n"
                    "kernel=6.6.48\nselinux=Enforcing\nsu=\n",
                    "",
                )
            if "dumpsys package" in cmd:
                return 0, "    versionName=0.1.0\n", ""
            if "head -n 1 /proc/stat" in cmd:
                return (
                    0,
                    "cpu  1000 0 500 2500 0 0 0 0\n"
                    "MemTotal: 16384000 kB\n"
                    "MemAvailable: 9216000 kB\n"
                    "TOTAL PSS: 1536000 TOTAL RSS: 1843200\n"
                    "Graphics: 512000 0 0\n"
                    "GPU_PCT:62%\n"
                    "GPU_HZ:900000000\n"
                    "TPU_PCT:75\n"
                    "temperature: 342\n"
                    "voltage: 4100\n"
                    "current now: -950000\n"
                    "Current status: 1\n",
                    "",
                )
            if "sha256sum" in cmd:
                return 0, f"{'a' * 64}  /remote/file\n", ""
            if "ip -f inet" in cmd:
                return 0, "192.168.1.9\n", ""
            if "dumpsys activity exit-info" in cmd:
                return 0, "reason=LOW_MEMORY", ""
            if "logcat" in cmd:
                return 0, "lowmemorykiller: killed process", ""
            if "settings get" in cmd:
                return 0, "0\n", ""
        return 0, "", ""

    with patch.object(adb, "_run_adb", side_effect=fake_run_adb):
        serials = await adb.discover_serials()
        assert serials == [
            ("USB12345", "usb"),
            ("192.168.1.9:5555", "wireless"),
            ("emulator-5554", "emulator"),
        ]

        dev = await adb.probe_device("USB12345")
        assert dev.is_google_pixel is True
        assert dev.pixel_tpu_detected is True
        assert dev.cpu_cores == 8
        assert len(dev.cpu_clusters) == 3
        assert "asimddp" in dev.cpu_isa
        assert dev.battery_temp_c == 33.5
        assert dev.usb_powered is True
        assert dev.charging_state == "CHARGING"

        sw = await adb.probe_software("USB12345", package_id="dev.localchat.mobile_llm_app")
        assert sw.sdk_int == 36
        assert sw.engine_versions["app_package"] == "0.1.0"

        # Two samples so CPU delta is computed on the second call
        await adb.sample_health("USB12345", t_ms=0)
        s2 = await adb.sample_health("USB12345", t_ms=250)
        assert s2.app_rss_mb == 1800.0
        assert s2.app_pss_mb == 1500.0
        assert s2.vulkan_mem_mb == 500.0
        assert s2.gpu_percent == 62.0
        assert s2.gpu_mhz == 900
        assert s2.tpu_percent == 75.0
        assert s2.power_w is not None and s2.power_w > 0

        assert await adb.remote_sha256("USB12345", "/remote/file") == "a" * 64
        f = tmp_path / "dummy.bin"
        f.write_bytes(b"hello")
        await adb.push_file("USB12345", f, "/data/local/tmp/dummy.bin")
        await adb.pull_file("USB12345", "/data/local/tmp/dummy.bin", tmp_path / "pulled.bin")
        await adb.forward_port("USB12345", 18800, 18765)
        await adb.remove_forward("USB12345", 18800)

        prior = await adb.apply_hygiene(
            "USB12345", HygienePolicy(airplane_mode=True, screen_brightness=30)
        )
        assert prior["airplane_mode_on"] == "0"
        await adb.restore_hygiene("USB12345", prior)

        reason, tail = await adb.check_crash_reason("USB12345", "dev.localchat.mobile_llm_app")
        assert reason == "oom_killed"
        assert "lowmemorykiller" in tail

        ok_w, _ = await adb.enable_wireless_tcpip("USB12345", port=5555)
        assert ok_w is True


# ---------------------------------------------------------------------------
# 2. iOS Stub & Mock Transport Tests
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_ios_stub_and_mock_transport(tmp_path: Path) -> None:
    ios = IosTransportStub()
    assert await ios.discover_serials() == []
    assert await ios.remote_sha256("s", "/p") is None
    assert await ios.apply_hygiene("s", HygienePolicy()) == {}
    await ios.restore_hygiene("s", {})
    status, _ = await ios.check_crash_reason("s", "pkg")
    assert status == "error"
    for coro in [
        ios.probe_device("s"),
        ios.probe_software("s"),
        ios.sample_health("s", 0),
        ios.shell("s", "ls"),
        ios.push_file("s", tmp_path / "a", "/b"),
        ios.pull_file("s", "/b", tmp_path / "a"),
        ios.forward_port("s", 1, 2),
        ios.remove_forward("s", 1),
    ]:
        with pytest.raises(NotImplementedError):
            await coro

    mock = MockTransport(enabled=True)
    mock.heat_device("mock-pixel-10-pro", 3.0)
    cooled = mock.cool_device("mock-pixel-10-pro", 2.0)
    assert cooled >= 30.5
    hs = await mock.sample_health("mock-pixel-10-pro", t_ms=100)
    assert hs.pixel_tpu_detected is True
    assert await mock.shell("mock-pixel-10-pro", "echo ok") == (0, "", "")
    await mock.push_file("mock-pixel-10-pro", tmp_path / "x", "/y")
    await mock.pull_file("mock-pixel-10-pro", "/y", tmp_path / "x")
    await mock.forward_port("mock-pixel-10-pro", 1, 2)
    await mock.remove_forward("mock-pixel-10-pro", 1)
    assert (await mock.check_crash_reason("mock-pixel-10-pro", "pkg"))[0] == "oom_killed"


# ---------------------------------------------------------------------------
# 3. Mode A (App) & Mode B (Native CLI) Harness Tests (Non-Mock Paths)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_app_harness_real_http_protocol() -> None:
    adapter = AppHarnessAdapter()
    transport = AsyncMock()
    transport.forward_port = AsyncMock()
    transport.remove_forward = AsyncMock()
    transport.shell = AsyncMock(return_value=(0, "", ""))
    transport.check_crash_reason = AsyncMock(return_value=("native_crash", "SIGSEGV"))

    dev = DeviceSnapshot(serial="USB1", model="Pixel", total_ram_mb=12000)
    model = ModelArtifact(id="e2bQ4", label="Gemma 4 E2B", bytes=3_000_000_000)
    cfg = RunConfig(harness=HarnessConfig(mode="app", flags={"package_id": "dev.test"}))
    turn = DatasetTurn(prompt="Hello mobile LLM")

    health_resp = MagicMock(status_code=200)
    run_resp = MagicMock(status_code=200)
    run_resp.raise_for_status = MagicMock()
    run_resp.json.return_value = {
        "status": "complete",
        "answer": "Hello back!",
        "elapsedMs": 1200.0,
        "ttftMs": 180.0,
        "tokenTimestampsMs": [180.0, 210.0, 240.0, 270.0],
        "phaseMarkers": [{"name": "mllm_prefill", "start_ms": 0.0, "end_ms": 180.0}],
        "healthSamples": [{"t": 0, "rss": 1400.0, "cpu": 45.0, "temp": 33.0, "th": "NONE"}],
        "metrics": {
            "backend": "vulkan",
            "inputTokens": 40,
            "cachedPromptTokens": 20,
            "outputTokens": 4,
            "prefillMs": 150.0,
            "engineTtftMs": 160.0,
            "tokensPerSecond": 33.3,
            "peakRssMb": 1450.0,
        },
    }

    fake_client = AsyncMock()
    fake_client.__aenter__.return_value = fake_client
    fake_client.get.return_value = health_resp
    fake_client.post.return_value = run_resp

    with patch("mllm_profiler.harness.app_harness.httpx.AsyncClient", return_value=fake_client):
        await adapter.prepare(transport, "USB1", model, cfg)
        out = await adapter.execute_turn(
            transport, "USB1", dev, model, cfg, turn, [], "Sys", 0, 1, True
        )
        assert out.status == "complete"
        assert out.output_text == "Hello back!"
        assert out.metrics.kv_hit_pct == 50.0
        assert out.metrics.prefill_tps is not None
        assert len(out.health_samples) == 1

        # Timeout path
        fake_client.post.side_effect = httpx.TimeoutException("slow")
        out_to = await adapter.execute_turn(
            transport, "USB1", dev, model, cfg, turn, [], "Sys", 0, 1, False
        )
        assert out_to.status == "timeout"

        # Crash path
        fake_client.post.side_effect = RuntimeError("connection reset")
        out_err = await adapter.execute_turn(
            transport, "USB1", dev, model, cfg, turn, [], "Sys", 0, 1, False
        )
        assert out_err.status == "native_crash"

        fake_client.post.side_effect = None
        await adapter.reset_session(transport, "USB1", cfg, unload_model=True)
        await adapter.teardown(transport, "USB1", cfg)
        transport.remove_forward.assert_awaited_once()


@pytest.mark.asyncio
async def test_native_cli_harness_real_shell_paths(tmp_path: Path) -> None:
    adapter = NativeCliHarnessAdapter()
    local_bin = tmp_path / "llama-cli"
    local_bin.write_bytes(b"ELF")

    transport = AsyncMock()
    transport.push_file = AsyncMock()
    stderr_perf = (
        "llama_perf_context_print: load time = 500.0 ms\n"
        "llama_perf_context_print: prompt eval time = 200.0 ms / 50 tokens (4.0 ms per token, 250.0 tokens per second)\n"
        "llama_perf_context_print: eval time = 1000.0 ms / 40 runs (25.0 ms per token, 40.0 tokens per second)\n"
    )
    transport.shell = AsyncMock(return_value=(0, "Generated answer", stderr_perf))

    dev = DeviceSnapshot(serial="USB1", model="Galaxy", total_ram_mb=12000)
    model = ModelArtifact(id="e2bQ4", label="Gemma", bytes=3_000_000_000)
    cfg = RunConfig(
        backend="vulkan",
        threads=4,
        kv_cache_type="q8_0",
        harness=HarnessConfig(
            mode="native_cli",
            flags={
                "runner": "llama-cli",
                "local_binary_path": str(local_bin),
                "ld_library_path": "/data/local/tmp/lib",
                "extra_args": ["--no-mmap"],
            },
        ),
    )
    turn = DatasetTurn(prompt="Hi")

    await adapter.prepare(transport, "USB1", model, cfg)
    transport.push_file.assert_awaited_once()

    out = await adapter.execute_turn(
        transport, "USB1", dev, model, cfg, turn, [], "Sys", 0, 1, True
    )
    assert out.status == "complete"
    assert out.metrics.tokens_per_second == 40.0

    # llama-bench mode
    cfg_bench = cfg.model_copy(
        update={"harness": HarnessConfig(mode="native_cli", flags={"runner": "llama-bench"})}
    )
    out_b = await adapter.execute_turn(
        transport, "USB1", dev, model, cfg_bench, turn, [], "Sys", 0, 1, False
    )
    assert out_b.status == "complete"

    # Error exit codes: timeout (124), OOM (137), crash (139)
    for code, expected in [(124, "timeout"), (137, "oom_killed"), (139, "native_crash")]:
        transport.shell = AsyncMock(return_value=(code, "", "failed"))
        res = await adapter.execute_turn(
            transport, "USB1", dev, model, cfg, turn, [], "Sys", 0, 1, False
        )
        assert res.status == expected

    await adapter.reset_session(transport, "USB1", cfg)
    await adapter.teardown(transport, "USB1", cfg)


# ---------------------------------------------------------------------------
# 4. Telemetry Collector, Perfetto Manager & Asset Sync Tests
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_health_collector_and_perfetto_manager(tmp_path: Path) -> None:
    mock = MockTransport(enabled=True)
    seen: list[Any] = []

    async def on_s(sample: Any) -> None:
        seen.append(sample)

    coll = HealthCollector(mock, "mock-pixel-10-pro", interval_ms=100, on_sample=on_s)
    await coll.start()
    await asyncio.sleep(0.18)
    samples = await coll.stop()
    assert len(samples) >= 1
    assert len(seen) == len(samples)

    pm = PerfettoManager(tmp_path / "traces")
    assert build_pbtx_config("off") == ""
    assert "heapprofd" in build_pbtx_config("native_alloc")
    assert pm.should_capture(PerfettoConfig(preset="off"), 0, False) is False
    assert pm.should_capture(PerfettoConfig(preset="standard"), 0, True) is False
    assert pm.should_capture(PerfettoConfig(preset="standard", retention="representative_only"), 1, False) is False
    assert pm.should_retain(PerfettoConfig(preset="standard", retention="all"), 5, 100.0, 20.0, "complete") is True
    assert pm.should_retain(PerfettoConfig(preset="standard", retention="anomalies_only"), 0, 6000.0, 20.0, "complete") is True
    assert pm.should_retain(PerfettoConfig(preset="standard", retention="anomalies_only"), 0, 100.0, 20.0, "complete") is False
    assert pm.should_retain(PerfettoConfig(preset="standard", retention="representative_only"), 0, 100.0, 20.0, "complete") is True

    # Non-mock Perfetto capture & pull lifecycle
    fake_t = AsyncMock()
    fake_t.push_file = AsyncMock()
    fake_t.shell = AsyncMock(return_value=(0, "99123\n", ""))

    async def fake_pull(serial: str, remote: str, local: Path) -> None:
        local.write_bytes(b"PERFETTO_DATA")

    fake_t.pull_file = AsyncMock(side_effect=fake_pull)
    handle = await pm.start_capture(fake_t, "USB1", PerfettoConfig(preset="standard"), "dev.pkg")
    assert handle["pid"] == "99123"
    rec = await pm.stop_and_save(
        fake_t, "USB1", handle, retain=True, phase_markers=[], duration_ms=500.0
    )
    assert rec is not None and rec.compressed_bytes == 13
    dropped = await pm.stop_and_save(
        fake_t, "USB1", handle, retain=False, phase_markers=[], duration_ms=500.0
    )
    assert dropped is None


@pytest.mark.asyncio
async def test_sync_gguf_header_and_device_push(tmp_path: Path) -> None:
    gguf_file = tmp_path / "mini.gguf"
    gguf_file.write_bytes(b"GGUF" + struct.pack("<IQQ", 3, 12, 5) + b"\x00" * 32)
    info = inspect_gguf_header(gguf_file)
    assert info["gguf_version"] == 3
    assert info["tensor_count"] == 12
    sha = compute_file_sha256(gguf_file)
    assert len(sha) == 64

    ds_file = tmp_path / "ds.jsonl"
    ds_file.write_text('{"prompt": "hello"}\n\n{"id":"p2","prompt":"world"}\n', encoding="utf-8")
    ds = load_jsonl_dataset(ds_file)
    assert ds.item_count == 2

    sync = ArtifactSyncManager(max_concurrent_pushes=2)
    model = ModelArtifact(id="mini", label="Mini", local_path=str(gguf_file), sha256=sha)
    fake_t = AsyncMock()
    fake_t.remote_sha256 = AsyncMock(return_value=sha)
    assert (await sync.sync_model_if_local(fake_t, "USB1", model))["status"] == "cached"

    fake_t.remote_sha256 = AsyncMock(return_value=None)
    fake_t.push_file = AsyncMock()
    assert (await sync.sync_model_if_local(fake_t, "USB1", model))["status"] == "pushed"
    fake_t.push_file.assert_awaited_once()


# ---------------------------------------------------------------------------
# 5. Edge Cases for Stats, Validators, DB, Orchestrator Control, API & CLI
# ---------------------------------------------------------------------------


def test_stats_validators_and_db_edge_cases(tmp_path: Path) -> None:
    assert compute_summary([]) is None
    assert compute_itl_metrics([100.0])["itl_mean_ms"] is None
    assert compute_rolling_tps([100.0]) == []
    assert welch_ttest_p_value([1.0], [2.0]) is None
    assert welch_ttest_p_value([5.0, 5.0, 5.0], [5.0, 5.0, 5.0]) == 1.0
    assert compare_metric_lists("ttft_ms", [], []).verdict == "neutral"
    assert compare_metric_lists("tokens_per_second", [10.0, 10.0, 10.0], [20.0, 20.0, 20.0]).verdict == "improved"
    assert compare_metric_lists("ttft_ms", [100.0, 100.0, 100.0], [200.0, 200.0, 200.0]).verdict == "regressed"

    assert validate_json("```json\n{\"a\": 1}\n```").passed is True
    assert validate_json("42").passed is False
    assert validate_json("not json").passed is False
    assert validate_json_schema("[]", {"type": "array"}).passed is True
    assert validate_json_schema("{}", {"type": "array"}).passed is False
    assert validate_json_schema("[]", {"type": "object"}).passed is False
    assert validate_json_schema("bad", {"type": "object"}).passed is False
    assert validate_exact_match(" Hanoi ", "hanoi").passed is True
    assert validate_regex("tok/s = 42.5", r"42\.5").passed is True
    assert validate_token_parity("", "").passed is True
    assert validate_token_parity("a b c", "a b d").passed is False

    item = DatasetItem(
        id="e1",
        prompt="hi",
        expected_answer="yes",
        validators=["exact_match"],
    )
    assert run_p0_validators(item, "YES")[0].passed is True

    store = ProfilerStore(home_dir=tmp_path)
    store.set_device_alias("S1", "Lab Pixel", ["flagship"])
    assert store.get_device_alias("S1") == ("Lab Pixel", ["flagship"])
    assert store.get_device_alias("UNKNOWN") == ("", [])
    assert store.delete_run("missing") is False
    store.close()

    with pytest.raises(ValueError):
        build_comparison_report([])


@pytest.mark.asyncio
async def test_orchestrator_preflight_errors_and_control(tmp_path: Path) -> None:
    store = ProfilerStore(home_dir=tmp_path)
    seed_defaults(store)
    dm = DeviceManager(store, enable_mock=True)
    orch = ExperimentOrchestrator(store, dm)

    bad_manifest = {
        "experiment": {"name": "bad_checks", "hygiene": {"min_battery_pct": 99}},
        "datasets": {"missing_ds": {"path": "/nonexistent/ds.jsonl"}},
        "configs": {
            "bad_cfg": {
                "engine": "llama_cpp",
                "backend": "npu",
                "threads": 32,
                "speculative_mode": "mtp",
            }
        },
        "matrix": [
            {"device": "offline-dev", "runs": [{"model": "e4bQ4", "config": "bad_cfg", "dataset": "missing_ds"}]},
            {
                "device": "mock-pixel-10-pro",
                "runs": [
                    {"model": "no_such_model", "config": "bad_cfg", "dataset": "missing_ds"},
                    {"model": "e4bQ4", "config": "bad_cfg", "dataset": "missing_ds"},
                ],
            },
        ],
    }
    manifest, _ = orch.parse_manifest(bad_manifest)
    pf = await orch.preflight(manifest)
    assert pf.valid is False
    codes = {i.code for i in pf.issues}
    assert {"DEVICE_OFFLINE", "LOW_BATTERY", "MODEL_NOT_FOUND", "DATASET_NOT_FOUND", "THREAD_OVERSUBSCRIPTION", "BACKEND_UNSUPPORTED", "MTP_UNSUPPORTED"} <= codes

    # Test pause / resume / cancel controls on an active experiment
    assert await orch.control("nonexistent", "pause") is False
    valid_manifest = {
        "experiment": {"name": "ctrl_test"},
        "datasets": {},
        "configs": {"c1": {"engine": "llama_cpp", "backend": "cpu", "execution": {"repeats": 1}}},
        "matrix": [
            {
                "device": "mock-pixel-10-pro",
                "runs": [{"model": "qwen3_06b_q8", "config": "c1", "dataset": "starter_text_throughput"}],
            }
        ],
    }
    exp = await orch.start_experiment(valid_manifest, wait=False)
    assert await orch.control(exp.id, "pause") is True
    assert await orch.control(exp.id, "resume") is True
    assert await orch.control(exp.id, "cancel", device_serial="mock-pixel-10-pro") is True
    assert await orch.control(exp.id, "cancel") is True
    await asyncio.sleep(0.2)


def test_api_additional_routes_and_cli_commands(tmp_path: Path) -> None:
    app = create_app(home_dir=tmp_path, enable_mock=False)
    client = TestClient(app)

    # Toggle mock on via API
    assert client.post("/api/devices/mock", json={"enabled": True}).json()["mock_fleet_enabled"] is True
    assert client.put("/api/devices/mock-pixel-10-pro/alias", json={"alias": "P10", "tags": ["lab"]}).status_code == 200
    assert client.get("/api/devices/mock-pixel-10-pro/software").json()["sdk_int"] == 36

    # Register custom model
    reg = client.post(
        "/api/models",
        json={"id": "custom_m1", "label": "Custom 1B", "bytes": 500_000_000},
    )
    assert reg.status_code == 200

    # Validation error routes
    assert client.post("/api/devices/wireless", json={}).status_code == 400
    assert client.post("/api/datasets", json={"id": "bad", "name": "Bad", "jsonl_content": "{bad"}).status_code == 400
    assert client.post("/api/compare", json={"run_ids": ["only_one"]}).status_code == 400
    assert client.get("/api/runs/missing").status_code == 404
    assert client.get("/api/experiments/missing").status_code == 404
    assert client.get("/api/traces/missing/raw").status_code == 404
    assert client.delete("/api/runs/missing").status_code == 404

    # Run 2 cells, test all export formats, experiment detail, delete, and websocket
    sample_yaml = client.get("/api/experiments/sample").json()["yaml"]
    exp = client.post("/api/experiments/run", json={"manifest_yaml": sample_yaml, "wait": True}).json()
    assert client.get(f"/api/experiments/{exp['id']}").status_code == 200
    assert len(client.get("/api/experiments").json()) >= 1
    assert len(client.get("/api/runs").json()) >= 2
    assert len(client.get("/api/events/recent").json()) >= 1

    r0 = exp["run_ids"][0]
    for fmt in ("markdown", "csv", "jsonl", "json", "bundle"):
        assert client.get(f"/api/runs/{r0}/export?format={fmt}").status_code == 200

    assert client.delete(f"/api/runs/{r0}").json()["deleted"] is True

    # CLI commands via Click CliRunner
    runner = CliRunner()
    env = {"MLLM_PROFILER_HOME": str(tmp_path / "cli_home")}
    res_dev = runner.invoke(cli_main, ["devices", "--mock", "--json-out"], env=env)
    assert res_dev.exit_code == 0 and "mock-pixel-10-pro" in res_dev.output

    sample_path = Path(__file__).resolve().parents[2] / "examples" / "sample_experiment.yaml"
    res_val = runner.invoke(cli_main, ["validate", str(sample_path), "--mock"], env=env)
    assert res_val.exit_code == 0 and "Preflight valid=True" in res_val.output

    out_dir = tmp_path / "cli_exports"
    res_run = runner.invoke(
        cli_main, ["run", str(sample_path), "--mock", "--out", str(out_dir)], env=env
    )
    assert res_run.exit_code == 0 and "finished with status=complete" in res_run.output

    cli_store = ProfilerStore(home_dir=tmp_path / "cli_home")
    cli_runs = cli_store.list_runs()
    assert len(cli_runs) >= 2
    res_cmp = runner.invoke(
        cli_main, ["compare", cli_runs[0].id, cli_runs[1].id], env=env
    )
    assert res_cmp.exit_code == 0 and "baseline_run_id" in res_cmp.output

    exp_file = tmp_path / "single.mllmrun.zip"
    res_exp = runner.invoke(
        cli_main,
        ["export", cli_runs[0].id, "--format", "bundle", "--out", str(exp_file)],
        env=env,
    )
    assert res_exp.exit_code == 0 and exp_file.exists()
    cli_store.close()
