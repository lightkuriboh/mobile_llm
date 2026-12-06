"""Realistic Multi-Device Mock Transport for offline testing, CI, and UI development.

Simulates three distinct Android devices:
- mock-pixel-10-pro  (Google Pixel 10 Pro · Tensor G5 · 16 GB RAM · EdgeTPU + ODPM rails)
- mock-galaxy-s25    (Samsung Galaxy S25 Ultra · Snapdragon 8 Elite · 12 GB RAM · Hexagon HTP)
- mock-budget-6gb    (Redmi Note 14 · Dimensity 7300 · 6 GB RAM · Mali-G615)
"""

from __future__ import annotations

import asyncio
from pathlib import Path

from ..models import CpuCluster, DeviceSnapshot, HealthSample, HygienePolicy, SoftwareSnapshot
from .base import DeviceTransport


class MockTransport(DeviceTransport):
    platform = "android"

    def __init__(self, enabled: bool = False) -> None:
        self.enabled = enabled
        self._temps: dict[str, float] = {
            "mock-pixel-10-pro": 31.2,
            "mock-galaxy-s25": 30.8,
            "mock-budget-6gb": 32.0,
        }
        self._devices: dict[str, DeviceSnapshot] = {
            "mock-pixel-10-pro": DeviceSnapshot(
                platform="android",
                serial="mock-pixel-10-pro",
                alias="Pixel 10 Pro (Lab #1)",
                tags=["flagship", "tensor", "16gb", "odpm"],
                transport="mock",
                manufacturer="Google",
                model="Google Pixel 10 Pro",
                codename="mustang",
                soc="Google Tensor G5",
                abis=["arm64-v8a"],
                cpu_cores=8,
                cpu_clusters=[
                    CpuCluster(name="Little", cores=2, min_mhz=820, max_mhz=2150, cur_mhz=1400),
                    CpuCluster(name="Big", cores=5, min_mhz=940, max_mhz=3050, cur_mhz=2200),
                    CpuCluster(name="Prime", cores=1, min_mhz=1050, max_mhz=3780, cur_mhz=2900),
                ],
                cpu_isa=["asimddp", "bf16", "fphp", "i8mm", "sve2"],
                gpu_renderer="Imagination PowerVR DXT-48-1536 (Vulkan 1.3)",
                vulkan_version="1.3.285",
                vulkan_extensions=["shaderFloat16", "16bitStorage", "subgroupSizeControl"],
                npu_info="Google Tensor EdgeTPU (5th Gen)",
                is_google_pixel=True,
                pixel_tpu_detected=True,
                total_ram_mb=15680.0,
                avail_ram_mb=10420.0,
                swap_total_mb=4096.0,
                storage_free_mb=142500.0,
                battery_level_pct=88,
                battery_temp_c=31.2,
                charging_state="DISCHARGING",
                usb_powered=False,
                thermal_status="NONE",
                thermal_zones={"battery": 31.2, "soc_tpu": 34.5, "cpu_big": 36.1},
                power_rails=["S2M_VDD_CPUCL2", "S4M_VDD_GPU", "S6M_VDD_TPU", "S8M_VDD_MEM"],
            ),
            "mock-galaxy-s25": DeviceSnapshot(
                platform="android",
                serial="mock-galaxy-s25",
                alias="Galaxy S25 Ultra (Lab #2)",
                tags=["flagship", "snapdragon", "12gb"],
                transport="mock",
                manufacturer="Samsung",
                model="Samsung Galaxy S25 Ultra",
                codename="pa3q",
                soc="Qualcomm Snapdragon 8 Elite (SM8750)",
                abis=["arm64-v8a"],
                cpu_cores=8,
                cpu_clusters=[
                    CpuCluster(name="Performance", cores=6, min_mhz=1017, max_mhz=3530, cur_mhz=2400),
                    CpuCluster(name="Prime", cores=2, min_mhz=1190, max_mhz=4470, cur_mhz=3100),
                ],
                cpu_isa=["asimddp", "bf16", "fphp", "i8mm", "sve2"],
                gpu_renderer="Qualcomm Adreno 830",
                vulkan_version="1.3.290",
                vulkan_extensions=["shaderFloat16", "16bitStorage", "cooperativeMatrix"],
                npu_info="Qualcomm Hexagon HTP (QNN 2.28)",
                is_google_pixel=False,
                pixel_tpu_detected=False,
                total_ram_mb=11420.0,
                avail_ram_mb=7210.0,
                swap_total_mb=4096.0,
                storage_free_mb=98400.0,
                battery_level_pct=79,
                battery_temp_c=30.8,
                charging_state="CHARGING",
                usb_powered=True,
                thermal_status="NONE",
                thermal_zones={"battery": 30.8, "soc_cpu": 35.4, "gpu": 33.9},
                power_rails=[],
            ),
            "mock-budget-6gb": DeviceSnapshot(
                platform="android",
                serial="mock-budget-6gb",
                alias="Budget 6GB Tier (Lab #3)",
                tags=["budget", "dimensity", "6gb"],
                transport="mock",
                manufacturer="Xiaomi",
                model="Xiaomi Redmi Note 14",
                codename="malachite",
                soc="MediaTek Dimensity 7300",
                abis=["arm64-v8a"],
                cpu_cores=8,
                cpu_clusters=[
                    CpuCluster(name="Little", cores=4, min_mhz=650, max_mhz=2000, cur_mhz=1200),
                    CpuCluster(name="Big", cores=4, min_mhz=800, max_mhz=2500, cur_mhz=1800),
                ],
                cpu_isa=["asimddp", "fphp", "i8mm"],
                gpu_renderer="ARM Mali-G615 MC2",
                vulkan_version="1.3.261",
                vulkan_extensions=["shaderFloat16"],
                npu_info="MediaTek APU 655",
                is_google_pixel=False,
                pixel_tpu_detected=False,
                total_ram_mb=5780.0,
                avail_ram_mb=2950.0,
                swap_total_mb=3072.0,
                storage_free_mb=24800.0,
                battery_level_pct=64,
                battery_temp_c=32.0,
                charging_state="DISCHARGING",
                usb_powered=False,
                thermal_status="NONE",
                thermal_zones={"battery": 32.0, "soc": 36.0},
                power_rails=[],
            ),
        }

    def heat_device(self, serial: str, delta_c: float) -> None:
        cur = self._temps.get(serial, 31.0)
        self._temps[serial] = round(max(28.0, min(48.0, cur + delta_c)), 1)

    def cool_device(self, serial: str, step_c: float = 1.5) -> float:
        cur = self._temps.get(serial, 31.0)
        nxt = round(max(30.5, cur - step_c), 1)
        self._temps[serial] = nxt
        return nxt

    async def discover_serials(self) -> list[tuple[str, str]]:
        if not self.enabled:
            return []
        return [(s, "mock") for s in self._devices]

    async def probe_device(self, serial: str) -> DeviceSnapshot:
        base = self._devices[serial]
        temp = self._temps.get(serial, base.battery_temp_c or 31.0)
        thermal = "NONE" if temp < 37.0 else ("LIGHT" if temp < 40.0 else "MODERATE")
        return base.model_copy(update={"battery_temp_c": temp, "thermal_status": thermal})

    async def probe_software(
        self, serial: str, harness_mode: str = "app", package_id: str = ""
    ) -> SoftwareSnapshot:
        sdk = 36 if "pixel" in serial else (35 if "galaxy" in serial else 34)
        return SoftwareSnapshot(
            platform="android",
            os_version=f"Android {sdk - 20}",
            sdk_int=sdk,
            build_fingerprint=f"mock/{serial}/release-keys:2026.12",
            security_patch="2026-11-05",
            kernel_version="6.6.48-android16-mock",
            selinux_mode="Enforcing",
            rooted=False,
            harness_mode=harness_mode,  # type: ignore[arg-type]
            harness_version="0.1.0-profiler",
            engine_versions={
                "llama_cpp": "llamadart 0.23.1 (b5120)",
                "litert_lm": "flutter_edge_ai_litertlm 1.22.1",
                "onnx": "onnxruntime-genai 0.20.0-a",
                "executorch": "executorch_flutter 0.9.1",
            },
            attestation_report={
                "securityLevel": "STRONGBOX" if "pixel" in serial else "TEE",
                "verifiedBootState": "VERIFIED",
                "deviceLocked": True,
                "hardwareBacked": True,
                "isDebuggable": False,
                "isEmulator": False,
            },
        )

    async def sample_health(
        self, serial: str, t_ms: int, process_name: str | None = None
    ) -> HealthSample:
        dev = await self.probe_device(serial)
        temp = dev.battery_temp_c or 31.5
        return HealthSample(
            t_ms=t_ms,
            app_rss_mb=1850.0,
            peak_rss_mb=1920.0,
            app_pss_mb=1790.0,
            vulkan_mem_mb=620.0,
            device_used_ram_mb=round(dev.total_ram_mb - dev.avail_ram_mb, 1),
            device_avail_ram_mb=dev.avail_ram_mb,
            device_total_ram_mb=dev.total_ram_mb,
            cpu_percent=58.0,
            gpu_percent=64.0,
            gpu_mhz=890,
            tpu_percent=72.0 if dev.pixel_tpu_detected else None,
            is_google_pixel=dev.is_google_pixel,
            pixel_tpu_detected=dev.pixel_tpu_detected,
            thermal_status=dev.thermal_status,
            battery_temp_c=temp,
            soc_temp_c=round(temp + 5.2, 1),
            power_w=4.2 if "pixel" in serial else 4.9,
        )

    async def shell(self, serial: str, cmd: str, timeout_sec: float = 30.0) -> tuple[int, str, str]:
        await asyncio.sleep(0.01)
        return 0, "", ""

    async def remote_sha256(self, serial: str, remote_path: str) -> str | None:
        return None

    async def push_file(self, serial: str, local_path: Path, remote_path: str) -> None:
        await asyncio.sleep(0.02)

    async def pull_file(self, serial: str, remote_path: str, local_path: Path) -> None:
        await asyncio.sleep(0.02)

    async def forward_port(self, serial: str, local_port: int, remote_port: int) -> None:
        await asyncio.sleep(0.01)

    async def remove_forward(self, serial: str, local_port: int) -> None:
        await asyncio.sleep(0.01)

    async def apply_hygiene(self, serial: str, policy: HygienePolicy) -> dict[str, str]:
        return {"mock": "1"}

    async def restore_hygiene(self, serial: str, prior_state: dict[str, str]) -> None:
        return None

    async def check_crash_reason(self, serial: str, package_id: str) -> tuple[str, str]:
        return "oom_killed", "lowmemorykiller: Kill 'dev.localchat.mobile_llm_app' (adj 0) to free RAM"
