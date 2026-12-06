"""Normalized HarnessAdapter contract shared by Mode A (app) and Mode B (native_cli)."""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass, field
from typing import Any

from ..models import (
    DatasetTurn,
    DeviceSnapshot,
    HealthSample,
    InferenceMetrics,
    ModelArtifact,
    RunConfig,
)
from ..transport.base import DeviceTransport


@dataclass
class HarnessTurnOutput:
    status: str = "complete"
    output_text: str = ""
    error_message: str | None = None
    logcat_tail: str | None = None
    metrics: InferenceMetrics = field(default_factory=InferenceMetrics)
    token_timestamps_ms: list[float] = field(default_factory=list)
    health_samples: list[HealthSample] = field(default_factory=list)
    phase_markers: list[dict[str, Any]] = field(default_factory=list)
    extracted_perfetto_hint: dict[str, Any] = field(default_factory=dict)


class HarnessAdapter(ABC):
    mode: str

    @abstractmethod
    async def prepare(
        self,
        transport: DeviceTransport,
        serial: str,
        model: ModelArtifact,
        config: RunConfig,
    ) -> None:
        """Start or prepare the on-device harness prior to running dataset items."""

    @abstractmethod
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
        """Execute one inference turn and return normalized telemetry."""

    @abstractmethod
    async def reset_session(
        self, transport: DeviceTransport, serial: str, config: RunConfig, unload_model: bool = False
    ) -> None:
        """Reset KV cache or unload resident weights between items."""

    @abstractmethod
    async def teardown(self, transport: DeviceTransport, serial: str, config: RunConfig) -> None:
        """Clean up port forwards or background harness processes."""
