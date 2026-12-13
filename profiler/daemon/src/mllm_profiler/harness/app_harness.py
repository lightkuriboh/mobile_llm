"""Mode A: Pocket Chat instrumented app harness over `adb forward` HTTP control protocol."""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import math
import random
import re
import shlex
import socket
from typing import Any

import httpx

from ..models import (
    DatasetTurn,
    DeviceSnapshot,
    HealthSample,
    InferenceMetrics,
    ModelArtifact,
    RunConfig,
)
from ..stats import compute_itl_metrics
from ..transport.base import DeviceTransport
from ..transport.mock import MockTransport
from .base import HarnessAdapter, HarnessTurnOutput

logger = logging.getLogger(__name__)
REMOTE_HARNESS_PORT = 18765
_SAFE_COMPONENT_RE = re.compile(r"^[A-Za-z0-9_./-]+$")


def _find_free_local_port(preferred: int) -> int:
    for port in (preferred, 0):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                s.bind(("127.0.0.1", port))
                return int(s.getsockname()[1])
        except OSError:
            continue
    return preferred


class AppHarnessAdapter(HarnessAdapter):
    """Drives Pocket Chat (`tool/profiler_harness.dart`) on Android via `adb forward`."""

    mode = "app"

    def __init__(self) -> None:
        self._forwarded_ports: dict[str, int] = {}
        self._next_port = 18800

    def _alloc_port(self, serial: str) -> int:
        if serial not in self._forwarded_ports:
            chosen = _find_free_local_port(self._next_port)
            self._forwarded_ports[serial] = chosen
            self._next_port = max(self._next_port + 1, chosen + 1)
            if self._next_port > 60000:
                self._next_port = 18800
        return self._forwarded_ports[serial]

    async def prepare(
        self,
        transport: DeviceTransport,
        serial: str,
        model: ModelArtifact,
        config: RunConfig,
    ) -> None:
        if isinstance(transport, MockTransport):
            return
        local_port = self._alloc_port(serial)
        pkg = str(config.harness.flags.get("package_id", "dev.localchat.mobile_llm_app"))
        activity = str(config.harness.flags.get("activity", f"{pkg}/.MainActivity"))
        if not _SAFE_COMPONENT_RE.match(activity):
            raise ValueError(f"Invalid Android activity component: {activity!r}")
        await transport.forward_port(serial, local_port, REMOTE_HARNESS_PORT)
        # Launch harness activity if not already responding
        async with httpx.AsyncClient(timeout=3.0) as client:
            try:
                resp = await client.get(f"http://127.0.0.1:{local_port}/health")
                if resp.status_code == 200:
                    return
            except Exception:
                logger.debug("Harness /health not ready on %s; launching %s", serial, activity)
            await transport.shell(
                serial,
                f"am start -n {shlex.quote(activity)} --ez profiler_mode true",
                timeout_sec=10.0,
            )
            # Wait up to 12 seconds for local HTTP harness server to bind
            for _ in range(24):
                await asyncio.sleep(0.5)
                try:
                    resp = await client.get(f"http://127.0.0.1:{local_port}/health")
                    if resp.status_code == 200:
                        return
                except Exception:
                    continue
        raise RuntimeError(
            f"Pocket Chat profiler harness on {serial} did not respond on port {REMOTE_HARNESS_PORT}. "
            "Build and install with: flutter build apk --release -t tool/profiler_harness.dart"
        )

    async def execute_turn(
        self,
        transport: DeviceTransport,
        serial: str,
        device: DeviceSnapshot,
        model: ModelArtifact,
        config: RunConfig,
        turn: DatasetTurn,
        history: list[dict[str, str]],
        system_prompt: str,
        turn_index: int,
        iteration: int,
        cold_load: bool,
    ) -> HarnessTurnOutput:
        if isinstance(transport, MockTransport):
            return await simulate_mock_turn(
                transport=transport,
                device=device,
                model=model,
                config=config,
                turn=turn,
                history=history,
                turn_index=turn_index,
                iteration=iteration,
                cold_load=cold_load,
                harness_mode="app",
            )

        local_port = self._alloc_port(serial)
        pkg = str(config.harness.flags.get("package_id", "dev.localchat.mobile_llm_app"))
        payload: dict[str, Any] = {
            "modelId": model.id,
            "prompt": turn.prompt,
            "systemPrompt": system_prompt,
            "history": history,
            "images": turn.images,
            "audio": turn.audio,
            "coldReload": cold_load,
            "profile": {
                "backend": config.backend,
                "window": config.context_window,
                "output": turn.max_output_tokens or config.max_output_tokens,
                "threads": config.threads,
                "batchSize": config.batch_size,
                "kvCacheType": config.kv_cache_type,
                "flashAttention": config.flash_attention,
                "temperature": config.temperature,
                "topP": config.top_p,
                "topK": config.top_k,
                "seed": config.seed,
                "dryMultiplier": config.dry_multiplier,
                "enableThinking": config.enable_thinking,
                "jsonMode": config.json_mode,
                "speculativeMode": config.speculative_mode,
                "draftModelId": config.draft_model,
                "draftMax": config.draft_max,
                "loraId": config.lora_id,
                "loraScale": config.lora_scale,
                "extraLoras": config.extra_loras,
            },
            "sampleIntervalMs": config.sample_interval_ms,
        }
        try:
            async with httpx.AsyncClient(timeout=float(config.execution.timeout_sec)) as client:
                resp = await client.post(
                    f"http://127.0.0.1:{local_port}/run", json=payload
                )
                resp.raise_for_status()
                data = resp.json()
        except httpx.TimeoutException:
            # Best-effort stop so the phone does not continue decoding in the background.
            try:
                async with httpx.AsyncClient(timeout=3.0) as stop_client:
                    await stop_client.post(f"http://127.0.0.1:{local_port}/stop")
            except Exception:
                logger.debug("Best-effort /stop failed after timeout on %s", serial)
            return HarnessTurnOutput(
                status="timeout",
                error_message=f"Timed out after {config.execution.timeout_sec}s",
            )
        except httpx.HTTPStatusError as exc:
            # Harness process responded with HTTP 4xx/5xx -> application error, not process death.
            detail = str(exc)
            try:
                err_body = exc.response.json()
                if isinstance(err_body, dict) and err_body.get("error"):
                    detail = str(err_body["error"])
            except Exception:
                pass
            logger.warning("Harness HTTP %d on %s: %s", exc.response.status_code, serial, detail)
            return HarnessTurnOutput(status="error", error_message=detail)
        except Exception as exc:
            logger.warning("Harness transport failure on %s: %s", serial, exc)
            status, log_tail = await transport.check_crash_reason(serial, pkg)
            return HarnessTurnOutput(
                status=status,
                error_message=str(exc),
                logcat_tail=log_tail,
            )

        tok_ts = [float(x) for x in data.get("tokenTimestampsMs", [])]
        itl = compute_itl_metrics(tok_ts)
        raw_m = data.get("metrics", {})
        in_tok = raw_m.get("inputTokens")
        cached = raw_m.get("cachedPromptTokens")
        kv_pct = (
            round((cached / in_tok) * 100.0, 1)
            if in_tok and cached is not None and in_tok > 0
            else None
        )
        prefill_ms = raw_m.get("prefillMs")
        uncached_tok = (
            max(0, int(in_tok) - int(cached or 0))
            if in_tok is not None
            else None
        )
        prefill_denom_tok = uncached_tok if (uncached_tok and uncached_tok > 0) else in_tok
        prefill_tps = (
            round((prefill_denom_tok / (prefill_ms / 1000.0)), 2)
            if prefill_denom_tok and prefill_ms and prefill_ms > 0
            else None
        )
        samples = [
            HealthSample(
                t_ms=int(s.get("t", 0)),
                app_rss_mb=float(s.get("rss", 0.0)),
                peak_rss_mb=s.get("prss"),
                device_used_ram_mb=s.get("used"),
                device_avail_ram_mb=s.get("avail"),
                device_total_ram_mb=s.get("tot"),
                cpu_percent=s.get("cpu"),
                gpu_percent=s.get("gpu"),
                tpu_percent=s.get("tpu"),
                is_google_pixel=bool(s.get("px", False)),
                pixel_tpu_detected=bool(s.get("tpuDet", False)),
                thermal_status=s.get("th"),
                battery_temp_c=s.get("temp"),
            )
            for s in data.get("healthSamples", [])
        ]
        sample_peak_rss = (
            round(max(s.app_rss_mb for s in samples), 1)
            if samples and any(s.app_rss_mb > 0 for s in samples)
            else None
        )
        sample_temps = [s.battery_temp_c for s in samples if s.battery_temp_c is not None]
        sample_peak_temp = max(sample_temps) if sample_temps else None
        sample_thermal = next(
            (s.thermal_status for s in reversed(samples) if s.thermal_status), None
        )
        decode_ms = (
            round(tok_ts[-1] - tok_ts[0], 2)
            if len(tok_ts) >= 2 and tok_ts[-1] >= tok_ts[0]
            else None
        )
        metrics = InferenceMetrics(
            backend=raw_m.get("backend") or config.backend,
            load_ms=raw_m.get("loadMs"),
            decrypt_ms=raw_m.get("decryptMs"),
            lora_swap_ms=raw_m.get("loraSwapMs"),
            prefill_ms=prefill_ms,
            prefill_tps=prefill_tps,
            ttft_ms=data.get("ttftMs"),
            engine_ttft_ms=raw_m.get("engineTtftMs"),
            decode_ms=decode_ms,
            elapsed_ms=float(data.get("elapsedMs", 0.0)),
            tokens_per_second=raw_m.get("tokensPerSecond"),
            itl_mean_ms=itl["itl_mean_ms"],
            itl_p50_ms=itl["itl_p50_ms"],
            itl_p95_ms=itl["itl_p95_ms"],
            itl_p99_ms=itl["itl_p99_ms"],
            input_tokens=in_tok,
            cached_prompt_tokens=cached,
            kv_hit_pct=kv_pct,
            output_tokens=raw_m.get("outputTokens"),
            speculative_mode=raw_m.get("speculativeMode") or config.speculative_mode,
            draft_tokens=raw_m.get("draftTokens"),
            accepted_draft_tokens=raw_m.get("acceptedDraftTokens"),
            acceptance_rate_pct=raw_m.get("acceptanceRatePct"),
            lora_id=raw_m.get("loraId") or config.lora_id,
            peak_rss_mb=raw_m.get("peakRssMb") or sample_peak_rss,
            thermal_status=raw_m.get("thermalStatus") or sample_thermal,
            peak_temp_c=raw_m.get("batteryTempC") if raw_m.get("batteryTempC") is not None else sample_peak_temp,
        )
        return HarnessTurnOutput(
            status=data.get("status", "complete"),
            output_text=data.get("answer", ""),
            metrics=metrics,
            token_timestamps_ms=tok_ts,
            health_samples=samples,
            phase_markers=data.get("phaseMarkers", []),
        )

    async def reset_session(
        self, transport: DeviceTransport, serial: str, config: RunConfig, unload_model: bool = False
    ) -> None:
        if isinstance(transport, MockTransport):
            return
        if config.execution.reset_mode == "restart_process":
            pkg = str(config.harness.flags.get("package_id", "dev.localchat.mobile_llm_app"))
            if _SAFE_COMPONENT_RE.match(pkg):
                await transport.shell(serial, f"am force-stop {shlex.quote(pkg)}", timeout_sec=10.0)
            await self.prepare(transport, serial, ModelArtifact(id="_", label="_"), config)
            return
        if not unload_model:
            return
        local_port = self._forwarded_ports.get(serial)
        if not local_port:
            return
        async with httpx.AsyncClient(timeout=10.0) as client:
            try:
                await client.post(f"http://127.0.0.1:{local_port}/unload")
            except Exception:
                logger.warning("Harness /unload failed on %s", serial, exc_info=True)

    async def teardown(self, transport: DeviceTransport, serial: str, config: RunConfig) -> None:
        if isinstance(transport, MockTransport):
            return
        local_port = self._forwarded_ports.pop(serial, None)
        if local_port:
            await transport.remove_forward(serial, local_port)


async def simulate_mock_turn(
    *,
    transport: MockTransport,
    device: DeviceSnapshot,
    model: ModelArtifact,
    config: RunConfig,
    turn: DatasetTurn,
    history: list[dict[str, str]],
    turn_index: int,
    iteration: int,
    cold_load: bool,
    harness_mode: str,
) -> HarnessTurnOutput:
    """Deterministic, physics-grounded mobile LLM simulation for testing and UI previews."""
    # Check realistic OOM boundary (model file + projector + KV overhead > 85% of device RAM)
    total_artifact_bytes = model.bytes + (model.projector_bytes if turn.images else 0)
    est_ram_mb = (total_artifact_bytes / (1024 * 1024)) * 1.28 + (config.context_window * 0.16)
    if est_ram_mb > device.total_ram_mb * 0.85:
        await asyncio.sleep(0.08)
        return HarnessTurnOutput(
            status="oom_killed",
            error_message=(
                f"Estimated footprint {est_ram_mb:.0f} MB exceeded safe memory ceiling "
                f"on {device.model} ({device.total_ram_mb:.0f} MB RAM)."
            ),
            logcat_tail="lowmemorykiller: Killing process (adj 0) to free memory",
        )

    seed_key = f"{device.serial}:{model.id}:{config.name}:{harness_mode}:{turn_index}:{iteration}"
    rng = random.Random(int(hashlib.sha256(seed_key.encode()).hexdigest()[:8], 16))

    # Realistic SoC × Backend × Engine × Model size throughput scaling
    size_gb = max(0.5, model.bytes / (1024**3))
    soc_factor = (
        1.25
        if "Snapdragon 8 Elite" in device.soc
        else (1.05 if "Tensor G5" in device.soc else 0.48)
    )
    backend_factor = {
        "npu": 1.65 if (device.pixel_tpu_detected or "Hexagon" in device.npu_info) else 1.0,
        "vulkan": 1.38 if "Adreno" in device.gpu_renderer else 1.22,
        "gpu": 1.32,
        "cpu": 0.92,
        "xnnpack": 0.95,
    }.get(config.backend, 1.0)
    # Native CLI skips Dart/FFI marshaling -> ~6-8% faster decode & lower App TTFT overhead
    harness_factor = 1.07 if harness_mode == "native_cli" else 1.0
    spec_factor = 1.48 if config.speculative_mode in ("mtp", "on") else (1.12 if config.speculative_mode == "ngram" else 1.0)
    kv_factor = 1.04 if config.kv_cache_type == "q8_0" else (1.08 if config.kv_cache_type == "q4_0" else 1.0)

    # Thermal throttling penalty if device temperature rose above 37°C
    cur_temp = (await transport.probe_device(device.serial)).battery_temp_c or 31.0
    thermal_penalty = max(0.72, 1.0 - max(0.0, cur_temp - 36.5) * 0.04)

    base_tps = (42.0 / (size_gb**0.72)) * soc_factor * backend_factor * harness_factor * spec_factor * kv_factor * thermal_penalty
    decode_tps = round(max(3.5, base_tps * rng.uniform(0.96, 1.04)), 2)

    # Prompt & output token accounting
    prompt_words = len(turn.prompt.split()) + sum(len(h.get("question", "").split()) + len(h.get("answer", "").split()) for h in history)
    in_tokens = max(24, int(prompt_words * 1.45))
    cached_tokens = int(in_tokens * 0.62) if (turn_index > 0 and not cold_load) else 0
    new_prompt_tokens = max(8, in_tokens - cached_tokens)
    out_tokens = min(turn.max_output_tokens or config.max_output_tokens, rng.randint(42, 84))

    prefill_tps = round(decode_tps * rng.uniform(7.5, 11.5), 2)
    load_ms = round(size_gb * (410.0 if cold_load else 0.0) * rng.uniform(0.9, 1.1), 1)
    vision_ms = round(280.0 / soc_factor, 1) if turn.images else None
    prefill_ms = round((new_prompt_tokens / prefill_tps) * 1000.0, 2)
    wrapper_overhead_ms = round(rng.uniform(18.0, 38.0), 1) if harness_mode == "app" else round(rng.uniform(3.0, 8.0), 1)
    engine_ttft_ms = round(prefill_ms + (vision_ms or 0.0) + rng.uniform(8.0, 22.0), 2)
    app_ttft_ms = round(engine_ttft_ms + wrapper_overhead_ms, 2)

    # Generate realistic per-token emit timestamps anchored to load_ms + app_ttft_ms
    # so ITL points align with health_samples and Perfetto phase_markers.
    base_itl_ms = 1000.0 / decode_tps
    tok_ts: list[float] = []
    decode_start_ms = load_ms + app_ttft_ms
    t_cursor = decode_start_ms
    for idx in range(out_tokens):
        if idx > 0:
            jitter = rng.uniform(0.84, 1.18)
            if idx % 29 == 0:
                jitter = rng.uniform(1.65, 2.25)  # realistic GC / scheduler micro-spike
            t_cursor += base_itl_ms * jitter
        tok_ts.append(round(t_cursor, 2))
    decode_ms = round(tok_ts[-1] - decode_start_ms, 2) if tok_ts else 0.0
    elapsed_ms = round(tok_ts[-1] if tok_ts else decode_start_ms, 2)
    itl = compute_itl_metrics(tok_ts)

    # Generate realistic health timeline samples over the run duration
    samples: list[HealthSample] = []
    rss_base = min(device.total_ram_mb * 0.72, (model.bytes / (1024 * 1024)) * 1.12 + 320.0)
    if config.kv_cache_type == "q8_0":
        rss_base *= 0.94
    elif config.kv_cache_type == "q4_0":
        rss_base *= 0.90
    if harness_mode == "native_cli":
        rss_base = max(250.0, rss_base - 145.0)

    n_samples = max(4, min(28, int(elapsed_ms / 250.0) + 1))
    power_base = 3.8 if config.backend == "npu" else (5.1 if config.backend in ("vulkan", "gpu") else 4.6)
    peak_temp = cur_temp
    for i in range(n_samples):
        frac = i / max(1, n_samples - 1)
        t_ms = int(frac * elapsed_ms)
        temp_now = round(cur_temp + frac * 1.8 + rng.uniform(-0.1, 0.15), 1)
        peak_temp = max(peak_temp, temp_now)
        rss_now = round(rss_base * (0.75 + 0.25 * min(1.0, frac * 3.0)) + rng.uniform(-12, 18), 1)
        avail_now = round(max(450.0, device.total_ram_mb - rss_now - 2450.0), 1)
        cpu_now = round(
            (84.0 if config.backend == "cpu" else 34.0) + rng.uniform(-6.0, 8.0), 1
        )
        gpu_now = round(
            (78.0 if config.backend in ("vulkan", "gpu") else 8.0) + rng.uniform(-7.0, 9.0), 1
        )
        tpu_now = (
            round((82.0 if config.backend == "npu" else 4.0) + rng.uniform(-5.0, 6.0), 1)
            if device.pixel_tpu_detected
            else None
        )
        pwr_now = round(power_base * (0.85 + 0.25 * math.sin(frac * math.pi)) + rng.uniform(-0.2, 0.2), 2)
        samples.append(
            HealthSample(
                t_ms=t_ms,
                app_rss_mb=rss_now,
                peak_rss_mb=round(rss_base + 24.0, 1),
                app_pss_mb=round(rss_now * 0.96, 1),
                vulkan_mem_mb=round(rss_now * 0.38, 1) if config.backend in ("vulkan", "gpu") else 42.0,
                device_used_ram_mb=round(device.total_ram_mb - avail_now, 1),
                device_avail_ram_mb=avail_now,
                device_total_ram_mb=device.total_ram_mb,
                cpu_percent=max(0.0, min(100.0, cpu_now)),
                cpu_cluster_mhz={
                    c.name: int(c.max_mhz * (0.92 if temp_now < 37.0 else 0.78))
                    for c in device.cpu_clusters
                },
                gpu_percent=max(0.0, min(100.0, gpu_now)),
                gpu_mhz=940 if config.backend in ("vulkan", "gpu") else 320,
                tpu_percent=max(0.0, min(100.0, tpu_now)) if tpu_now is not None else None,
                is_google_pixel=device.is_google_pixel,
                pixel_tpu_detected=device.pixel_tpu_detected,
                thermal_status="NONE" if temp_now < 37.0 else ("LIGHT" if temp_now < 40.0 else "MODERATE"),
                battery_temp_c=temp_now,
                soc_temp_c=round(temp_now + 6.4, 1),
                power_w=pwr_now,
            )
        )

    transport.heat_device(device.serial, 0.7)
    avg_power = round(sum(s.power_w or 0.0 for s in samples) / len(samples), 2)
    energy_mj_per_tok = round((avg_power * (decode_ms / 1000.0) * 1000.0) / max(1, out_tokens), 2)

    # Speculative decoding stats
    draft_tok = int(out_tokens * 1.35) if config.speculative_mode != "off" else None
    acc_tok = (
        int(draft_tok * (0.76 if config.speculative_mode in ("mtp", "on") else 0.44))
        if draft_tok
        else None
    )
    acc_rate = round((acc_tok / draft_tok) * 100.0, 1) if (draft_tok and acc_tok is not None) else None

    # Deterministic, schema-valid mock output text
    if config.json_mode or "JSON" in turn.prompt:
        if "device_tier" in turn.prompt:
            answer = json.dumps(
                {"device_tier": "mid-range", "ram_gb": 8, "recommended_quant": "Q4_K_M"}
            )
        elif "engines" in turn.prompt:
            answer = json.dumps({"engines": ["llama.cpp", "LiteRT-LM"], "offline": True})
        else:
            answer = json.dumps(
                {
                    "topic": "mobile LLM inference",
                    "bottlenecks": ["LPDDR memory bandwidth", "SoC thermal DVFS throttling"],
                    "quantized": True,
                }
            )
    elif "Vietnam" in turn.prompt:
        answer = "The capital of Vietnam is Hanoi."
    else:
        answer = (
            f"[{model.label} · {harness_mode.upper()} · {config.backend.upper()}] "
            "KV caching stores past attention key and value tensors so autoregressive decode "
            "avoids recomputing prior tokens, reducing compute overhead while trading memory bandwidth "
            "and RAM capacity on mobile SoCs."
        )

    phase_markers = [
        {"name": "mllm_model_load", "start_ms": 0.0, "end_ms": load_ms},
        {"name": "mllm_prefill", "start_ms": load_ms, "end_ms": round(load_ms + prefill_ms, 2)},
        {
            "name": "mllm_decode_loop",
            "start_ms": round(load_ms + app_ttft_ms, 2),
            "end_ms": elapsed_ms,
        },
    ]
    perfetto_hint = {
        "processor": "synthetic_mock_sql",
        "prime_core_residency_pct": 64.2 if config.backend == "cpu" else 18.5,
        "big_core_residency_pct": 29.8 if config.backend == "cpu" else 51.0,
        "little_core_residency_pct": 6.0 if config.backend == "cpu" else 30.5,
        "odpm_rails_mw": (
            {
                "VDD_CPU": round(avg_power * 320, 1),
                "VDD_GPU": round(avg_power * 260, 1),
                "VDD_TPU": round(avg_power * 290, 1) if config.backend == "npu" else 45.0,
                "VDD_MEM": round(avg_power * 180, 1),
            }
            if device.power_rails
            else {}
        ),
        "major_page_faults": 14 if cold_load else 0,
    }

    await asyncio.sleep(0.06)
    return HarnessTurnOutput(
        status="complete",
        output_text=answer,
        metrics=InferenceMetrics(
            backend=config.backend,
            load_ms=load_ms if cold_load else 0.0,
            vision_encode_ms=vision_ms,
            prefill_ms=prefill_ms,
            prefill_tps=prefill_tps,
            ttft_ms=app_ttft_ms,
            engine_ttft_ms=engine_ttft_ms,
            decode_ms=decode_ms,
            elapsed_ms=elapsed_ms,
            tokens_per_second=decode_tps,
            itl_mean_ms=itl["itl_mean_ms"],
            itl_p50_ms=itl["itl_p50_ms"],
            itl_p95_ms=itl["itl_p95_ms"],
            itl_p99_ms=itl["itl_p99_ms"],
            input_tokens=in_tokens,
            cached_prompt_tokens=cached_tokens,
            kv_hit_pct=round((cached_tokens / in_tokens) * 100.0, 1) if in_tokens else 0.0,
            output_tokens=out_tokens,
            visible_output_tokens=out_tokens,
            speculative_mode=config.speculative_mode,
            draft_tokens=draft_tok,
            accepted_draft_tokens=acc_tok,
            acceptance_rate_pct=acc_rate,
            lora_id=config.lora_id,
            peak_rss_mb=round(max(s.app_rss_mb for s in samples), 1),
            peak_pss_mb=round(max((s.app_pss_mb or 0.0) for s in samples), 1),
            peak_temp_c=peak_temp,
            thermal_status=samples[-1].thermal_status,
            avg_power_w=avg_power,
            energy_mj_per_tok=energy_mj_per_tok,
        ),
        token_timestamps_ms=tok_ts,
        health_samples=samples,
        phase_markers=phase_markers,
        extracted_perfetto_hint=perfetto_hint,
    )
