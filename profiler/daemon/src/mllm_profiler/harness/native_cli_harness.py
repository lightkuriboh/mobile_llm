"""Mode B: Standalone native CLI runner harness (`llama-cli`, `llama-bench`, custom CLIs)."""

from __future__ import annotations

import json
import logging
import re
import shlex
import time
from pathlib import Path

from ..models import DatasetTurn, DeviceSnapshot, InferenceMetrics, ModelArtifact, RunConfig
from ..transport.base import DeviceTransport
from ..transport.mock import MockTransport
from .app_harness import simulate_mock_turn
from .base import HarnessAdapter, HarnessTurnOutput

logger = logging.getLogger(__name__)
_ENV_KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
_RUNNER_NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def _resolve_runner_and_bin(config: RunConfig) -> tuple[str, str]:
    runner = str(config.harness.flags.get("runner", "llama-cli"))
    if not _RUNNER_NAME_RE.match(runner):
        raise ValueError(f"Invalid native CLI runner name: {runner!r}")
    remote_bin = str(
        config.harness.flags.get(
            "binary_path", f"/data/local/tmp/mllm_profiler/bin/{runner}"
        )
    )
    return runner, remote_bin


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
        _, remote_bin = _resolve_runner_and_bin(config)
        if local_bin:
            bin_path = Path(str(local_bin)).expanduser().resolve()
            if not bin_path.is_file():
                raise ValueError(f"local_binary_path is not a file: {local_bin}")
            await transport.push_file(serial, bin_path, remote_bin)
        await transport.shell(
            serial, f"chmod +x {shlex.quote(remote_bin)} 2>/dev/null || true"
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
                harness_mode="native_cli",
            )

        runner, remote_bin = _resolve_runner_and_bin(config)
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
        env_parts: list[str] = []
        for k, v in env_map.items():
            key = str(k)
            if not _ENV_KEY_RE.match(key):
                raise ValueError(f"Invalid environment variable name: {key!r}")
            env_parts.append(f"{key}={shlex.quote(str(v))}")
        env_prefix = " ".join(env_parts)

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
            if config.batch_size > 0:
                args += ["-b", str(config.batch_size)]
            if config.backend in ("vulkan", "gpu", "opencl", "metal"):
                args += ["-ngl", "99"]
            if config.flash_attention:
                args += ["-fa", "1"]
        else:
            prompt_text = turn.prompt
            if history:
                chunks = [
                    f"User: {h.get('question', '')}\nAssistant: {h.get('answer', '')}"
                    for h in history
                ]
                chunks.append(f"User: {turn.prompt}\nAssistant:")
                prompt_text = "\n".join(chunks)
            args += [
                "-no-cnv",
                "-p",
                prompt_text,
                "-n",
                str(max_out),
                "-c",
                str(config.context_window),
                "--temp",
                str(config.temperature),
                "--top-p",
                str(config.top_p),
                "--top-k",
                str(config.top_k),
            ]
            if system_prompt:
                args += ["-sys", system_prompt]
            if config.seed is not None:
                args += ["-s", str(config.seed)]
            if config.threads > 0:
                args += ["-t", str(config.threads)]
            if config.batch_size > 0:
                args += ["-b", str(config.batch_size)]
            if config.backend in ("vulkan", "gpu", "opencl", "metal"):
                args += ["-ngl", "99"]
            if config.kv_cache_type != "f16":
                args += ["-ctk", config.kv_cache_type, "-ctv", config.kv_cache_type]
            if config.flash_attention:
                args += ["-fa"]
            if config.lora_id:
                lora_remote = str(
                    config.harness.flags.get(
                        "remote_lora_path",
                        f"/data/local/tmp/mllm_profiler/loras/{Path(config.lora_id).name}",
                    )
                )
                args += ["--lora", lora_remote]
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
            logger.warning("Native CLI %s on %s exited %d", runner, serial, code)
            return HarnessTurnOutput(
                status="native_crash" if code >= 128 else "error",
                error_message=f"Native CLI exited {code}: {stderr.strip()[:400]}",
                logcat_tail=stderr[-1500:],
            )

        if runner == "llama-bench":
            bench_metrics = parse_llama_bench_json(stdout, elapsed_ms, config.backend)
            metrics = (
                bench_metrics
                if bench_metrics is not None
                else parse_llama_cli_timings(stderr or stdout, elapsed_ms, config.backend)
            )
        else:
            # Prefer stderr so model-generated prose in stdout cannot spoof timing regexes.
            metrics = parse_llama_cli_timings(stderr, elapsed_ms, config.backend)
            if metrics.tokens_per_second is None and metrics.prefill_ms is None and stdout:
                metrics = parse_llama_cli_timings(stdout, elapsed_ms, config.backend)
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


def parse_llama_bench_json(
    stdout: str, wall_elapsed_ms: float, backend: str
) -> InferenceMetrics | None:
    """Parse `llama-bench -o json` array rows into InferenceMetrics."""
    raw = stdout.strip()
    if not raw.startswith("["):
        start = raw.find("[")
        end = raw.rfind("]")
        if start < 0 or end <= start:
            return None
        raw = raw[start : end + 1]
    try:
        rows = json.loads(raw)
    except json.JSONDecodeError:
        return None
    if not isinstance(rows, list) or not rows:
        return None

    in_tokens: int | None = None
    prefill_tps: float | None = None
    prefill_ms: float | None = None
    out_tokens: int | None = None
    decode_tps: float | None = None
    decode_ms: float | None = None

    for row in rows:
        if not isinstance(row, dict):
            continue
        n_prompt = int(row.get("n_prompt") or 0)
        n_gen = int(row.get("n_gen") or 0)
        avg_ts = row.get("avg_ts")
        avg_ns = row.get("avg_ns")
        if n_prompt > 0 and n_gen == 0:
            in_tokens = n_prompt
            if avg_ts is not None:
                prefill_tps = round(float(avg_ts), 2)
            if avg_ns is not None:
                prefill_ms = round(float(avg_ns) / 1e6, 2)
            elif prefill_tps and prefill_tps > 0:
                prefill_ms = round((n_prompt / prefill_tps) * 1000.0, 2)
        elif n_gen > 0 and n_prompt == 0:
            out_tokens = n_gen
            if avg_ts is not None:
                decode_tps = round(float(avg_ts), 2)
            if avg_ns is not None:
                decode_ms = round(float(avg_ns) / 1e6, 2)
            elif decode_tps and decode_tps > 0:
                decode_ms = round((n_gen / decode_tps) * 1000.0, 2)

    if prefill_tps is None and decode_tps is None:
        return None
    return InferenceMetrics(
        backend=backend,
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


def parse_llama_cli_timings(
    timing_output: str, wall_elapsed_ms: float, backend: str
) -> InferenceMetrics:
    """Parse standard llama.cpp `llama_perf_context_print` timing lines (taking last match)."""
    load_ms = _match_last_float(r"load time\s*=\s*([\d.]+)\s*ms", timing_output)
    prompt_matches = list(
        re.finditer(
            r"prompt eval time\s*=\s*([\d.]+)\s*ms\s*/\s*(\d+)\s*tokens.*?([\d.]+)\s*tokens per second",
            timing_output,
        )
    )
    eval_matches = list(
        re.finditer(
            r"(?<!prompt )eval time\s*=\s*([\d.]+)\s*ms\s*/\s*(\d+)\s*runs.*?([\d.]+)\s*tokens per second",
            timing_output,
        )
    )
    prompt_match = prompt_matches[-1] if prompt_matches else None
    eval_match = eval_matches[-1] if eval_matches else None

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


def _match_last_float(pattern: str, text: str) -> float | None:
    matches = list(re.finditer(pattern, text))
    return float(matches[-1].group(1)) if matches else None
