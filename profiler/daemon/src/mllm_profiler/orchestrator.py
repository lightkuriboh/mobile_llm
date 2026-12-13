"""Parallel Multi-Phone Experiment Orchestrator, Matrix Resolver, and Thermal Governor."""

from __future__ import annotations

import asyncio
import copy
import logging
import time
from collections.abc import Awaitable, Callable
from pathlib import Path
from typing import Any

import yaml

from .db import ProfilerStore
from .harness import AppHarnessAdapter, HarnessAdapter, NativeCliHarnessAdapter
from .models import (
    DatasetRecord,
    DeviceSnapshot,
    ExperimentManifest,
    ExperimentRecord,
    HealthSample,
    ItemExecution,
    PreflightIssue,
    PreflightResult,
    RunConfig,
    RunRecord,
    utc_now_iso,
)
from .stats import detect_drift_warnings, summarize_run_items
from .sync import ArtifactSyncManager, load_jsonl_dataset
from .telemetry import HealthCollector, PerfettoManager
from .transport import AdbTransport, DeviceTransport, MockTransport
from .validators import run_p0_validators

logger = logging.getLogger(__name__)
EventCallback = Callable[[dict[str, Any]], Awaitable[None]]

_THERMAL_ORDER = {
    "NONE": 0,
    "LIGHT": 1,
    "MODERATE": 2,
    "SEVERE": 3,
    "CRITICAL": 4,
    "EMERGENCY": 5,
    "SHUTDOWN": 6,
}


def resolve_run_config(
    configs: dict[str, dict[str, Any]],
    name: str,
    overrides: dict[str, Any] | None = None,
    _seen: set[str] | None = None,
) -> RunConfig:
    """Resolve `extends` inheritance chain + per-cell `overrides` into a typed RunConfig."""
    seen = set(_seen or set())
    if name in seen:
        raise ValueError(f"Circular config inheritance detected at '{name}'")
    seen.add(name)
    if name not in configs:
        raise ValueError(f"Unknown run config '{name}'")
    raw = copy.deepcopy(configs[name])
    parent_name = raw.pop("extends", None)
    merged: dict[str, Any] = {}
    if parent_name:
        parent_cfg = resolve_run_config(configs, parent_name, _seen=seen)
        merged = parent_cfg.model_dump()
    _deep_merge(merged, raw)
    if overrides:
        _deep_merge(merged, overrides)
    merged["name"] = name
    return RunConfig.model_validate(merged)


def _deep_merge(dst: dict[str, Any], src: dict[str, Any]) -> None:
    for k, v in src.items():
        if isinstance(v, dict) and isinstance(dst.get(k), dict):
            _deep_merge(dst[k], v)
        else:
            dst[k] = copy.deepcopy(v)


def _merge_health_samples(
    app_samples: list[HealthSample], host_samples: list[HealthSample]
) -> list[HealthSample]:
    """Combine Mode A app health samples with host ADB PSS/Vulkan/power telemetry."""
    if not app_samples:
        return host_samples
    if not host_samples:
        return app_samples
    merged: list[HealthSample] = []
    for sample in app_samples:
        nearest = min(host_samples, key=lambda h: abs(h.t_ms - sample.t_ms))
        if abs(nearest.t_ms - sample.t_ms) <= 1000:
            merged.append(
                sample.model_copy(
                    update={
                        "app_pss_mb": sample.app_pss_mb if sample.app_pss_mb is not None else nearest.app_pss_mb,
                        "vulkan_mem_mb": sample.vulkan_mem_mb if sample.vulkan_mem_mb is not None else nearest.vulkan_mem_mb,
                        "gpu_mhz": sample.gpu_mhz if sample.gpu_mhz is not None else nearest.gpu_mhz,
                        "power_w": sample.power_w if sample.power_w is not None else nearest.power_w,
                        "battery_ma": sample.battery_ma if sample.battery_ma is not None else nearest.battery_ma,
                        "battery_mv": sample.battery_mv if sample.battery_mv is not None else nearest.battery_mv,
                        "gpu_percent": sample.gpu_percent if sample.gpu_percent is not None else nearest.gpu_percent,
                        "tpu_percent": sample.tpu_percent if sample.tpu_percent is not None else nearest.tpu_percent,
                    }
                )
            )
        else:
            merged.append(sample)
    return merged


class DeviceManager:
    """Unifies real Android ADB fleet and optional Mock Lab Fleet behind one lookup."""

    def __init__(self, store: ProfilerStore, enable_mock: bool = False) -> None:
        self.store = store
        self.adb = AdbTransport()
        self.mock = MockTransport(enabled=enable_mock)
        self._live_states: dict[str, str] = {}

    def set_device_state(self, serial: str, state: str) -> None:
        self._live_states[serial] = state

    def transport_for(self, serial: str) -> DeviceTransport:
        if serial.startswith("mock-"):
            return self.mock
        return self.adb

    async def list_devices(self) -> list[DeviceSnapshot]:
        devices: list[DeviceSnapshot] = []
        for transport in (self.adb, self.mock):
            serials = await transport.discover_serials()
            for serial, _kind in serials:
                try:
                    snap = await transport.probe_device(serial)
                except Exception:
                    logger.warning("Failed probing device %s", serial, exc_info=True)
                    continue
                alias, tags = self.store.get_device_alias(serial)
                if alias:
                    snap.alias = alias
                if tags:
                    snap.tags = tags
                if serial in self._live_states:
                    snap.state = self._live_states[serial]  # type: ignore[assignment]
                devices.append(snap)
        return devices

    async def resolve_device(self, selector: str) -> tuple[DeviceSnapshot, DeviceTransport] | None:
        devices = await self.list_devices()
        for d in devices:
            if d.serial == selector or d.alias == selector or selector in d.tags:
                return d, self.transport_for(d.serial)
        return None


class ExperimentOrchestrator:
    """Runs Phone × Run-Config matrices concurrently across phones with thermal & OOM controls."""

    def __init__(
        self,
        store: ProfilerStore,
        devices: DeviceManager,
        on_event: EventCallback | None = None,
    ) -> None:
        self.store = store
        self.devices = devices
        self.on_event = on_event
        self.sync = ArtifactSyncManager(max_concurrent_pushes=2)
        self.perfetto = PerfettoManager(store.traces_dir)
        self.harnesses: dict[str, HarnessAdapter] = {
            "app": AppHarnessAdapter(),
            "native_cli": NativeCliHarnessAdapter(),
        }
        self._tasks: dict[str, asyncio.Task[None]] = {}
        self._paused: dict[str, asyncio.Event] = {}  # set = running, clear = paused
        self._cancelled: set[str] = set()
        self._cancelled_devices: set[tuple[str, str]] = set()
        self._device_cancel_events: dict[tuple[str, str], asyncio.Event] = {}
        self._device_locks: dict[str, asyncio.Lock] = {}
        self._active_run_ids: set[str] = set()

    def is_run_active(self, run_id: str) -> bool:
        return run_id in self._active_run_ids

    def _device_lock(self, serial: str) -> asyncio.Lock:
        lock = self._device_locks.get(serial)
        if lock is None:
            lock = asyncio.Lock()
            self._device_locks[serial] = lock
        return lock

    def _is_cancelled(self, exp_id: str, serial: str) -> bool:
        return exp_id in self._cancelled or (exp_id, serial) in self._cancelled_devices

    async def _wait_if_paused(self, exp_id: str, serial: str) -> bool:
        """Wait while paused unless experiment or this device is cancelled. Returns True if cancelled."""
        pause_evt = self._paused.get(exp_id)
        if pause_evt is None or pause_evt.is_set():
            return self._is_cancelled(exp_id, serial)
        cancel_evt = self._device_cancel_events.setdefault((exp_id, serial), asyncio.Event())
        if self._is_cancelled(exp_id, serial):
            return True
        wait_resume = asyncio.create_task(pause_evt.wait())
        wait_cancel = asyncio.create_task(cancel_evt.wait())
        try:
            _, pending = await asyncio.wait(
                {wait_resume, wait_cancel}, return_when=asyncio.FIRST_COMPLETED
            )
            for p in pending:
                p.cancel()
            await asyncio.gather(*pending, return_exceptions=True)
        except BaseException:
            wait_resume.cancel()
            wait_cancel.cancel()
            raise
        return self._is_cancelled(exp_id, serial)

    async def shutdown(self) -> None:
        """Gracefully cancel and await all in-flight experiment tasks."""
        for exp_id in list(self._tasks):
            self._cancelled.add(exp_id)
            if exp_id in self._paused:
                self._paused[exp_id].set()
        tasks = list(self._tasks.values())
        for t in tasks:
            t.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

    async def _emit(self, event_type: str, payload: dict[str, Any]) -> None:
        if self.on_event is not None:
            try:
                await self.on_event({"type": event_type, "timestamp": utc_now_iso(), **payload})
            except Exception:
                logger.warning("Event emission failed for %s", event_type, exc_info=True)

    def parse_manifest(
        self, manifest_input: str | dict[str, Any] | ExperimentManifest
    ) -> tuple[ExperimentManifest, str]:
        if isinstance(manifest_input, ExperimentManifest):
            return manifest_input, yaml.safe_dump(manifest_input.model_dump(), sort_keys=False)
        if isinstance(manifest_input, str):
            raw = yaml.safe_load(manifest_input)
            return ExperimentManifest.model_validate(raw), manifest_input
        return (
            ExperimentManifest.model_validate(manifest_input),
            yaml.safe_dump(manifest_input, sort_keys=False),
        )

    def _resolve_dataset(
        self, ds_key: str, manifest: ExperimentManifest, base_dir: Path | None = None
    ) -> DatasetRecord:
        existing = self.store.get_dataset(ds_key)
        ref = manifest.datasets.get(ds_key)
        if ref and ref.path:
            p = Path(ref.path)
            if not p.is_absolute() and base_dir is not None:
                p = (base_dir / p).resolve()
            else:
                p = p.expanduser().resolve()
            if p.is_file():
                if p.suffix.lower() not in (".jsonl", ".json", ".ndjson"):
                    raise ValueError(f"Dataset path must be a .jsonl/.json file: {ref.path}")
                ds = load_jsonl_dataset(p, dataset_id=ds_key)
                ds.validators = list(ref.validators)
                return ds
        if existing:
            if ref and ref.validators:
                existing = existing.model_copy(update={"validators": list(ref.validators)})
            return existing
        raise ValueError(f"Dataset '{ds_key}' not found in registry or filesystem.")

    async def preflight(
        self, manifest: ExperimentManifest, base_dir: Path | None = None
    ) -> PreflightResult:
        """Validate every (Phone × Model × Config × Dataset) cell before starting."""
        issues: list[PreflightIssue] = []
        total_cells = 0
        for block in manifest.matrix:
            resolved = await self.devices.resolve_device(block.device)
            if resolved is None:
                issues.append(
                    PreflightIssue(
                        severity="error",
                        device=block.device,
                        cell_label=block.device,
                        code="DEVICE_OFFLINE",
                        message=f"Device '{block.device}' is not attached or enabled.",
                    )
                )
                total_cells += len(block.runs)
                continue

            dev, _ = resolved
            hygiene = manifest.experiment.hygiene
            if dev.battery_level_pct is not None and dev.battery_level_pct < hygiene.min_battery_pct:
                issues.append(
                    PreflightIssue(
                        severity="warning",
                        device=dev.serial,
                        cell_label=dev.alias or dev.serial,
                        code="LOW_BATTERY",
                        message=f"Battery is {dev.battery_level_pct}% (< {hygiene.min_battery_pct}% threshold).",
                    )
                )

            for run_spec in block.runs:
                total_cells += 1
                cell_label = f"{dev.alias or dev.serial} · {run_spec.model} · {run_spec.config}"
                model = self.store.get_model(run_spec.model)
                if model is None:
                    issues.append(
                        PreflightIssue(
                            severity="error",
                            device=dev.serial,
                            cell_label=cell_label,
                            code="MODEL_NOT_FOUND",
                            message=f"Model '{run_spec.model}' is not registered.",
                        )
                    )
                    continue
                try:
                    cfg = resolve_run_config(
                        manifest.configs, run_spec.config, run_spec.overrides
                    )
                except Exception as exc:
                    issues.append(
                        PreflightIssue(
                            severity="error",
                            device=dev.serial,
                            cell_label=cell_label,
                            code="INVALID_CONFIG",
                            message=str(exc),
                        )
                    )
                    continue
                try:
                    self._resolve_dataset(run_spec.dataset, manifest, base_dir=base_dir)
                except Exception as exc:
                    issues.append(
                        PreflightIssue(
                            severity="error",
                            device=dev.serial,
                            cell_label=cell_label,
                            code="DATASET_NOT_FOUND",
                            message=str(exc),
                        )
                    )

                if cfg.engine != model.engine:
                    issues.append(
                        PreflightIssue(
                            severity="warning",
                            device=dev.serial,
                            cell_label=cell_label,
                            code="ENGINE_MISMATCH",
                            message=(
                                f"Config requests engine '{cfg.engine}' but model '{model.label}' "
                                f"uses '{model.engine}'."
                            ),
                        )
                    )

                # RAM footprint estimation (weights + projector + KV cache)
                total_bytes = model.bytes + model.projector_bytes
                est_ram_mb = (total_bytes / (1024 * 1024)) * 1.28 + (cfg.context_window * 0.16)
                if dev.total_ram_mb > 0 and est_ram_mb > dev.total_ram_mb * 0.85:
                    issues.append(
                        PreflightIssue(
                            severity="warning",
                            device=dev.serial,
                            cell_label=cell_label,
                            code="OOM_RISK",
                            message=(
                                f"Estimated footprint ({est_ram_mb:.0f} MB) exceeds 85% of "
                                f"{dev.total_ram_mb:.0f} MB device RAM; high risk of LMKD OOM kill."
                            ),
                        )
                    )
                if dev.cpu_cores > 0 and cfg.threads > dev.cpu_cores:
                    issues.append(
                        PreflightIssue(
                            severity="warning",
                            device=dev.serial,
                            cell_label=cell_label,
                            code="THREAD_OVERSUBSCRIPTION",
                            message=(
                                f"Requested {cfg.threads} threads exceeds device core count "
                                f"({dev.cpu_cores}); may trigger ggml spin-barrier stalls."
                            ),
                        )
                    )
                if cfg.backend == "npu" and not model.supports_npu:
                    issues.append(
                        PreflightIssue(
                            severity="warning",
                            device=dev.serial,
                            cell_label=cell_label,
                            code="BACKEND_UNSUPPORTED",
                            message=f"Model '{model.label}' does not declare NPU support; may fall back.",
                        )
                    )
                if cfg.speculative_mode in ("mtp", "on") and not model.supports_mtp:
                    issues.append(
                        PreflightIssue(
                            severity="warning",
                            device=dev.serial,
                            cell_label=cell_label,
                            code="MTP_UNSUPPORTED",
                            message=f"Model '{model.label}' does not have bundled MTP drafter.",
                        )
                    )

        has_errors = any(i.severity == "error" for i in issues)
        return PreflightResult(valid=not has_errors, total_cells=total_cells, issues=issues)

    async def start_experiment(
        self,
        manifest_input: str | dict[str, Any] | ExperimentManifest,
        base_dir: Path | None = None,
        wait: bool = False,
    ) -> ExperimentRecord:
        manifest, raw_yaml = self.parse_manifest(manifest_input)
        exp = ExperimentRecord(
            name=manifest.experiment.name,
            description=manifest.experiment.description,
            status="running",
            matrix_yaml=raw_yaml,
        )
        self.store.save_experiment(exp)
        pause_evt = asyncio.Event()
        pause_evt.set()
        self._paused[exp.id] = pause_evt

        task = asyncio.create_task(self._run_experiment_task(exp, manifest, base_dir))
        self._tasks[exp.id] = task
        if wait:
            await task
            return self.store.get_experiment(exp.id) or exp
        return exp

    async def control(self, exp_id: str, action: str, device_serial: str | None = None) -> bool:
        if action == "pause" and exp_id in self._paused:
            self._paused[exp_id].clear()
            exp = self.store.get_experiment(exp_id)
            if exp:
                exp.status = "paused"
                self.store.save_experiment(exp)
            await self._emit("experiment_paused", {"experiment_id": exp_id})
            return True
        if action == "resume" and exp_id in self._paused:
            self._paused[exp_id].set()
            exp = self.store.get_experiment(exp_id)
            if exp:
                exp.status = "running"
                self.store.save_experiment(exp)
            await self._emit("experiment_resumed", {"experiment_id": exp_id})
            return True
        if action == "cancel":
            if device_serial:
                self._cancelled_devices.add((exp_id, device_serial))
                evt = self._device_cancel_events.setdefault((exp_id, device_serial), asyncio.Event())
                evt.set()
            else:
                self._cancelled.add(exp_id)
                if exp_id in self._paused:
                    self._paused[exp_id].set()
                for key, evt in list(self._device_cancel_events.items()):
                    if key[0] == exp_id:
                        evt.set()
            await self._emit(
                "experiment_cancel_requested",
                {"experiment_id": exp_id, "device_serial": device_serial},
            )
            return True
        return False

    async def _run_experiment_task(
        self, exp: ExperimentRecord, manifest: ExperimentManifest, base_dir: Path | None
    ) -> None:
        await self._emit(
            "experiment_started",
            {"experiment_id": exp.id, "name": exp.name, "devices": len(manifest.matrix)},
        )
        # Spawn one isolated serial worker per attached device (parallel across devices!)
        workers = [
            asyncio.create_task(self._run_device_queue(exp, manifest, block, base_dir))
            for block in manifest.matrix
        ]
        results = await asyncio.gather(*workers, return_exceptions=True)

        run_ids: list[str] = []
        any_failed = False
        for res in results:
            if isinstance(res, BaseException):
                any_failed = True
                if not isinstance(res, asyncio.CancelledError):
                    logger.error(
                        "Device queue failed in experiment %s", exp.id, exc_info=res
                    )
            else:
                dev_runs, dev_failed = res
                run_ids.extend(dev_runs)
                if dev_failed:
                    any_failed = True

        exp.run_ids = run_ids
        exp.finished_at = utc_now_iso()
        if exp.id in self._cancelled:
            exp.status = "cancelled"
        else:
            runs = [self.store.get_run(rid, include_items=False) for rid in run_ids]
            statuses = {r.status for r in runs if r}
            if not statuses:
                exp.status = "failed"
            elif statuses == {"complete"} and not any_failed:
                exp.status = "complete"
            elif "complete" in statuses or "partial" in statuses:
                exp.status = "partial"
            else:
                exp.status = "failed"
        self.store.save_experiment(exp)
        await self._emit(
            "experiment_completed",
            {"experiment_id": exp.id, "status": exp.status, "run_ids": run_ids},
        )
        self._tasks.pop(exp.id, None)
        self._paused.pop(exp.id, None)
        self._cancelled.discard(exp.id)
        for key in [k for k in self._device_cancel_events if k[0] == exp.id]:
            self._device_cancel_events.pop(key, None)

    async def _run_device_queue(
        self,
        exp: ExperimentRecord,
        manifest: ExperimentManifest,
        block: Any,
        base_dir: Path | None,
    ) -> tuple[list[str], bool]:
        resolved = await self.devices.resolve_device(block.device)
        if resolved is None:
            logger.warning("Device '%s' not found for experiment %s", block.device, exp.id)
            await self._emit(
                "device_error",
                {"experiment_id": exp.id, "device": block.device, "message": "Device not found"},
            )
            return [], True

        dev, transport = resolved
        serial = dev.serial
        created_runs: list[str] = []
        any_cell_failed = False
        baseline_outputs: dict[tuple[str, str, int], str] = {}

        async with self._device_lock(serial):
            prior_hygiene = await transport.apply_hygiene(serial, manifest.experiment.hygiene)
            try:
                for cell_idx, run_spec in enumerate(block.runs):
                    if await self._wait_if_paused(exp.id, serial):
                        break

                    # Thermal cooldown between cells on the same device
                    if cell_idx > 0 and manifest.experiment.thermal_policy.cooldown_between_runs:
                        await self._wait_thermal_cooldown(
                            exp.id, transport, serial, manifest.experiment.thermal_policy
                        )
                        if self._is_cancelled(exp.id, serial):
                            break

                    model = self.store.get_model(run_spec.model)
                    if model is None:
                        logger.warning(
                            "Skipping unknown model '%s' on %s", run_spec.model, serial
                        )
                        any_cell_failed = True
                        continue
                    cfg = resolve_run_config(manifest.configs, run_spec.config, run_spec.overrides)
                    dataset = self._resolve_dataset(run_spec.dataset, manifest, base_dir=base_dir)

                    dev_snap = await transport.probe_device(serial)
                    alias, tags = self.store.get_device_alias(serial)
                    if alias:
                        dev_snap.alias = alias
                    if tags:
                        dev_snap.tags = tags
                    pkg = str(cfg.harness.flags.get("package_id", "dev.localchat.mobile_llm_app"))
                    sw_snap = await transport.probe_software(
                        serial, harness_mode=cfg.harness.mode, package_id=pkg
                    )

                    cell_label = f"{dev_snap.alias or serial} · {model.label} · {cfg.name} ({cfg.harness.mode})"
                    run = RunRecord(
                        experiment_id=exp.id,
                        cell_label=cell_label,
                        status="syncing",
                        device_snapshot=dev_snap,
                        software_snapshot=sw_snap,
                        model_artifact=model,
                        dataset_id=dataset.id,
                        dataset_name=dataset.name,
                        dataset_sha256=dataset.sha256,
                        config=cfg,
                    )
                    self.store.save_run(run)
                    created_runs.append(run.id)
                    self._active_run_ids.add(run.id)

                    try:
                        # Step A: Content-addressed asset sync
                        self.devices.set_device_state(serial, "syncing")
                        total_turns_per_iter = sum(
                            len(it.normalized_turns()) for it in dataset.items
                        )
                        await self._emit(
                            "run_started",
                            {
                                "experiment_id": exp.id,
                                "run_id": run.id,
                                "device": serial,
                                "cell_label": cell_label,
                                "total_items": total_turns_per_iter
                                * (cfg.execution.warmups + cfg.execution.repeats),
                            },
                        )
                        await self.sync.sync_model_if_local(transport, serial, model)

                        # Step B: Prepare chosen harness (Mode A `app` or Mode B `native_cli`)
                        harness = self.harnesses[cfg.harness.mode]
                        run.status = "running"
                        self.store.save_run(run)
                        self.devices.set_device_state(serial, "running")

                        try:
                            await harness.prepare(transport, serial, model, cfg)
                        except Exception as exc:
                            logger.error(
                                "Harness prepare failed on %s for %s: %s",
                                serial,
                                run.id,
                                exc,
                                exc_info=True,
                            )
                            any_cell_failed = True
                            run.status = "failed"
                            run.drift_warnings = [f"Harness startup failed: {exc}"]
                            run.finished_at = utc_now_iso()
                            self.store.save_run(run)
                            await self._emit(
                                "run_completed",
                                {"experiment_id": exp.id, "run_id": run.id, "status": run.status},
                            )
                            continue

                        seq = 0
                        measured_seq = 0
                        items_collected: list[ItemExecution] = []
                        total_iters = cfg.execution.warmups + cfg.execution.repeats
                        aborted_oom = False
                        native_runner = str(cfg.harness.flags.get("runner", "llama-cli"))

                        try:
                            for iter_idx in range(total_iters):
                                if self._is_cancelled(exp.id, serial):
                                    break
                                is_warmup = iter_idx < cfg.execution.warmups
                                measured_iter = iter_idx - cfg.execution.warmups + 1
                                if is_warmup:
                                    self.devices.set_device_state(serial, "warming_up")
                                else:
                                    self.devices.set_device_state(serial, "running")

                                for ds_item in dataset.items:
                                    if await self._wait_if_paused(exp.id, serial):
                                        break

                                    history: list[dict[str, Any]] = []
                                    turns = ds_item.normalized_turns()
                                    for turn_idx, turn in enumerate(turns):
                                        if self._is_cancelled(exp.id, serial):
                                            break
                                        cold = (
                                            (seq == 0 and cfg.execution.reset_mode != "keep_resident")
                                            or (seq == 0 and iter_idx == 0 and turn_idx == 0)
                                            or (
                                                cfg.execution.reset_mode == "cold_model_reload"
                                                and turn_idx == 0
                                            )
                                        )
                                        capture_idx = measured_seq
                                        capture_trace = self.perfetto.should_capture(
                                            cfg.perfetto, capture_idx, is_warmup
                                        )
                                        trace_handle: dict[str, Any] | None = None
                                        collector: HealthCollector | None = None
                                        trace_rec = None
                                        out = None
                                        try:
                                            if capture_trace:
                                                trace_handle = await self.perfetto.start_capture(
                                                    transport,
                                                    serial,
                                                    cfg.perfetto,
                                                    pkg,
                                                    duration_ms=(cfg.execution.timeout_sec + 30) * 1000,
                                                )

                                            if not isinstance(transport, MockTransport):
                                                collector = HealthCollector(
                                                    transport,
                                                    serial,
                                                    interval_ms=cfg.sample_interval_ms,
                                                    process_name=pkg
                                                    if cfg.harness.mode == "app"
                                                    else native_runner,
                                                )
                                                await collector.start()

                                            eff_cfg = (
                                                cfg.model_copy(
                                                    update={"json_mode": ds_item.json_mode}
                                                )
                                                if ds_item.json_mode is not None
                                                else cfg
                                            )
                                            out = await harness.execute_turn(
                                                transport=transport,
                                                serial=serial,
                                                device=dev_snap,
                                                model=model,
                                                config=eff_cfg,
                                                turn=turn,
                                                history=history,
                                                system_prompt=ds_item.system_prompt
                                                or cfg.system_prompt,
                                                turn_index=turn_idx,
                                                iteration=measured_iter if not is_warmup else 0,
                                                cold_load=cold,
                                            )
                                        finally:
                                            host_samples = (
                                                await collector.stop() if collector else []
                                            )
                                            if trace_handle is not None:
                                                if out is not None:
                                                    retain = self.perfetto.should_retain(
                                                        cfg.perfetto,
                                                        capture_idx,
                                                        out.metrics.ttft_ms,
                                                        out.metrics.itl_p99_ms,
                                                        out.status,
                                                    )
                                                    trace_rec = await self.perfetto.stop_and_save(
                                                        transport=transport,
                                                        serial=serial,
                                                        handle=trace_handle,
                                                        retain=retain,
                                                        phase_markers=out.phase_markers,
                                                        duration_ms=out.metrics.elapsed_ms,
                                                        power_rails=dev_snap.power_rails,
                                                        extracted_hint=out.extracted_perfetto_hint,
                                                    )
                                                else:
                                                    await self.perfetto.stop_and_save(
                                                        transport=transport,
                                                        serial=serial,
                                                        handle=trace_handle,
                                                        retain=False,
                                                        phase_markers=[],
                                                        duration_ms=0.0,
                                                    )

                                        assert out is not None
                                        merged_samples = _merge_health_samples(
                                            out.health_samples, host_samples
                                        )
                                        # Backfill missing peak/power metrics from merged samples
                                        if merged_samples:
                                            rss_vals = [
                                                s.app_rss_mb for s in merged_samples if s.app_rss_mb > 0
                                            ]
                                            pss_vals = [
                                                s.app_pss_mb
                                                for s in merged_samples
                                                if s.app_pss_mb is not None and s.app_pss_mb > 0
                                            ]
                                            temp_vals = [
                                                s.battery_temp_c
                                                for s in merged_samples
                                                if s.battery_temp_c is not None
                                            ]
                                            power_vals = [
                                                s.power_w
                                                for s in merged_samples
                                                if s.power_w is not None and s.power_w > 0
                                            ]
                                            if out.metrics.peak_rss_mb is None and rss_vals:
                                                out.metrics.peak_rss_mb = round(max(rss_vals), 1)
                                            if out.metrics.peak_pss_mb is None and pss_vals:
                                                out.metrics.peak_pss_mb = round(max(pss_vals), 1)
                                            if out.metrics.peak_temp_c is None and temp_vals:
                                                out.metrics.peak_temp_c = max(temp_vals)
                                            if out.metrics.thermal_status is None:
                                                out.metrics.thermal_status = next(
                                                    (
                                                        s.thermal_status
                                                        for s in reversed(merged_samples)
                                                        if s.thermal_status
                                                    ),
                                                    None,
                                                )
                                            if out.metrics.avg_power_w is None and power_vals:
                                                avg_p = round(sum(power_vals) / len(power_vals), 2)
                                                out.metrics.avg_power_w = avg_p
                                                if (
                                                    out.metrics.energy_mj_per_tok is None
                                                    and out.metrics.output_tokens
                                                    and out.metrics.output_tokens > 0
                                                ):
                                                    dur_s = (
                                                        out.metrics.decode_ms
                                                        or out.metrics.elapsed_ms
                                                    ) / 1000.0
                                                    if dur_s > 0:
                                                        out.metrics.energy_mj_per_tok = round(
                                                            (avg_p * dur_s * 1000.0)
                                                            / out.metrics.output_tokens,
                                                            2,
                                                        )

                                        # Run P0 deterministic validators
                                        ref_key = (dataset.id, ds_item.id, turn_idx)
                                        ref_text = baseline_outputs.get(ref_key)
                                        evals = (
                                            run_p0_validators(
                                                ds_item,
                                                out.output_text,
                                                dataset_validators=dataset.validators,
                                                reference_output=ref_text,
                                                json_mode_enabled=eff_cfg.json_mode,
                                            )
                                            if out.status == "complete"
                                            else []
                                        )
                                        if (
                                            out.status == "complete"
                                            and not is_warmup
                                            and ref_key not in baseline_outputs
                                        ):
                                            baseline_outputs[ref_key] = out.output_text

                                        item_rec = ItemExecution(
                                            run_id=run.id,
                                            dataset_item_id=ds_item.id,
                                            turn_index=turn_idx,
                                            iteration=measured_iter if not is_warmup else 0,
                                            is_warmup=is_warmup,
                                            status=out.status,  # type: ignore[arg-type]
                                            prompt_preview=turn.prompt[:160],
                                            output_text=out.output_text,
                                            error_message=out.error_message,
                                            logcat_tail=out.logcat_tail,
                                            metrics=out.metrics,
                                            token_timestamps_ms=out.token_timestamps_ms,
                                            health_samples=merged_samples,
                                            evaluations=evals,
                                            trace=trace_rec,
                                        )
                                        self.store.append_item(run.id, seq, item_rec)
                                        items_collected.append(item_rec)
                                        seq += 1
                                        if not is_warmup:
                                            measured_seq += 1

                                        await self._emit(
                                            "item_completed",
                                            {
                                                "experiment_id": exp.id,
                                                "run_id": run.id,
                                                "device": serial,
                                                "seq": seq,
                                                "status": item_rec.status,
                                                "tps": item_rec.metrics.tokens_per_second,
                                                "ttft_ms": item_rec.metrics.ttft_ms,
                                                "peak_rss_mb": item_rec.metrics.peak_rss_mb,
                                                "peak_temp_c": item_rec.metrics.peak_temp_c,
                                                "has_trace": trace_rec is not None,
                                            },
                                        )

                                        if out.status == "complete":
                                            history.append(
                                                {
                                                    "question": turn.prompt,
                                                    "answer": out.output_text,
                                                    "images": list(turn.images),
                                                    "audio": list(turn.audio),
                                                }
                                            )
                                        elif out.status == "oom_killed":
                                            aborted_oom = True
                                            break

                                    if aborted_oom or self._is_cancelled(exp.id, serial):
                                        break
                                    if cfg.execution.reset_mode in (
                                        "cold_model_reload",
                                        "restart_process",
                                    ):
                                        await harness.reset_session(
                                            transport, serial, cfg, unload_model=True
                                        )
                                if aborted_oom or self._is_cancelled(exp.id, serial):
                                    break
                        finally:
                            try:
                                await harness.teardown(transport, serial, cfg)
                            except Exception:
                                logger.warning(
                                    "Harness teardown failed on %s", serial, exc_info=True
                                )

                        # Summarize & finalize run
                        actual_backend = next(
                            (it.metrics.backend for it in items_collected if it.metrics.backend),
                            cfg.backend,
                        )
                        run.actual_backend = actual_backend
                        run.summary_stats = summarize_run_items(items_collected)
                        run.drift_warnings = detect_drift_warnings(
                            cfg, dev_snap, items_collected, actual_backend
                        )
                        all_evals = [
                            e
                            for it in items_collected
                            if not it.is_warmup
                            for e in it.evaluations
                            if e.passed is not None
                        ]
                        if all_evals:
                            passed = sum(1 for e in all_evals if e.passed)
                            run.validation_pass_rate_pct = round(
                                (passed / len(all_evals)) * 100.0, 1
                            )

                        measured_items = [it for it in items_collected if not it.is_warmup]
                        check_items = measured_items or items_collected
                        if self._is_cancelled(exp.id, serial):
                            run.status = "cancelled"
                        elif aborted_oom:
                            run.status = "oom_killed"
                        elif any(it.status == "complete" for it in check_items):
                            failed = any(it.status != "complete" for it in check_items)
                            run.status = "partial" if failed else "complete"
                        else:
                            run.status = "failed"
                        run.finished_at = utc_now_iso()
                        self.store.save_run(run)
                        await self._emit(
                            "run_completed",
                            {
                                "experiment_id": exp.id,
                                "run_id": run.id,
                                "device": serial,
                                "status": run.status,
                                "tps_mean": run.summary_stats["tokens_per_second"].mean
                                if "tokens_per_second" in run.summary_stats
                                else None,
                            },
                        )
                    finally:
                        self._active_run_ids.discard(run.id)
            finally:
                self.devices.set_device_state(serial, "idle")
                try:
                    await transport.restore_hygiene(serial, prior_hygiene)
                except Exception:
                    logger.warning("Failed restoring hygiene on %s", serial, exc_info=True)
                self._cancelled_devices.discard((exp.id, serial))
        return created_runs, any_cell_failed

    async def _wait_thermal_cooldown(
        self, exp_id: str, transport: DeviceTransport, serial: str, policy: Any
    ) -> None:
        self.devices.set_device_state(serial, "cooling_down")
        is_mock = isinstance(transport, MockTransport)
        start_t = time.monotonic()
        sim_elapsed = 0.0
        req_status = (policy.require_thermal_status or "").upper()
        req_level = _THERMAL_ORDER.get(req_status)

        while True:
            elapsed = sim_elapsed if is_mock else (time.monotonic() - start_t)
            if elapsed >= policy.max_cooldown_sec or self._is_cancelled(exp_id, serial):
                break
            temp, status = await transport.probe_thermals(serial)
            temp_ok = temp is None or temp <= policy.target_battery_temp_c
            cur_level = _THERMAL_ORDER.get(status.upper())
            if not req_status or status.upper() in ("UNKNOWN", "UNSUPPORTED"):
                thermal_ok = True
            elif req_level is not None and cur_level is not None:
                thermal_ok = cur_level <= req_level
            else:
                thermal_ok = status.upper() == req_status
            if temp_ok and thermal_ok:
                break
            await self._emit(
                "cooldown_tick",
                {
                    "experiment_id": exp_id,
                    "device": serial,
                    "battery_temp_c": temp,
                    "target_temp_c": policy.target_battery_temp_c,
                    "thermal_status": status,
                },
            )
            if is_mock:
                transport.cool_device(serial, step_c=1.6)
                await asyncio.sleep(0.05)
                sim_elapsed += 5.0
            else:
                await asyncio.sleep(3.0)
