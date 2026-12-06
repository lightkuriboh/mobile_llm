"""FastAPI REST & WebSocket server powering the Tauri Web-UI and future Flutter Desktop clients."""

from __future__ import annotations

import asyncio
import hashlib
import json
from pathlib import Path
from typing import Any

from fastapi import FastAPI, HTTPException, Query, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import PlainTextResponse, Response
from pydantic import BaseModel, Field

from . import __version__
from .db import ProfilerStore
from .models import DatasetItem, DatasetRecord, ModelArtifact
from .orchestrator import DeviceManager, ExperimentOrchestrator
from .reports import (
    build_comparison_report,
    export_run_bundle_bytes,
    export_run_csv,
    export_run_markdown,
)
from .stats import compute_rolling_tps
from .sync import compute_file_sha256, inspect_gguf_header, seed_defaults
from .validators import PLANNED_P1_EVALUATORS


class EventHub:
    def __init__(self) -> None:
        self._clients: set[WebSocket] = set()
        self.recent_events: list[dict[str, Any]] = []

    async def connect(self, ws: WebSocket) -> None:
        await ws.accept()
        self._clients.add(ws)

    def disconnect(self, ws: WebSocket) -> None:
        self._clients.discard(ws)

    async def broadcast(self, event: dict[str, Any]) -> None:
        self.recent_events.append(event)
        if len(self.recent_events) > 250:
            self.recent_events = self.recent_events[-250:]
        dead: list[WebSocket] = []
        for ws in list(self._clients):
            try:
                await ws.send_json(event)
            except Exception:
                dead.append(ws)
        for ws in dead:
            self._clients.discard(ws)


class AliasRequest(BaseModel):
    alias: str
    tags: list[str] = Field(default_factory=list)


class WirelessRequest(BaseModel):
    host_port: str | None = None
    serial: str | None = None
    port: int = 5555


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

    app = FastAPI(
        title="Mobile LLM Profiler Daemon",
        version=__version__,
        description="Local profiling daemon for multi-device Mobile LLM benchmarking & Perfetto tracing.",
    )
    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_credentials=False,
        allow_methods=["*"],
        allow_headers=["*"],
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
        await hub.broadcast({"type": "fleet_updated", "count": len(snaps)})
        return {"mock_fleet_enabled": devices.mock.enabled, "devices": [d.model_dump() for d in snaps]}

    @app.post("/api/devices/wireless")
    async def wireless_adb(req: WirelessRequest) -> dict[str, Any]:
        if req.serial:
            ok, msg = await devices.adb.enable_wireless_tcpip(req.serial, port=req.port)
        elif req.host_port:
            ok, msg = await devices.adb.connect_wireless(req.host_port)
        else:
            raise HTTPException(status_code=400, detail="Provide either 'host_port' or 'serial'.")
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
        sw = await transport.probe_software(serial, harness_mode=harness_mode, package_id=package_id)
        return sw.model_dump()

    # --- Models & Datasets ---

    @app.get("/api/models")
    async def list_models() -> list[dict[str, Any]]:
        return [m.model_dump() for m in store.list_models()]

    @app.post("/api/models")
    async def register_model(model: ModelArtifact) -> dict[str, Any]:
        if model.local_path and Path(model.local_path).exists():
            p = Path(model.local_path)
            if model.bytes == 0:
                model.bytes = p.stat().st_size
            if not model.sha256:
                model.sha256 = compute_file_sha256(p)
            if p.suffix.lower() == ".gguf":
                inspect_gguf_header(p)
        store.upsert_model(model)
        return model.model_dump()

    @app.get("/api/datasets")
    async def list_datasets() -> list[dict[str, Any]]:
        return [d.model_dump() for d in store.list_datasets()]

    @app.post("/api/datasets")
    async def upload_dataset(req: DatasetUploadRequest) -> dict[str, Any]:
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
                raise HTTPException(status_code=400, detail=f"Invalid JSON on line {idx}: {exc}")
            if "id" not in obj:
                obj["id"] = f"item_{idx}"
            it = DatasetItem.model_validate(obj)
            items.append(it)
            cats.add(it.category)
        if not items:
            raise HTTPException(status_code=400, detail="Dataset must contain at least one JSONL item.")
        ds_file = store.home_dir / "datasets" / f"{req.id}.jsonl"
        ds_file.parent.mkdir(parents=True, exist_ok=True)
        ds_file.write_bytes(raw_bytes)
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
        sample_path = Path(__file__).resolve().parents[3] / "examples" / "sample_experiment.yaml"
        text = sample_path.read_text(encoding="utf-8") if sample_path.exists() else ""
        return {"yaml": text}

    @app.post("/api/experiments/validate")
    async def validate_experiment(req: ManifestRequest) -> dict[str, Any]:
        src = req.manifest_yaml if req.manifest_yaml is not None else req.manifest
        if src is None:
            raise HTTPException(status_code=400, detail="Provide manifest_yaml or manifest.")
        try:
            manifest, _ = orchestrator.parse_manifest(src)
        except Exception as exc:
            raise HTTPException(status_code=422, detail=f"Manifest parse error: {exc}")
        base_dir = Path(__file__).resolve().parents[3] / "examples"
        preflight = await orchestrator.preflight(manifest, base_dir=base_dir)
        return preflight.model_dump()

    @app.post("/api/experiments/run")
    async def run_experiment(req: ManifestRequest) -> dict[str, Any]:
        src = req.manifest_yaml if req.manifest_yaml is not None else req.manifest
        if src is None:
            raise HTTPException(status_code=400, detail="Provide manifest_yaml or manifest.")
        base_dir = Path(__file__).resolve().parents[3] / "examples"
        try:
            exp = await orchestrator.start_experiment(src, base_dir=base_dir, wait=req.wait)
        except Exception as exc:
            raise HTTPException(status_code=422, detail=str(exc))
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
        run = store.get_run(run_id, include_items=True)
        if not run:
            raise HTTPException(status_code=404, detail="Run not found.")
        payload = run.model_dump()
        # Enrich each item with rolling instantaneous tok/s points for synchronized chart rendering
        for idx, it in enumerate(run.items):
            payload["items"][idx]["rolling_tps"] = compute_rolling_tps(it.token_timestamps_ms)
        return payload

    @app.delete("/api/runs/{run_id}")
    async def delete_run(run_id: str) -> dict[str, Any]:
        ok = store.delete_run(run_id)
        if not ok:
            raise HTTPException(status_code=404, detail="Run not found.")
        return {"deleted": True, "run_id": run_id}

    @app.get("/api/runs/{run_id}/export")
    async def export_run(
        run_id: str,
        format: str = Query("markdown", pattern="^(markdown|json|jsonl|csv|bundle)$"),
    ) -> Response:
        run = store.get_run(run_id, include_items=True)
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
            blob = export_run_bundle_bytes(run, experiment_yaml=exp.matrix_yaml if exp else "")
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
            r = store.get_run(rid, include_items=True)
            if not r:
                raise HTTPException(status_code=404, detail=f"Run '{rid}' not found.")
            loaded.append(r)
        report = build_comparison_report(loaded)
        return report.model_dump()

    @app.get("/api/traces/{trace_id}/raw")
    async def get_trace_raw(trace_id: str) -> Response:
        """Stream raw Perfetto trace bytes locally for zero-upload ui.perfetto.dev deep-linking."""
        rec = store.get_trace(trace_id)
        if not rec or not Path(rec.file_path).exists():
            raise HTTPException(status_code=404, detail="Perfetto trace not found.")
        data = Path(rec.file_path).read_bytes()
        return Response(
            content=data,
            media_type="application/octet-stream",
            headers={
                "Content-Disposition": f'inline; filename="{trace_id}.perfetto-trace"',
                "Access-Control-Allow-Origin": "*",
            },
        )

    @app.get("/api/events/recent")
    async def recent_events() -> list[dict[str, Any]]:
        return hub.recent_events

    @app.websocket("/ws/events")
    async def ws_events(ws: WebSocket) -> None:
        await hub.connect(ws)
        try:
            for ev in hub.recent_events[-25:]:
                await ws.send_json(ev)
            while True:
                # Keepalive listener
                await asyncio.wait_for(ws.receive_text(), timeout=30.0)
        except (TimeoutError, WebSocketDisconnect, Exception):
            hub.disconnect(ws)

    return app
