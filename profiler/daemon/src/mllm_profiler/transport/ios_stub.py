"""Planned Phase 3 iOS DeviceTransport stub (`xcrun devicectl` / `xctrace`).

Documents the exact contract so iOS physical device profiling drops cleanly into
the same orchestrator, matrix schema, and reporting pipeline without rewrites.
"""

from __future__ import annotations

from pathlib import Path

from ..models import DeviceSnapshot, HealthSample, HygienePolicy, SoftwareSnapshot
from .base import DeviceTransport


class IosTransportStub(DeviceTransport):
    platform = "ios"

    async def discover_serials(self) -> list[tuple[str, str]]:
        return []

    async def probe_device(self, serial: str) -> DeviceSnapshot:
        raise NotImplementedError(
            "iOS support is planned for Phase 3 via xcrun devicectl / pymobiledevice3."
        )

    async def probe_software(
        self, serial: str, harness_mode: str = "app", package_id: str = ""
    ) -> SoftwareSnapshot:
        raise NotImplementedError("iOS software probing is planned for Phase 3.")

    async def sample_health(
        self, serial: str, t_ms: int, process_name: str | None = None
    ) -> HealthSample:
        raise NotImplementedError("iOS health telemetry (Mach task_info / thermalState) is Phase 3.")

    async def shell(self, serial: str, cmd: str, timeout_sec: float = 30.0) -> tuple[int, str, str]:
        raise NotImplementedError("iOS remote execution is planned for Phase 3.")

    async def remote_sha256(self, serial: str, remote_path: str) -> str | None:
        return None

    async def push_file(self, serial: str, local_path: Path, remote_path: str) -> None:
        raise NotImplementedError("iOS asset sync is planned for Phase 3.")

    async def pull_file(self, serial: str, remote_path: str, local_path: Path) -> None:
        raise NotImplementedError("iOS trace pull (xctrace) is planned for Phase 3.")

    async def forward_port(self, serial: str, local_port: int, remote_port: int) -> None:
        raise NotImplementedError("iOS port forwarding is planned for Phase 3.")

    async def remove_forward(self, serial: str, local_port: int) -> None:
        raise NotImplementedError("iOS port forwarding is planned for Phase 3.")

    async def apply_hygiene(self, serial: str, policy: HygienePolicy) -> dict[str, str]:
        return {}

    async def restore_hygiene(self, serial: str, prior_state: dict[str, str]) -> None:
        return None

    async def check_crash_reason(self, serial: str, package_id: str) -> tuple[str, str]:
        return "error", "iOS crash inspection planned for Phase 3."
