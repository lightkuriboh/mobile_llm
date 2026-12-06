"""Mode B: Standalone native CLI runner harness (`llama-cli`, `llama-bench`, custom CLIs)."""

from __future__ import annotations

import re
import shlex
import time
from pathlib import Path

from ..models import DatasetTurn, DeviceSnapshot, InferenceMetrics, ModelArtifact, RunConfig
from ..transport.base import DeviceTransport
from ..transport.mock import MockTransport
from .app_harness import simulate_mock_turn
from .base import HarnessAdapter, HarnessTurnOutput


class NativeCliHarnessAdapter(HarnessAdapter):
    """Executes standalone arm64 CLI binaries directly on Android via `adb shell`."""

    mode = "native_cli"

    async def prepare(
        self,
        transport: DeviceTransport,
        serial: str,
        model: ModelArtifact,
        config: RunConfig,
    ) -> None:
        if isinstance(transport, MockTransport):
            return
        local_bin = config.harness.flags.get("local_binary_path")
        remote_bin = str(
            config.harness.flags.get(
                "binary_path", "/data/local/tmp/mllm_profiler/bin/llama-cli"
            )
        )
        if local_bin and Path(local_bin).exists():
            await transport.push_file(serial, Path(local_bin), remote_bin)
        await transport.shell(serial, f"chmod +x '{remote_bin}' 2>/dev/null || true")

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
                harness_mode="native_cli",
            )

        runner = str(config.harness.flags.get("runner", "llama-cli"))
        remote_bin = str(
            config.harness.flags.get(
                "binary_path", f"/data/local/tmp/mllm_profiler/bin/{runner}"
            )
        )
        remote_model = str(
            config.harness.flags.get(
                "remote_model_path",
                f"/data/local/tmp/mllm_profiler/models/{Path(model.local_path or model.id).name}",
            )
        )
        env_map: dict[str, str] = dict(config.harness.flags.get("env", {}))
        ld_path = config.harness.flags.get("ld_library_path")
        if ld_path:
            env_map["LD_LIBRARY_PATH"] = str(ld_path)
        env_prefix = " ".join(f"{k}={shlex.quote(str(v))}" for k, v in env_map.items())

        extra_args = [str(a) for a in config.harness.flags.get("extra_args", [])]
        max_out = turn.max_output_tokens or config.max_output_tokens
        args: list[str] = [remote_bin, "-m", remote_model]

        if runner == "llama-bench":
            args += [
                "-p",
                str(max(32, len(turn.prompt.split()) * 2)),
                "-n",
                str(max_out),
                "-o",
                "json",
            ]
            if config.threads > 0:
                args += ["-t", str(config.threads)]
            if config.backend in ("vulkan", "gpu"):
                args += ["-ngl", "99"]
        else:
            args += [
                "-p",
                turn.prompt,
                "-n",
                str(max_out),
                "-c",
                str(config.context_window),
                "--temp",
                str(config.temperature),
            ]
            if config.seed is not None:
                args += ["-s", str(config.seed)]
            if config.threads > 0:
                args += ["-t", str(config.threads)]
            if config.backend in ("vulkan", "gpu"):
                args += ["-ngl", "99"]
            if config.kv_cache_type != "f16":
                args += ["-ctk", config.kv_cache_type, "-ctv", config.kv_cache_type]
            if config.flash_attention:
                args += ["-fa"]
        args += extra_args

        cmd = f"{env_prefix} {' '.join(shlex.quote(a) for a in args)}".strip()
        t0 = time.monotonic()
        code, stdout, stderr = await transport.shell(
            serial, cmd, timeout_sec=float(config.execution.timeout_sec)
        )
        elapsed_ms = round((time.monotonic() - t0) * 1000.0, 2)

        if code == 124:
            return HarnessTurnOutput(status="timeout", error_message=stderr)
        if code in (137, -9):
            return HarnessTurnOutput(
                status="oom_killed",
                error_message="Native CLI killed with SIGKILL (likely LMKD OOM).",
                logcat_tail=stderr[-1500:],
            )
        if code != 0:
            return HarnessTurnOutput(
                status="native_crash" if code >= 128 else "error",
                error_message=f"Native CLI exited {code}: {stderr.strip()[:400]}",
                logcat_tail=stderr[-1500:],
            )

        metrics = parse_llama_cli_timings(f"{stdout}\n{stderr}", elapsed_ms, config.backend)
        return HarnessTurnOutput(
            status="complete",
            output_text=stdout.strip(),
            metrics=metrics,
            phase_markers=[
                {
                    "name": "mllm_prefill",
                    "start_ms": metrics.load_ms or 0.0,
                    "end_ms": (metrics.load_ms or 0.0) + (metrics.prefill_ms or 0.0),
                },
                {
                    "name": "mllm_decode_loop",
                    "start_ms": (metrics.load_ms or 0.0) + (metrics.prefill_ms or 0.0),
                    "end_ms": elapsed_ms,
                },
            ],
        )

    async def reset_session(
        self, transport: DeviceTransport, serial: str, config: RunConfig, unload_model: bool = False
    ) -> None:
        # Native CLI spawns a fresh process per invocation.
        return None

    async def teardown(self, transport: DeviceTransport, serial: str, config: RunConfig) -> None:
        return None


def parse_llama_cli_timings(
    combined_output: str, wall_elapsed_ms: float, backend: str
) -> InferenceMetrics:
    """Parse standard llama.cpp `llama_perf_context_print` timing lines."""
    load_ms = _match_float(r"load time\s*=\s*([\d.]+)\s*ms", combined_output)
    prompt_match = re.search(
        r"prompt eval time\s*=\s*([\d.]+)\s*ms\s*/\s*(\d+)\s*tokens.*?([\d.]+)\s*tokens per second",
        combined_output,
    )
    eval_match = re.search(
        r"(?<!prompt )eval time\s*=\s*([\d.]+)\s*ms\s*/\s*(\d+)\s*runs.*?([\d.]+)\s*tokens per second",
        combined_output,
    )
    prefill_ms = float(prompt_match.group(1)) if prompt_match else None
    in_tokens = int(prompt_match.group(2)) if prompt_match else None
    prefill_tps = float(prompt_match.group(3)) if prompt_match else None

    decode_ms = float(eval_match.group(1)) if eval_match else None
    out_tokens = int(eval_match.group(2)) if eval_match else None
    decode_tps = float(eval_match.group(3)) if eval_match else None

    return InferenceMetrics(
        backend=backend,
        load_ms=load_ms,
        prefill_ms=prefill_ms,
        prefill_tps=prefill_tps,
        ttft_ms=prefill_ms,
        engine_ttft_ms=prefill_ms,
        decode_ms=decode_ms,
        elapsed_ms=wall_elapsed_ms,
        tokens_per_second=decode_tps,
        input_tokens=in_tokens,
        output_tokens=out_tokens,
        visible_output_tokens=out_tokens,
    )


def _match_float(pattern: str, text: str) -> float | None:
    m = re.search(pattern, text)
    return float(m.group(1)) if m else None
