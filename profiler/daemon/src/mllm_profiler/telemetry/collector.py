"""Tier 1 continuous lightweight system health collector during inference."""

from __future__ import annotations

import asyncio
import time
from collections.abc import Awaitable, Callable

from ..models import HealthSample
from ..transport.base import DeviceTransport


class HealthCollector:
    """Periodically polls ADB/OS system health without perturbing on-device UI."""

    def __init__(
        self,
        transport: DeviceTransport,
        serial: str,
        interval_ms: int = 250,
        max_samples: int = 1200,
        process_name: str | None = None,
        on_sample: Callable[[HealthSample], Awaitable[None]] | None = None,
    ) -> None:
        self.transport = transport
        self.serial = serial
        self.interval_s = max(0.1, interval_ms / 1000.0)
        self.max_samples = max_samples
        self.process_name = process_name
        self.on_sample = on_sample
        self.samples: list[HealthSample] = []
        self._stop = asyncio.Event()
        self._task: asyncio.Task[None] | None = None
        self._t0 = 0.0

    async def start(self) -> None:
        self._t0 = time.monotonic()
        self._stop.clear()
        self.samples.clear()
        self._task = asyncio.create_task(self._loop())

    async def _loop(self) -> None:
        while not self._stop.is_set() and len(self.samples) < self.max_samples:
            t_ms = int((time.monotonic() - self._t0) * 1000.0)
            try:
                sample = await self.transport.sample_health(
                    self.serial, t_ms=t_ms, process_name=self.process_name
                )
                self.samples.append(sample)
                if self.on_sample is not None:
                    await self.on_sample(sample)
            except Exception:
                pass
            try:
                await asyncio.wait_for(self._stop.wait(), timeout=self.interval_s)
            except TimeoutError:
                continue

    async def stop(self) -> list[HealthSample]:
        self._stop.set()
        if self._task is not None:
            try:
                await asyncio.wait_for(self._task, timeout=3.0)
            except TimeoutError:
                self._task.cancel()
        return list(self.samples)
