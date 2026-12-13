"""OS-agnostic DeviceTransport interface (Android MVP, iOS planned Phase 3)."""

from __future__ import annotations

from abc import ABC, abstractmethod
from pathlib import Path

from ..models import DeviceSnapshot, HealthSample, HygienePolicy, SoftwareSnapshot


class DeviceTransport(ABC):
    platform: str = "android"

    @abstractmethod
    async def discover_serials(self) -> list[tuple[str, str]]:
        """Return list of (serial, transport_kind) pairs."""

    @abstractmethod
    async def probe_device(self, serial: str) -> DeviceSnapshot:
        """Collect complete hardware, accelerator, memory, thermal & battery snapshot."""

    @abstractmethod
    async def probe_software(
        self, serial: str, harness_mode: str = "app", package_id: str = ""
    ) -> SoftwareSnapshot:
        """Collect OS, kernel, security posture, and engine software versions."""

    @abstractmethod
    async def sample_health(
        self, serial: str, t_ms: int, process_name: str | None = None
    ) -> HealthSample:
        """Capture one Tier 1 point-in-time system health snapshot."""

    @abstractmethod
    async def shell(self, serial: str, cmd: str, timeout_sec: float = 30.0) -> tuple[int, str, str]:
        """Run a command on device, returning (exit_code, stdout, stderr)."""

    @abstractmethod
    async def remote_sha256(self, serial: str, remote_path: str) -> str | None:
        """Return lowercase SHA-256 hex of a remote file if it exists, else None."""

    @abstractmethod
    async def push_file(
        self, serial: str, local_path: Path, remote_path: str
    ) -> None:
        """Push a local file to remote_path on device, creating parent directories."""

    @abstractmethod
    async def pull_file(
        self, serial: str, remote_path: str, local_path: Path
    ) -> None:
        """Pull a remote file to desktop local_path."""

    @abstractmethod
    async def forward_port(self, serial: str, local_port: int, remote_port: int) -> None:
        """Forward localhost:local_port to device:remote_port."""

    @abstractmethod
    async def remove_forward(self, serial: str, local_port: int) -> None:
        """Remove an existing port forward."""

    @abstractmethod
    async def apply_hygiene(self, serial: str, policy: HygienePolicy) -> dict[str, str]:
        """Apply hygiene settings (airplane mode, screen brightness) and return prior state."""

    @abstractmethod
    async def restore_hygiene(self, serial: str, prior_state: dict[str, str]) -> None:
        """Restore device hygiene settings captured before the experiment."""

    @abstractmethod
    async def check_crash_reason(self, serial: str, package_id: str) -> tuple[str, str]:
        """Inspect device exit-info / logcat to distinguish OOM_KILLED vs NATIVE_CRASH."""

    async def probe_thermals(self, serial: str) -> tuple[float | None, str]:
        """Lightweight battery temperature & thermal status probe for cooldown polling."""
        snap = await self.probe_device(serial)
        return snap.battery_temp_c, snap.thermal_status

    def reset_cpu_baseline(self, serial: str) -> None:
        """Clear cached CPU delta counters before starting a fresh health session."""
        return None

    async def connect_wireless(self, host_port: str) -> tuple[bool, str]:
        return False, f"Wireless connect not supported on {self.platform} transport."

    async def enable_wireless_tcpip(self, serial: str, port: int = 5555) -> tuple[bool, str]:
        return False, f"Wireless handoff not supported on {self.platform} transport."
