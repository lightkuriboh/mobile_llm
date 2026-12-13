"""FastAPI REST & WebSocket server powering the Tauri Web-UI and future Flutter Desktop clients."""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import re
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

import yaml
from fastapi import FastAPI, HTTPException, Query, Request, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, PlainTextResponse, Response
from pydantic import BaseModel, Field, ValidationError

from . import __version__
from .db import ProfilerStore
from .models import DatasetItem, DatasetRecord, ModelArtifact, utc_now_iso
from .orchestrator import DeviceManager, ExperimentOrchestrator
from .reports import (
    build_comparison_report,
    export_run_bundle_bytes,
    export_run_csv,
    export_run_markdown,
)
from .stats import compute_rolling_tps
from .sync import compute_file_sha256, inspect_gguf_header, resolve_bundled_dir, seed_defaults
from .validators import PLANNED_P1_EVALUATORS

logger = logging.getLogger(__name__)

_SAFE_DATASET_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")

ALLOWED_UI_ORIGINS = [
    "http://localhost:5173",
    "http://127.0.0.1:5173",
    "http://localhost:1420",
    "http://127.0.0.1:1420",
    "http://localhost:4173",
    "http://127.0.0.1:4173",
    "http://localhost:8765",
    "http://127.0.0.1:8765",
    "tauri://localhost",
    "http://tauri.localhost",
    "https://tauri.localhost",
]
_PERFETTO_ORIGIN = "https://ui.perfetto.dev"


class EventHub:
    def __init__(self) -> None:
        self._clients: set[WebSocket] = set()
        self.recent_events: list[dict[str, Any]] = []
        self._seq: int = 0

    async def connect(self, ws: WebSocket) -> None:
        await ws.accept()
        self._clients.add(ws)

    def disconnect(self, ws: WebSocket) -> None:
        self._clients.discard(ws)

    async def broadcast(self, event: dict[str, Any]) -> None:
        self._seq += 1
        enriched = dict(event)
        enriched.setdefault("timestamp", utc_now_iso())
        enriched["seq"] = self._seq
        self.recent_events.append(enriched)
        if len(self.recent_events) > 250:
            self.recent_events = self.recent_events[-250:]

        clients = list(self._clients)
        if not clients:
            return

        async def _send_one(ws: WebSocket) -> WebSocket | None:
            try:
                await asyncio.wait_for(ws.send_json(enriched), timeout=2.0)
                return None
            except Exception:
                return ws

        results = await asyncio.gather(*(_send_one(ws) for ws in clients))
        for dead_ws in results:
            if dead_ws is not None:
                self._clients.discard(dead_ws)


class AliasRequest(BaseModel):
    alias: str
    tags: list[str] = Field(default_factory=list)


class WirelessRequest(BaseModel):
    host_port: str | None = None
    serial: str | None = None
    port: int = Field(default=5555, ge=1, le=65535)


class MockToggleRequest(BaseModel):
    enabled: bool


class ManifestRequest(BaseModel):
    manifest_yaml: str | None = None
    manifest: dict[str, Any] | None = None
    wait: bool = False


class ControlRequest(BaseModel):
    action: str
    device_serial: str | None = None


class CompareRequest(BaseModel):
    run_ids: list[str]


class DatasetUploadRequest(BaseModel):
    id: str
    name: str
    jsonl_content: str
    validators: list[str] = Field(default_factory=list)


def create_app(
    home_dir: Path | None = None,
    enable_mock: bool = False,
) -> FastAPI:
    store = ProfilerStore(home_dir=home_dir)
    seed_defaults(store)
    hub = EventHub()
    devices = DeviceManager(store, enable_mock=enable_mock)
    orchestrator = ExperimentOrchestrator(store, devices, on_event=hub.broadcast)

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        try:
            yield
        finally:
            logger.info("Shutting down profiler daemon gracefully")
            await orchestrator.shutdown()
            store.close()

    app = FastAPI(
        title="Mobile LLM Profiler Daemon",
        version=__version__,
        description="Local profiling daemon for multi-device Mobile LLM benchmarking & Perfetto tracing.",
        lifespan=lifespan,
    )
    app.add_middleware(
        CORSMiddleware,
        allow_origins=ALLOWED_UI_ORIGINS,
        allow_credentials=False,
        allow_methods=["GET", "POST", "PUT", "DELETE", "OPTIONS"],
        allow_headers=["Content-Type", "Authorization"],
    )
    # Attach internals for tests and CLI reuse
    app.state.store = store
    app.state.devices = devices
    app.state.orchestrator = orchestrator
    app.state.hub = hub

    @app.get("/api/health")
    async def health() -> dict[str, Any]:
        return {
            "status": "ok",
            "version": __version__,
            "home_dir": str(store.home_dir),
            "adb_available": devices.adb.available,
            "trace_processor_available": bool(orchestrator.perfetto.trace_processor),
            "mock_fleet_enabled": devices.mock.enabled,
            "supported_harnesses": ["app", "native_cli"],
            "planned_platforms": [{"platform": "ios", "phase": "Phase 3", "stack": "devicectl + xctrace"}],
            "planned_p1_evaluators": PLANNED_P1_EVALUATORS,
        }

    # --- Devices & Fleet ---

    @app.get("/api/devices")
    async def list_devices() -> list[dict[str, Any]]:
        snaps = await devices.list_devices()
        return [d.model_dump() for d in snaps]

    @app.post("/api/devices/mock")
    async def toggle_mock(req: MockToggleRequest) -> dict[str, Any]:
        devices.mock.enabled = req.enabled
        snaps = await devices.list_devices()
        await hub.broadcast(
            {"type": "fleet_updated", "timestamp": utc_now_iso(), "count": len(snaps)}
        )
        return {"mock_fleet_enabled": devices.mock.enabled, "devices": [d.model_dump() for d in snaps]}

    @app.post("/api/devices/wireless")
    async def wireless_adb(req: WirelessRequest) -> dict[str, Any]:
        try:
            if req.serial:
                ok, msg = await devices.adb.enable_wireless_tcpip(req.serial, port=req.port)
            elif req.host_port:
                ok, msg = await devices.adb.connect_wireless(req.host_port)
            else:
                raise HTTPException(status_code=400, detail="Provide either 'host_port' or 'serial'.")
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"ok": ok, "message": msg}

    @app.put("/api/devices/{serial}/alias")
    async def update_alias(serial: str, req: AliasRequest) -> dict[str, Any]:
        store.set_device_alias(serial, req.alias, req.tags)
        return {"serial": serial, "alias": req.alias, "tags": req.tags}

    @app.get("/api/devices/{serial}/software")
    async def get_software(
        serial: str, harness_mode: str = "app", package_id: str = "dev.localchat.mobile_llm_app"
    ) -> dict[str, Any]:
        transport = devices.transport_for(serial)
        try:
            sw = await transport.probe_software(serial, harness_mode=harness_mode, package_id=package_id)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return sw.model_dump()

    # --- Models & Datasets ---

    @app.get("/api/models")
    async def list_models() -> list[dict[str, Any]]:
        return [m.model_dump() for m in store.list_models()]

    @app.post("/api/models")
    async def register_model(model: ModelArtifact) -> dict[str, Any]:
        if model.local_path:
            p = Path(model.local_path).expanduser().resolve()
            if p.exists() and not p.is_file():
                raise HTTPException(status_code=400, detail="local_path must point to a regular file.")
            if p.is_file():
                if model.bytes == 0:
                    model.bytes = p.stat().st_size
                if not model.sha256:
                    model.sha256 = await asyncio.to_thread(compute_file_sha256, p)
                if p.suffix.lower() == ".gguf":
                    await asyncio.to_thread(inspect_gguf_header, p)
        store.upsert_model(model)
        return model.model_dump()

    @app.get("/api/datasets")
    async def list_datasets() -> list[dict[str, Any]]:
        return [d.model_dump() for d in store.list_datasets()]

    @app.post("/api/datasets")
    async def upload_dataset(req: DatasetUploadRequest) -> dict[str, Any]:
        if not _SAFE_DATASET_ID_RE.match(req.id):
            raise HTTPException(
                status_code=400,
                detail="Invalid dataset id. Use 1-64 characters matching [A-Za-z0-9._-].",
            )
        raw_bytes = req.jsonl_content.encode("utf-8")
        sha = hashlib.sha256(raw_bytes).hexdigest()
        items: list[DatasetItem] = []
        cats: set[str] = set()
        for idx, line in enumerate(req.jsonl_content.splitlines(), start=1):
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError as exc:
                raise HTTPException(status_code=400, detail=f"Invalid JSON on line {idx}: {exc}") from exc
            if not isinstance(obj, dict):
                raise HTTPException(status_code=400, detail=f"Line {idx} must be a JSON object.")
            if "id" not in obj:
                obj["id"] = f"item_{idx}"
            try:
                it = DatasetItem.model_validate(obj)
            except ValidationError as exc:
                raise HTTPException(
                    status_code=400, detail=f"Invalid dataset item on line {idx}: {exc}"
                ) from exc
            items.append(it)
            cats.add(it.category)
        if not items:
            raise HTTPException(status_code=400, detail="Dataset must contain at least one JSONL item.")

        datasets_dir = (store.home_dir / "datasets").resolve()
        datasets_dir.mkdir(parents=True, exist_ok=True)
        ds_file = (datasets_dir / f"{req.id}.jsonl").resolve()
        if not ds_file.is_relative_to(datasets_dir):
            raise HTTPException(status_code=400, detail="Dataset path escapes datasets directory.")
        await asyncio.to_thread(ds_file.write_bytes, raw_bytes)
        record = DatasetRecord(
            id=req.id,
            name=req.name,
            path=str(ds_file),
            sha256=sha,
            item_count=len(items),
            categories=sorted(cats),
            validators=req.validators,
            items=items,
        )
        store.upsert_dataset(record)
        return record.model_dump()

    # --- Experiments & Matrix ---

    @app.get("/api/experiments/sample")
    async def get_sample_manifest() -> dict[str, str]:
        examples_dir = resolve_bundled_dir("examples")
        sample_path = (examples_dir / "sample_experiment.yaml") if examples_dir else None
        text = sample_path.read_text(encoding="utf-8") if sample_path and sample_path.is_file() else ""
        return {"yaml": text}

    @app.post("/api/experiments/validate")
    async def validate_experiment(req: ManifestRequest) -> dict[str, Any]:
        src = req.manifest_yaml if req.manifest_yaml is not None else req.manifest
        if src is None:
            raise HTTPException(status_code=400, detail="Provide manifest_yaml or manifest.")
        try:
            manifest, _ = orchestrator.parse_manifest(src)
        except (ValueError, ValidationError, yaml.YAMLError) as exc:
            raise HTTPException(status_code=422, detail=f"Manifest parse error: {exc}") from exc
        base_dir = resolve_bundled_dir("examples")
        preflight = await orchestrator.preflight(manifest, base_dir=base_dir)
        return preflight.model_dump()

    @app.post("/api/experiments/run")
    async def run_experiment(req: ManifestRequest) -> dict[str, Any]:
        src = req.manifest_yaml if req.manifest_yaml is not None else req.manifest
        if src is None:
            raise HTTPException(status_code=400, detail="Provide manifest_yaml or manifest.")
        base_dir = resolve_bundled_dir("examples")
        try:
            exp = await orchestrator.start_experiment(src, base_dir=base_dir, wait=req.wait)
        except (ValueError, ValidationError, yaml.YAMLError) as exc:
            raise HTTPException(status_code=422, detail=str(exc)) from exc
        return exp.model_dump()

    @app.post("/api/experiments/{exp_id}/control")
    async def control_experiment(exp_id: str, req: ControlRequest) -> dict[str, Any]:
        ok = await orchestrator.control(exp_id, req.action, device_serial=req.device_serial)
        return {"ok": ok, "experiment_id": exp_id, "action": req.action}

    @app.get("/api/experiments")
    async def list_experiments() -> list[dict[str, Any]]:
        return [e.model_dump() for e in store.list_experiments()]

    @app.get("/api/experiments/{exp_id}")
    async def get_experiment(exp_id: str) -> dict[str, Any]:
        exp = store.get_experiment(exp_id)
        if not exp:
            raise HTTPException(status_code=404, detail="Experiment not found.")
        runs = store.list_runs(experiment_id=exp_id, include_items=False)
        return {**exp.model_dump(), "runs": [r.model_dump() for r in runs]}

    # --- Runs, Traces, Comparison & Export ---

    @app.get("/api/runs")
    async def list_runs(experiment_id: str | None = None) -> list[dict[str, Any]]:
        runs = store.list_runs(experiment_id=experiment_id, include_items=False)
        return [r.model_dump() for r in runs]

    @app.get("/api/runs/{run_id}")
    async def get_run(run_id: str) -> dict[str, Any]:
        run = await asyncio.to_thread(store.get_run, run_id, True)
        if not run:
            raise HTTPException(status_code=404, detail="Run not found.")
        payload = run.model_dump()
        # Enrich each item with rolling instantaneous tok/s points for synchronized chart rendering
        for idx, it in enumerate(run.items):
            payload["items"][idx]["rolling_tps"] = compute_rolling_tps(it.token_timestamps_ms)
        return payload

    @app.delete("/api/runs/{run_id}")
    async def delete_run(run_id: str) -> dict[str, Any]:
        if orchestrator.is_run_active(run_id):
            raise HTTPException(
                status_code=409,
                detail="Cannot delete an active run while an experiment is writing to it.",
            )
        ok = store.delete_run(run_id)
        if not ok:
            raise HTTPException(status_code=404, detail="Run not found.")
        return {"deleted": True, "run_id": run_id}

    @app.get("/api/runs/{run_id}/export")
    async def export_run(
        run_id: str,
        format: str = Query("markdown", pattern="^(markdown|json|jsonl|csv|bundle)$"),
    ) -> Response:
        run = await asyncio.to_thread(store.get_run, run_id, True)
        if not run:
            raise HTTPException(status_code=404, detail="Run not found.")
        if format == "markdown":
            return PlainTextResponse(
                export_run_markdown(run),
                media_type="text/markdown; charset=utf-8",
                headers={"Content-Disposition": f'attachment; filename="{run_id}.md"'},
            )
        if format == "csv":
            return PlainTextResponse(
                export_run_csv(run),
                media_type="text/csv; charset=utf-8",
                headers={"Content-Disposition": f'attachment; filename="{run_id}.csv"'},
            )
        if format == "jsonl":
            lines = "\n".join(it.model_dump_json() for it in run.items) + "\n"
            return PlainTextResponse(
                lines,
                media_type="application/x-ndjson",
                headers={"Content-Disposition": f'attachment; filename="{run_id}.jsonl"'},
            )
        if format == "bundle":
            exp = store.get_experiment(run.experiment_id)
            blob = await asyncio.to_thread(
                export_run_bundle_bytes, run, exp.matrix_yaml if exp else ""
            )
            return Response(
                content=blob,
                media_type="application/zip",
                headers={"Content-Disposition": f'attachment; filename="{run_id}.mllmrun.zip"'},
            )
        return PlainTextResponse(
            run.model_dump_json(indent=2),
            media_type="application/json",
            headers={"Content-Disposition": f'attachment; filename="{run_id}.json"'},
        )

    @app.post("/api/compare")
    async def compare_runs(req: CompareRequest) -> dict[str, Any]:
        if len(req.run_ids) < 2:
            raise HTTPException(status_code=400, detail="Select at least 2 runs to compare.")
        loaded = []
        for rid in req.run_ids:
            r = await asyncio.to_thread(store.get_run, rid, True)
            if not r:
                raise HTTPException(status_code=404, detail=f"Run '{rid}' not found.")
            loaded.append(r)
        report = await asyncio.to_thread(build_comparison_report, loaded)
        return report.model_dump()

    @app.get("/api/traces/{trace_id}/raw")
    async def get_trace_raw(trace_id: str, request: Request) -> Response:
        """Stream raw Perfetto trace bytes locally for zero-upload ui.perfetto.dev deep-linking."""
        rec = store.get_trace(trace_id)
        trace_path = Path(rec.file_path) if rec else None
        if not trace_path or not trace_path.is_file():
            raise HTTPException(status_code=404, detail="Perfetto trace not found.")
        origin = request.headers.get("origin")
        headers = {
            "Content-Disposition": f'inline; filename="{trace_id}.perfetto-trace"',
            "Vary": "Origin",
        }
        if origin == _PERFETTO_ORIGIN:
            headers["Access-Control-Allow-Origin"] = _PERFETTO_ORIGIN
        return FileResponse(
            path=trace_path,
            media_type="application/octet-stream",
            headers=headers,
        )

    @app.get("/api/events/recent")
    async def recent_events() -> list[dict[str, Any]]:
        return hub.recent_events

    @app.websocket("/ws/events")
    async def ws_events(ws: WebSocket, since_seq: int = 0) -> None:
        origin = ws.headers.get("origin")
        if origin and origin not in ALLOWED_UI_ORIGINS:
            await ws.close(code=1008)
            return
        await hub.connect(ws)
        try:
            replay = [ev for ev in hub.recent_events[-25:] if int(ev.get("seq", 0)) > since_seq]
            for ev in replay:
                await ws.send_json(ev)
            while True:
                try:
                    msg = await asyncio.wait_for(ws.receive_text(), timeout=25.0)
                    if msg == "ping":
                        await ws.send_json({"type": "pong", "timestamp": utc_now_iso()})
                except TimeoutError:
                    await ws.send_json({"type": "ping", "timestamp": utc_now_iso()})
        except (WebSocketDisconnect, RuntimeError):
            hub.disconnect(ws)
        except Exception:
            logger.debug("WebSocket client disconnected with error", exc_info=True)
            hub.disconnect(ws)

    return app
