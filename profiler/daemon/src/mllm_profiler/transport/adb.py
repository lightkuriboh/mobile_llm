"""Android ADB transport implementing discovery, full HW/SW probing, sync, and telemetry."""

from __future__ import annotations

import asyncio
import logging
import re
import shlex
import shutil
from collections import defaultdict
from pathlib import Path

from ..models import CpuCluster, DeviceSnapshot, HealthSample, HygienePolicy, SoftwareSnapshot
from .base import DeviceTransport

logger = logging.getLogger(__name__)

_SAFE_SERIAL_RE = re.compile(r"^[A-Za-z0-9._:@][A-Za-z0-9._:@-]{0,127}$")
_SAFE_PKG_RE = re.compile(r"^[A-Za-z0-9_.-]{1,128}$")
_SAFE_HOST_PORT_RE = re.compile(r"^[A-Za-z0-9._:\[\]-]{1,128}$")


def _validate_serial(serial: str) -> str:
    if not _SAFE_SERIAL_RE.match(serial):
        raise ValueError(f"Invalid ADB device serial: {serial!r}")
    return serial


def _validate_package(package_id: str) -> str:
    if not _SAFE_PKG_RE.match(package_id):
        raise ValueError(f"Invalid Android package/process name: {package_id!r}")
    return package_id


class AdbTransport(DeviceTransport):
    """Production Android transport backed by `adb` over USB and Wireless TCP."""

    platform = "android"

    def __init__(self, adb_path: str | None = None) -> None:
        self.adb_path = adb_path or shutil.which("adb") or "adb"
        self._last_cpu_totals: dict[str, tuple[int, int]] = {}

    @property
    def available(self) -> bool:
        return shutil.which(self.adb_path) is not None or Path(self.adb_path).exists()

    def reset_cpu_baseline(self, serial: str) -> None:
        self._last_cpu_totals.pop(serial, None)

    async def _run_adb(
        self, args: list[str], timeout_sec: float = 30.0
    ) -> tuple[int, str, str]:
        if not self.available:
            return 127, "", "adb executable not found on PATH"
        proc = await asyncio.create_subprocess_exec(
            self.adb_path,
            *args,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        try:
            out_b, err_b = await asyncio.wait_for(proc.communicate(), timeout=timeout_sec)
        except TimeoutError:
            try:
                proc.kill()
            except ProcessLookupError:
                pass
            await proc.communicate()
            logger.warning("adb %s timed out after %.1fs", args[:3], timeout_sec)
            return 124, "", f"adb timed out after {timeout_sec}s"
        except BaseException:
            try:
                proc.kill()
            except ProcessLookupError:
                pass
            try:
                await proc.wait()
            except Exception:
                pass
            raise
        rc = proc.returncode or 0
        out = out_b.decode("utf-8", errors="replace")
        err = err_b.decode("utf-8", errors="replace")
        if rc != 0:
            logger.debug("adb %s exited %d: %s", args[:3], rc, err.strip()[:200])
        return rc, out, err

    async def shell(self, serial: str, cmd: str, timeout_sec: float = 30.0) -> tuple[int, str, str]:
        _validate_serial(serial)
        return await self._run_adb(["-s", serial, "shell", cmd], timeout_sec=timeout_sec)

    async def probe_thermals(self, serial: str) -> tuple[float | None, str]:
        """Lightweight single-command thermal/battery probe to avoid heating device during cooldown."""
        _, raw, _ = await self.shell(
            serial,
            "dumpsys battery 2>/dev/null | grep -m1 'temperature:'; "
            "dumpsys thermalservice 2>/dev/null | grep -m1 'Current status:'",
            timeout_sec=5.0,
        )
        temp_c: float | None = None
        thermal = "UNKNOWN"
        for line in raw.splitlines():
            s = line.strip()
            if s.startswith("temperature:"):
                tenths = _safe_int(s.split(":", 1)[1])
                if tenths is not None:
                    temp_c = round(tenths / 10.0, 1)
            elif "Current status:" in s:
                thermal = _map_thermal_status(s.split(":", 1)[1].strip())
        return temp_c, thermal

    async def discover_serials(self) -> list[tuple[str, str]]:
        code, stdout, _ = await self._run_adb(["devices", "-l"], timeout_sec=5.0)
        if code != 0:
            return []
        found: list[tuple[str, str]] = []
        for line in stdout.splitlines()[1:]:
            line = line.strip()
            if not line or "offline" in line or "unauthorized" in line:
                continue
            parts = line.split()
            if len(parts) < 2 or parts[1] != "device":
                continue
            serial = parts[0]
            if serial.startswith("emulator-"):
                kind = "emulator"
            elif ":" in serial:
                kind = "wireless"
            else:
                kind = "usb"
            found.append((serial, kind))
        return found

    async def probe_device(self, serial: str) -> DeviceSnapshot:
        transport_kind = (
            "emulator"
            if serial.startswith("emulator-")
            else ("wireless" if ":" in serial else "usb")
        )
        # Batch lightweight read-only shell probes into minimal round-trips
        prop_cmd = (
            "for p in ro.product.manufacturer ro.product.brand ro.product.model "
            "ro.product.device ro.soc.model ro.hardware ro.product.cpu.abilist "
            "ro.build.fingerprint; do echo \"$p=$(getprop $p)\"; done"
        )
        _, prop_out, _ = await self.shell(serial, prop_cmd, timeout_sec=10.0)
        props: dict[str, str] = {}
        for line in prop_out.splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                props[k.strip()] = v.strip()

        manufacturer = props.get("ro.product.manufacturer") or "Unknown"
        brand = props.get("ro.product.brand") or ""
        raw_model = props.get("ro.product.model") or serial
        model = f"{manufacturer} {raw_model}".strip() if manufacturer.lower() not in raw_model.lower() else raw_model
        soc = props.get("ro.soc.model") or props.get("ro.hardware") or "Unknown"
        abis = [a for a in props.get("ro.product.cpu.abilist", "").split(",") if a]
        fp = props.get("ro.build.fingerprint", "").lower()
        is_emulator = (
            transport_kind == "emulator"
            or "generic" in fp
            or "emulator" in fp
            or "sdk_gphone" in raw_model.lower()
        )
        is_google_pixel = (
            manufacturer.lower() == "google"
            or brand.lower() == "google"
            or "pixel" in raw_model.lower()
            or "tensor" in soc.lower()
        )

        # CPU topology + ISA features
        _, cpu_raw, _ = await self.shell(
            serial,
            "nproc; grep -m1 '^Features' /proc/cpuinfo; "
            "for c in /sys/devices/system/cpu/cpu[0-9]*; do "
            "min=$(cat $c/cpufreq/cpuinfo_min_freq 2>/dev/null || echo 0); "
            "max=$(cat $c/cpufreq/cpuinfo_max_freq 2>/dev/null || echo 0); "
            "cur=$(cat $c/cpufreq/scaling_cur_freq 2>/dev/null || echo 0); "
            "echo \"CORE:$min:$max:$cur\"; done",
            timeout_sec=10.0,
        )
        cpu_cores = 0
        cpu_isa: list[str] = []
        cluster_buckets: dict[tuple[int, int], list[int]] = defaultdict(list)
        interesting_isa = {"asimddp", "i8mm", "fphp", "asimdhp", "bf16", "sve", "sve2", "dotprod"}
        for line in cpu_raw.splitlines():
            line = line.strip()
            if line.isdigit() and cpu_cores == 0:
                cpu_cores = int(line)
            elif line.startswith("Features"):
                feats = line.split(":", 1)[1].split()
                cpu_isa = sorted(f for f in feats if f in interesting_isa)
            elif line.startswith("CORE:"):
                parts = line.split(":")
                if len(parts) == 4:
                    lo = (_safe_int(parts[1]) or 0) // 1000
                    hi = (_safe_int(parts[2]) or 0) // 1000
                    cur = (_safe_int(parts[3]) or 0) // 1000
                    if hi > 0:
                        cluster_buckets[(lo, hi)].append(cur)

        clusters: list[CpuCluster] = []
        sorted_buckets = sorted(cluster_buckets.items(), key=lambda kv: kv[0][1])
        cluster_names = (
            ["Little", "Big", "Prime"]
            if len(sorted_buckets) == 3
            else (["Little", "Big"] if len(sorted_buckets) == 2 else ["Cluster 0"])
        )
        for idx, ((lo, hi), curs) in enumerate(sorted_buckets):
            cname = cluster_names[idx] if idx < len(cluster_names) else f"Cluster {idx}"
            avg_cur = int(sum(curs) / len(curs)) if curs and any(curs) else None
            clusters.append(
                CpuCluster(name=cname, cores=len(curs), min_mhz=lo, max_mhz=hi, cur_mhz=avg_cur)
            )

        # Memory, storage, GPU/Vulkan, NPU, battery, thermal
        _, sys_raw, _ = await self.shell(
            serial,
            "grep -E '^(MemTotal|MemAvailable|SwapTotal):' /proc/meminfo; "
            "df -Pk /data 2>/dev/null | tail -n 1; "
            "dumpsys SurfaceFlinger 2>/dev/null | grep -m1 'GLES:'; "
            "pm list features 2>/dev/null | grep -i vulkan; "
            "ls /dev/edgetpu* /sys/class/edgetpu /vendor/lib64/libQnnHtp.so 2>/dev/null | head -n 5; "
            "dumpsys battery 2>/dev/null | grep -E 'level:|temperature:|status:|USB powered:'; "
            "dumpsys thermalservice 2>/dev/null | grep -m1 'Current status:'",
            timeout_sec=10.0,
        )
        total_ram_mb = avail_ram_mb = swap_total_mb = storage_free_mb = 0.0
        gpu_renderer = "Unknown"
        vulkan_version = "Unavailable"
        npu_hits: list[str] = []
        battery_level: int | None = None
        battery_temp_c: float | None = None
        charging_state = "UNKNOWN"
        usb_powered: bool | None = None
        thermal_status = "UNKNOWN"

        for line in sys_raw.splitlines():
            s = line.strip()
            if s.startswith("MemTotal:"):
                total_ram_mb = _parse_kb(s) / 1024.0
            elif s.startswith("MemAvailable:"):
                avail_ram_mb = _parse_kb(s) / 1024.0
            elif s.startswith("SwapTotal:"):
                swap_total_mb = _parse_kb(s) / 1024.0
            elif s.startswith("/") and len(s.split()) >= 5 and s.split()[3].isdigit():
                storage_free_mb = int(s.split()[3]) / 1024.0
            elif s.startswith("GLES:"):
                gpu_renderer = s.replace("GLES:", "").strip()
            elif "vulkan.version=" in s:
                raw_v = s.split("=", 1)[1].strip()
                if raw_v.isdigit():
                    v = int(raw_v)
                    vulkan_version = f"{(v >> 22) & 0x3ff}.{(v >> 12) & 0x3ff}.{v & 0xfff}"
            elif "edgetpu" in s.lower():
                npu_hits.append("Google Tensor EdgeTPU")
            elif "libQnnHtp" in s:
                npu_hits.append("Qualcomm Hexagon HTP (QNN)")
            elif s.startswith("level:"):
                battery_level = _safe_int(s.split(":", 1)[1])
            elif s.startswith("temperature:"):
                tenths = _safe_int(s.split(":", 1)[1])
                if tenths is not None:
                    battery_temp_c = round(tenths / 10.0, 1)
            elif s.startswith("USB powered:"):
                usb_powered = "true" in s.lower()
            elif s.startswith("status:"):
                code_s = _safe_int(s.split(":", 1)[1])
                charging_state = {
                    2: "CHARGING",
                    3: "DISCHARGING",
                    4: "NOT_CHARGING",
                    5: "FULL",
                }.get(code_s or 0, "UNKNOWN")
            elif "Current status:" in s:
                thermal_status = _map_thermal_status(s.split(":", 1)[1].strip())

        pixel_tpu = any("EdgeTPU" in h for h in npu_hits)
        npu_info = ", ".join(dict.fromkeys(npu_hits)) if npu_hits else "None detected"

        return DeviceSnapshot(
            platform="android",
            serial=serial,
            alias=model,
            transport=transport_kind,  # type: ignore[arg-type]
            manufacturer=manufacturer,
            model=model,
            codename=props.get("ro.product.device", ""),
            soc=soc,
            abis=abis,
            cpu_cores=cpu_cores,
            cpu_clusters=clusters,
            cpu_isa=cpu_isa,
            gpu_renderer=gpu_renderer,
            vulkan_version=vulkan_version,
            npu_info=npu_info,
            is_google_pixel=is_google_pixel,
            pixel_tpu_detected=pixel_tpu,
            total_ram_mb=round(total_ram_mb, 1),
            avail_ram_mb=round(avail_ram_mb, 1),
            swap_total_mb=round(swap_total_mb, 1),
            storage_free_mb=round(storage_free_mb, 1),
            battery_level_pct=battery_level,
            battery_temp_c=battery_temp_c,
            charging_state=charging_state,
            usb_powered=usb_powered,
            thermal_status=thermal_status,
            is_emulator=is_emulator,
        )

    async def probe_software(
        self, serial: str, harness_mode: str = "app", package_id: str = ""
    ) -> SoftwareSnapshot:
        cmd = (
            "echo \"rel=$(getprop ro.build.version.release)\"; "
            "echo \"sdk=$(getprop ro.build.version.sdk)\"; "
            "echo \"fp=$(getprop ro.build.fingerprint)\"; "
            "echo \"patch=$(getprop ro.build.version.security_patch)\"; "
            "echo \"kernel=$(uname -r)\"; "
            "echo \"selinux=$(getenforce 2>/dev/null || echo Unknown)\"; "
            "echo \"su=$(which su 2>/dev/null || echo '')\""
        )
        _, out, _ = await self.shell(serial, cmd, timeout_sec=10.0)
        kv: dict[str, str] = {}
        for line in out.splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                kv[k.strip()] = v.strip()

        engine_versions: dict[str, str] = {}
        if package_id:
            safe_pkg = shlex.quote(_validate_package(package_id))
            _, pkg_out, _ = await self.shell(
                serial,
                f"dumpsys package {safe_pkg} 2>/dev/null | grep -m1 versionName",
                timeout_sec=5.0,
            )
            if "versionName=" in pkg_out:
                engine_versions["app_package"] = pkg_out.split("versionName=", 1)[1].strip()

        return SoftwareSnapshot(
            platform="android",
            os_version=f"Android {kv.get('rel', 'Unknown')}",
            sdk_int=_safe_int(kv.get("sdk", "0")) or 0,
            build_fingerprint=kv.get("fp", ""),
            security_patch=kv.get("patch", ""),
            kernel_version=kv.get("kernel", ""),
            selinux_mode=kv.get("selinux", "Unknown"),
            rooted=bool(kv.get("su")),
            harness_mode=harness_mode,  # type: ignore[arg-type]
            engine_versions=engine_versions,
        )

    async def sample_health(
        self, serial: str, t_ms: int, process_name: str | None = None
    ) -> HealthSample:
        pkg = _validate_package(process_name or "dev.localchat.mobile_llm_app")
        safe_pkg = shlex.quote(pkg)
        cmd = (
            "head -n 1 /proc/stat; "
            "grep -E '^(MemTotal|MemAvailable):' /proc/meminfo; "
            f"dumpsys meminfo {safe_pkg} 2>/dev/null | grep -E 'TOTAL PSS:|TOTAL RSS:|Graphics:'; "
            "cat /sys/class/kgsl/kgsl-3d0/gpu_busy_percentage 2>/dev/null | sed 's/^/GPU_PCT:/'; "
            "cat /sys/class/kgsl/kgsl-3d0/devfreq/cur_freq 2>/dev/null | sed 's/^/GPU_HZ:/'; "
            "cat /sys/class/edgetpu/edgetpu-soc/utilization 2>/dev/null | sed 's/^/TPU_PCT:/'; "
            "cat /sys/class/power_supply/battery/current_now 2>/dev/null | sed 's/^/SYS_CURR:/'; "
            "cat /sys/class/power_supply/battery/voltage_now 2>/dev/null | sed 's/^/SYS_VOLT:/'; "
            "dumpsys battery 2>/dev/null | grep -E 'temperature:|voltage:|current now:'; "
            "dumpsys thermalservice 2>/dev/null | grep -m1 'Current status:'"
        )
        _, out, _ = await self.shell(serial, cmd, timeout_sec=5.0)
        cpu_pct: float | None = None
        total_ram_mb: float | None = None
        avail_ram_mb: float | None = None
        app_rss_mb = 0.0
        app_pss_mb: float | None = None
        vulkan_mb: float | None = None
        gpu_pct: float | None = None
        gpu_mhz: int | None = None
        tpu_pct: float | None = None
        battery_temp_c: float | None = None
        battery_mv: float | None = None
        battery_ma: float | None = None
        thermal_status: str | None = None

        for line in out.splitlines():
            s = line.strip()
            if s.startswith("cpu "):
                parts = [int(x) for x in s.split()[1:9] if x.isdigit()]
                if len(parts) >= 4:
                    idle = parts[3] + (parts[4] if len(parts) > 4 else 0)
                    total = sum(parts)
                    prev = self._last_cpu_totals.get(serial)
                    self._last_cpu_totals[serial] = (total, idle)
                    if prev and total > prev[0]:
                        dt = total - prev[0]
                        di = idle - prev[1]
                        cpu_pct = round(max(0.0, min(100.0, (dt - di) / dt * 100.0)), 1)
            elif s.startswith("MemTotal:"):
                total_ram_mb = round(_parse_kb(s) / 1024.0, 1)
            elif s.startswith("MemAvailable:"):
                avail_ram_mb = round(_parse_kb(s) / 1024.0, 1)
            elif "TOTAL RSS:" in s or "TOTAL PSS:" in s:
                m_rss = re.search(r"TOTAL RSS:\s*(\d+)", s)
                if m_rss:
                    app_rss_mb = round(int(m_rss.group(1)) / 1024.0, 1)
                m_pss = re.search(r"TOTAL PSS:\s*(\d+)", s)
                if m_pss:
                    app_pss_mb = round(int(m_pss.group(1)) / 1024.0, 1)
            elif s.startswith("Graphics:"):
                nums = [int(x) for x in s.split()[1:] if x.isdigit()]
                if nums:
                    vulkan_mb = round(nums[0] / 1024.0, 1)
            elif s.startswith("GPU_PCT:"):
                m = re.search(r"(\d+(?:\.\d+)?)", s)
                if m:
                    gpu_pct = min(100.0, float(m.group(1)))
            elif s.startswith("GPU_HZ:"):
                hz = _safe_int(s.split(":", 1)[1])
                if hz:
                    gpu_mhz = hz // 1_000_000
            elif s.startswith("TPU_PCT:"):
                m = re.search(r"(\d+(?:\.\d+)?)", s)
                if m:
                    tpu_pct = min(100.0, float(m.group(1)))
            elif s.startswith("SYS_CURR:"):
                raw_c = _safe_int(s.split(":", 1)[1])
                if raw_c is not None:
                    # Linux power_supply current_now is microamps (µA).
                    battery_ma = abs(raw_c) / 1000.0
            elif s.startswith("SYS_VOLT:"):
                raw_v = _safe_int(s.split(":", 1)[1])
                if raw_v and raw_v > 0:
                    battery_mv = raw_v / 1000.0 if raw_v > 100_000 else float(raw_v)
            elif s.startswith("temperature:"):
                tenths = _safe_int(s.split(":", 1)[1])
                if tenths is not None:
                    battery_temp_c = round(tenths / 10.0, 1)
            elif s.startswith("voltage:") and battery_mv is None:
                mv = _safe_int(s.split(":", 1)[1])
                if mv:
                    battery_mv = float(mv)
            elif s.startswith("current now:") and battery_ma is None:
                ua = _safe_int(s.split(":", 1)[1])
                if ua is not None:
                    battery_ma = abs(ua) / 1000.0 if abs(ua) > 50_000 else abs(float(ua))
            elif "Current status:" in s:
                thermal_status = _map_thermal_status(s.split(":", 1)[1].strip())

        used_ram_mb = (
            round(max(0.0, total_ram_mb - avail_ram_mb), 1)
            if total_ram_mb is not None and avail_ram_mb is not None
            else None
        )
        power_w = (
            round((battery_ma * battery_mv) / 1_000_000.0, 2)
            if battery_ma is not None and battery_mv is not None
            else None
        )
        return HealthSample(
            t_ms=t_ms,
            app_rss_mb=app_rss_mb,
            peak_rss_mb=app_rss_mb,
            app_pss_mb=app_pss_mb,
            vulkan_mem_mb=vulkan_mb,
            device_used_ram_mb=used_ram_mb,
            device_avail_ram_mb=avail_ram_mb,
            device_total_ram_mb=total_ram_mb,
            cpu_percent=cpu_pct,
            gpu_percent=gpu_pct,
            gpu_mhz=gpu_mhz,
            tpu_percent=tpu_pct,
            thermal_status=thermal_status,
            battery_temp_c=battery_temp_c,
            power_w=power_w,
            battery_ma=battery_ma,
            battery_mv=battery_mv,
        )

    async def remote_sha256(self, serial: str, remote_path: str) -> str | None:
        code, out, _ = await self.shell(
            serial, f"sha256sum {shlex.quote(remote_path)} 2>/dev/null", timeout_sec=120.0
        )
        if code != 0 or not out.strip():
            return None
        token = out.strip().split()[0].lower()
        return token if len(token) == 64 else None

    async def push_file(self, serial: str, local_path: Path, remote_path: str) -> None:
        _validate_serial(serial)
        parent = str(Path(remote_path).parent)
        await self.shell(serial, f"mkdir -p {shlex.quote(parent)}", timeout_sec=10.0)
        code, _, err = await self._run_adb(
            ["-s", serial, "push", str(local_path), remote_path], timeout_sec=600.0
        )
        if code != 0:
            raise RuntimeError(f"adb push failed for {local_path.name}: {err.strip()}")

    async def pull_file(self, serial: str, remote_path: str, local_path: Path) -> None:
        _validate_serial(serial)
        local_path.parent.mkdir(parents=True, exist_ok=True)
        code, _, err = await self._run_adb(
            ["-s", serial, "pull", remote_path, str(local_path)], timeout_sec=300.0
        )
        if code != 0:
            raise RuntimeError(f"adb pull failed for {remote_path}: {err.strip()}")

    async def forward_port(self, serial: str, local_port: int, remote_port: int) -> None:
        _validate_serial(serial)
        code, _, err = await self._run_adb(
            ["-s", serial, "forward", f"tcp:{local_port}", f"tcp:{remote_port}"],
            timeout_sec=10.0,
        )
        if code != 0:
            raise RuntimeError(f"adb forward failed: {err.strip()}")

    async def remove_forward(self, serial: str, local_port: int) -> None:
        _validate_serial(serial)
        await self._run_adb(["-s", serial, "forward", "--remove", f"tcp:{local_port}"])

    async def apply_hygiene(self, serial: str, policy: HygienePolicy) -> dict[str, str]:
        prior: dict[str, str] = {}
        if policy.airplane_mode:
            _, cur, _ = await self.shell(serial, "settings get global airplane_mode_on")
            prior["airplane_mode_on"] = cur.strip() or "0"
            await self.shell(serial, "cmd connectivity airplane-mode enable")
        if policy.screen_brightness is not None:
            brightness = max(0, min(255, int(policy.screen_brightness)))
            _, cur_b, _ = await self.shell(serial, "settings get system screen_brightness")
            prior["screen_brightness"] = cur_b.strip()
            await self.shell(
                serial,
                f"settings put system screen_brightness {brightness}",
            )
        return prior

    async def restore_hygiene(self, serial: str, prior_state: dict[str, str]) -> None:
        if "airplane_mode_on" in prior_state and prior_state["airplane_mode_on"] == "0":
            await self.shell(serial, "cmd connectivity airplane-mode disable")
        if prior_state.get("screen_brightness", "").isdigit():
            await self.shell(
                serial,
                f"settings put system screen_brightness {prior_state['screen_brightness']}",
            )

    async def check_crash_reason(self, serial: str, package_id: str) -> tuple[str, str]:
        safe_pkg = shlex.quote(_validate_package(package_id))
        _, exit_out, _ = await self.shell(
            serial,
            f"dumpsys activity exit-info {safe_pkg} 2>/dev/null | head -n 40",
            timeout_sec=8.0,
        )
        _, log_out, _ = await self.shell(
            serial,
            "logcat -d -t 40 *:E lowmemorykiller:I 2>/dev/null",
            timeout_sec=8.0,
        )
        combined = f"{exit_out}\n{log_out}"
        if "LOW_MEMORY" in combined or "lowmemorykiller" in combined.lower() or "OutOfMemory" in combined:
            return "oom_killed", combined[-2000:]
        if "CRASH_NATIVE" in combined or "SIGSEGV" in combined or "SIGABRT" in combined:
            return "native_crash", combined[-2000:]
        return "error", combined[-2000:]

    async def connect_wireless(self, host_port: str) -> tuple[bool, str]:
        hp = host_port.strip()
        if not hp or hp.startswith("-") or not _SAFE_HOST_PORT_RE.match(hp):
            return False, f"Invalid wireless host:port '{host_port}'"
        code, out, err = await self._run_adb(["connect", hp], timeout_sec=10.0)
        msg = (out or err).strip()
        low = msg.lower()
        ok = code == 0 and bool(re.search(r"\b(?:connected to|already connected)\b", low))
        return ok, msg

    async def enable_wireless_tcpip(self, serial: str, port: int = 5555) -> tuple[bool, str]:
        _validate_serial(serial)
        if not (1 <= port <= 65535):
            return False, f"Invalid TCP port: {port}"
        _, ip_out, _ = await self.shell(
            serial,
            "ip -f inet addr show wlan0 2>/dev/null",
            timeout_sec=5.0,
        )
        ip_match = re.search(r"\binet\s+(\d{1,3}(?:\.\d{1,3}){3})/", ip_out)
        if ip_match:
            ip = ip_match.group(1)
        else:
            bare = re.search(r"\b(\d{1,3}(?:\.\d{1,3}){3})\b", ip_out)
            ip = bare.group(1) if bare else ""
        code, out, err = await self._run_adb(["-s", serial, "tcpip", str(port)], timeout_sec=10.0)
        if code != 0:
            return False, (err or out).strip()
        if not ip:
            return True, f"TCP/IP enabled on port {port}. Connect manually with device Wi-Fi IP."
        await asyncio.sleep(1.0)
        return await self.connect_wireless(f"{ip}:{port}")


def _parse_kb(line: str) -> int:
    m = re.search(r"(\d+)", line)
    return int(m.group(1)) if m else 0


def _safe_int(raw: str) -> int | None:
    m = re.search(r"-?\d+", raw.strip())
    return int(m.group(0)) if m else None


def _map_thermal_status(raw: str) -> str:
    if raw.isdigit():
        return {
            0: "NONE",
            1: "LIGHT",
            2: "MODERATE",
            3: "SEVERE",
            4: "CRITICAL",
            5: "EMERGENCY",
            6: "SHUTDOWN",
        }.get(int(raw), "UNKNOWN")
    upper = raw.upper()
    for name in ("NONE", "LIGHT", "MODERATE", "SEVERE", "CRITICAL", "EMERGENCY", "SHUTDOWN"):
        if name in upper:
            return name
    return "UNKNOWN"
