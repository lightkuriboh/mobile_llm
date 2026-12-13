"""Tier 2 Perfetto trace configuration, capture lifecycle, SQL KPI extraction, and deep-linking."""

from __future__ import annotations

import asyncio
import json
import logging
import re
import shlex
import shutil
from pathlib import Path
from typing import Any

from ..models import PerfettoConfig, PerfettoTraceRecord, new_id
from ..transport.base import DeviceTransport
from ..transport.mock import MockTransport

logger = logging.getLogger(__name__)
_SAFE_PBTX_IDENT = re.compile(r"[^A-Za-z0-9_.-]")


def _sanitize_pbtx_pkg(package_id: str) -> str:
    cleaned = _SAFE_PBTX_IDENT.sub("", package_id)
    return cleaned or "dev.localchat.mobile_llm_app"


def build_pbtx_config(
    preset: str,
    package_id: str = "dev.localchat.mobile_llm_app",
    duration_ms: int = 180_000,
) -> str:
    """Generate an Android Perfetto .pbtx trace configuration matching the chosen preset."""
    if preset == "off":
        return ""

    safe_pkg = _sanitize_pbtx_pkg(package_id)
    base_ftrace = [
        'ftrace_events: "sched/sched_switch"',
        'ftrace_events: "sched/sched_waking"',
        'ftrace_events: "power/cpu_frequency"',
        'ftrace_events: "power/cpu_idle"',
        'ftrace_events: "kmem/rss_stat"',
        'ftrace_events: "mm_event/mm_event_record"',
        'ftrace_events: "thermal/thermal_temperature"',
        'ftrace_events: "kgsl/kgsl_pwrlevel"',
        'atrace_categories: "sched"',
        'atrace_categories: "freq"',
        'atrace_categories: "memory"',
        'atrace_categories: "gfx"',
        f'atrace_apps: "{safe_pkg}"',
    ]
    ftrace_block = "\n      ".join(base_ftrace)

    extra_sources = ""
    if preset in ("power_rails", "native_alloc"):
        extra_sources += """
data_sources: {
  config {
    name: "android.power"
    target_buffer: 1
    android_power_config {
      battery_poll_ms: 250
      battery_counters: BATTERY_COUNTER_CAPACITY_PERCENT
      battery_counters: BATTERY_COUNTER_CHARGE
      battery_counters: BATTERY_COUNTER_CURRENT
      collect_power_rails: true
    }
  }
}
"""
    if preset == "native_alloc":
        extra_sources += f"""
data_sources: {{
  config {{
    name: "android.heapprofd"
    target_buffer: 1
    heapprofd_config {{
      sampling_interval_bytes: 65536
      process_cmdline: "{safe_pkg}"
      continuous_dump_config {{
        dump_phase_ms: 0
        dump_interval_ms: 2000
      }}
    }}
  }}
}}
"""

    return f"""buffers: {{
  size_kb: 65536
  fill_policy: RING_BUFFER
}}
buffers: {{
  size_kb: 8192
  fill_policy: RING_BUFFER
}}
duration_ms: {duration_ms}

data_sources: {{
  config {{
    name: "linux.ftrace"
    ftrace_config {{
      {ftrace_block}
    }}
  }}
}}
data_sources: {{
  config {{
    name: "linux.process_stats"
    target_buffer: 1
    process_stats_config {{
      scan_all_processes_on_start: true
      proc_stats_poll_ms: 250
    }}
  }}
}}
data_sources: {{
  config {{
    name: "linux.sys_stats"
    target_buffer: 1
    sys_stats_config {{
      meminfo_period_ms: 250
      vmstat_period_ms: 500
      devfreq_period_ms: 250
    }}
  }}
}}
data_sources: {{
  config {{
    name: "android.gpu.memory"
    target_buffer: 1
  }}
}}
{extra_sources}"""


def _encode_varint(value: int) -> bytes:
    out = bytearray()
    v = max(0, int(value))
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def _pb_field_varint(field_num: int, val: int) -> bytes:
    return _encode_varint((field_num << 3) | 0) + _encode_varint(val)


def _pb_field_bytes(field_num: int, payload: bytes) -> bytes:
    return _encode_varint((field_num << 3) | 2) + _encode_varint(len(payload)) + payload


def generate_synthetic_perfetto_trace(
    phase_markers: list[dict[str, Any]],
    power_rails: list[str] | None = None,
) -> bytes:
    """Create a valid minimal Perfetto protobuf trace containing TrackEvent phase slices.

    Because Perfetto's wire format is a repeated TracePacket (field 1) message,
    these synthetic traces open cleanly inside https://ui.perfetto.dev for demos and tests.
    """
    packets: list[bytes] = []
    track_uuid = 0x504F434B455401  # "POCKET\x01"
    seq_id = 42

    # 1. TrackDescriptor packet naming our LLM inference track
    td = _pb_field_varint(1, track_uuid) + _pb_field_bytes(2, b"Mobile LLM Inference Phases")
    pkt_td = _pb_field_varint(10, seq_id) + _pb_field_bytes(60, td)
    packets.append(_pb_field_bytes(1, pkt_td))

    # 2. Emit TYPE_SLICE_BEGIN (1) & TYPE_SLICE_END (2) TrackEvents per phase
    base_ns = 1_000_000_000  # 1s offset
    for marker in phase_markers:
        name = str(marker.get("name", "phase")).encode("utf-8")
        start_ns = base_ns + int(float(marker.get("start_ms", 0.0)) * 1_000_000)
        end_ns = base_ns + int(float(marker.get("end_ms", 0.0)) * 1_000_000)
        if end_ns <= start_ns:
            end_ns = start_ns + 1_000_000

        te_begin = (
            _pb_field_varint(9, 1)  # TYPE_SLICE_BEGIN
            + _pb_field_varint(11, track_uuid)
            + _pb_field_bytes(23, name)
        )
        pkt_b = (
            _pb_field_varint(8, start_ns)
            + _pb_field_varint(10, seq_id)
            + _pb_field_bytes(11, te_begin)
        )
        packets.append(_pb_field_bytes(1, pkt_b))

        te_end = _pb_field_varint(9, 2) + _pb_field_varint(11, track_uuid)
        pkt_e = (
            _pb_field_varint(8, end_ns)
            + _pb_field_varint(10, seq_id)
            + _pb_field_bytes(11, te_end)
        )
        packets.append(_pb_field_bytes(1, pkt_e))

    # 3. Optional metadata note packet for rails
    if power_rails:
        note_str = json.dumps({"power_rails": power_rails})[:40]
        td2 = _pb_field_varint(1, track_uuid + 1) + _pb_field_bytes(
            2, b"ODPM Power Rails (" + note_str.encode("utf-8") + b")"
        )
        packets.append(_pb_field_bytes(1, _pb_field_varint(10, seq_id) + _pb_field_bytes(60, td2)))

    return b"".join(packets)


class PerfettoManager:
    """Manages Perfetto recording on Android, retention policies, and SQL extraction."""

    def __init__(self, traces_dir: Path) -> None:
        self.traces_dir = traces_dir
        self.traces_dir.mkdir(parents=True, exist_ok=True)
        self.trace_processor = shutil.which("trace_processor_shell")

    def should_capture(
        self, config: PerfettoConfig, item_index: int, is_warmup: bool
    ) -> bool:
        if config.preset == "off" or is_warmup:
            return False
        if config.retention == "representative_only":
            return item_index == 0
        return True

    def should_retain(
        self,
        config: PerfettoConfig,
        item_index: int,
        ttft_ms: float | None,
        itl_p99_ms: float | None,
        status: str,
    ) -> bool:
        if config.preset == "off":
            return False
        if config.retention == "all":
            return True
        is_anomaly = (
            status != "complete"
            or (ttft_ms is not None and ttft_ms >= config.anomaly_ttft_ms)
            or (itl_p99_ms is not None and itl_p99_ms >= config.anomaly_itl_p99_ms)
        )
        if config.retention == "anomalies_only":
            return is_anomaly
        if config.retention == "first_and_anomalies":
            return item_index == 0 or is_anomaly
        if config.retention == "representative_only":
            return item_index == 0
        return True

    async def start_capture(
        self,
        transport: DeviceTransport,
        serial: str,
        config: PerfettoConfig,
        package_id: str,
        duration_ms: int = 180_000,
    ) -> dict[str, Any]:
        trace_id = new_id("trc")
        if isinstance(transport, MockTransport):
            return {"trace_id": trace_id, "mock": True, "preset": config.preset}

        if config.custom_pbtx_path:
            custom_path = Path(config.custom_pbtx_path).expanduser().resolve()
            if not custom_path.is_file() or custom_path.suffix.lower() not in (".pbtx", ".txt", ".cfg"):
                raise ValueError(f"Invalid custom_pbtx_path: {config.custom_pbtx_path}")
            pbtx = custom_path.read_text(encoding="utf-8")
        else:
            pbtx = build_pbtx_config(
                config.preset, package_id=package_id, duration_ms=max(10_000, duration_ms)
            )
        local_pbtx = self.traces_dir / f"{trace_id}.pbtx"
        local_pbtx.write_text(pbtx, encoding="utf-8")
        remote_pbtx = f"/data/local/tmp/mllm_profiler/{trace_id}.pbtx"
        remote_out = f"/data/misc/perfetto-traces/{trace_id}.perfetto-trace"
        await transport.push_file(serial, local_pbtx, remote_pbtx)
        local_pbtx.unlink(missing_ok=True)

        # Launch perfetto detached with closed stdin and capture its PID
        _, pid_out, _ = await transport.shell(
            serial,
            f"nohup perfetto --txt -c {shlex.quote(remote_pbtx)} -o {shlex.quote(remote_out)} "
            f"</dev/null >/dev/null 2>&1 & echo $!",
            timeout_sec=10.0,
        )
        pid = pid_out.strip().splitlines()[-1].strip() if pid_out.strip() else ""
        return {
            "trace_id": trace_id,
            "mock": False,
            "preset": config.preset,
            "pid": pid,
            "remote_out": remote_out,
            "remote_pbtx": remote_pbtx,
        }

    async def stop_and_save(
        self,
        transport: DeviceTransport,
        serial: str,
        handle: dict[str, Any],
        retain: bool,
        phase_markers: list[dict[str, Any]],
        duration_ms: float,
        power_rails: list[str] | None = None,
        extracted_hint: dict[str, Any] | None = None,
    ) -> PerfettoTraceRecord | None:
        trace_id = handle["trace_id"]
        local_trace = self.traces_dir / f"{trace_id}.perfetto-trace"

        if handle.get("mock"):
            if not retain:
                return None
            blob = generate_synthetic_perfetto_trace(phase_markers, power_rails=power_rails)
            local_trace.write_bytes(blob)
            return PerfettoTraceRecord(
                id=trace_id,
                format="perfetto",
                preset=handle["preset"],
                file_path=str(local_trace),
                compressed_bytes=len(blob),
                duration_ms=round(duration_ms, 2),
                phase_markers=phase_markers,
                extracted_sql_metrics=extracted_hint or {},
            )

        pid = handle.get("pid", "")
        if pid.isdigit():
            # Send SIGINT and poll until perfetto flushes its buffers and exits (up to ~4.5s)
            await transport.shell(
                serial,
                f"kill -INT {pid} 2>/dev/null || true; "
                f"i=0; while kill -0 {pid} 2>/dev/null && [ $i -lt 30 ]; do sleep 0.15; i=$((i+1)); done",
                timeout_sec=10.0,
            )

        remote_out = handle["remote_out"]
        remote_pbtx = handle["remote_pbtx"]
        rm_cmd = f"rm -f {shlex.quote(remote_out)} {shlex.quote(remote_pbtx)}"
        if not retain:
            await transport.shell(serial, rm_cmd, timeout_sec=5.0)
            return None

        try:
            await transport.pull_file(serial, remote_out, local_trace)
        except Exception:
            logger.warning(
                "Failed pulling Perfetto trace %s from %s", remote_out, serial, exc_info=True
            )
            return None
        finally:
            await transport.shell(serial, rm_cmd, timeout_sec=5.0)

        sql_metrics = await self._extract_sql_metrics(local_trace)
        size = local_trace.stat().st_size if local_trace.exists() else 0
        return PerfettoTraceRecord(
            id=trace_id,
            format="perfetto",
            preset=handle["preset"],
            file_path=str(local_trace),
            compressed_bytes=size,
            duration_ms=round(duration_ms, 2),
            phase_markers=phase_markers,
            extracted_sql_metrics=sql_metrics,
        )

    async def _extract_sql_metrics(self, trace_path: Path) -> dict[str, Any]:
        """Run PerfettoSQL extraction via trace_processor_shell when available on host."""
        if not self.trace_processor or not trace_path.exists():
            return {"processor": "unavailable (install trace_processor_shell for SQL KPIs)"}
        query = (
            "SELECT name, COUNT(*) AS cnt, ROUND(SUM(dur)/1e6, 2) AS total_ms "
            "FROM slice WHERE name LIKE 'mllm_%' GROUP BY name;"
        )
        proc = await asyncio.create_subprocess_exec(
            self.trace_processor,
            str(trace_path),
            "-Q",
            query,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        try:
            out_b, _ = await asyncio.wait_for(proc.communicate(), timeout=30.0)
            return {
                "processor": "trace_processor_shell",
                "slice_summary": out_b.decode("utf-8", errors="replace").strip(),
            }
        except TimeoutError:
            try:
                proc.kill()
            except ProcessLookupError:
                pass
            await proc.communicate()
            logger.warning("trace_processor_shell timed out on %s", trace_path)
            return {"processor": "trace_processor_shell", "slice_summary": ""}
        except BaseException:
            try:
                proc.kill()
            except ProcessLookupError:
                pass
            try:
                await proc.wait()
            except Exception:
                pass
            if isinstance(asyncio.current_task(), asyncio.Task):
                logger.warning("trace_processor_shell failed on %s", trace_path, exc_info=True)
            raise
