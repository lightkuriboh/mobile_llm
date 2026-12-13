"""SQLite WAL persistence layer storing immutable provenance snapshots and runs."""

from __future__ import annotations

import json
import logging
import os
import sqlite3
import threading
from collections import defaultdict
from pathlib import Path

from .models import (
    DatasetRecord,
    ExperimentRecord,
    ItemExecution,
    ModelArtifact,
    PerfettoTraceRecord,
    RunRecord,
)

logger = logging.getLogger(__name__)


def default_home_dir() -> Path:
    env = os.environ.get("MLLM_PROFILER_HOME")
    if env:
        return Path(env).expanduser().resolve()
    return Path.home() / ".mllm_profiler"


class ProfilerStore:
    """Thread-safe SQLite store with WAL journaling and local trace blob storage."""

    def __init__(self, home_dir: Path | None = None) -> None:
        self.home_dir = (home_dir or default_home_dir()).resolve()
        self.home_dir.mkdir(parents=True, exist_ok=True)
        self.traces_dir = self.home_dir / "traces"
        self.traces_dir.mkdir(parents=True, exist_ok=True)
        self.exports_dir = self.home_dir / "exports"
        self.exports_dir.mkdir(parents=True, exist_ok=True)
        self.db_path = self.home_dir / "profiler.db"
        self._lock = threading.RLock()
        self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        self._init_schema()

    def _init_schema(self) -> None:
        with self._lock, self._conn:
            self._conn.execute("PRAGMA journal_mode = WAL")
            self._conn.execute("PRAGMA foreign_keys = ON")
            self._conn.execute("PRAGMA busy_timeout = 10000")
            self._conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS models (
                    id TEXT PRIMARY KEY,
                    payload TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS datasets (
                    id TEXT PRIMARY KEY,
                    payload TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS device_aliases (
                    serial TEXT PRIMARY KEY,
                    alias TEXT NOT NULL,
                    tags_json TEXT NOT NULL DEFAULT '[]'
                );
                CREATE TABLE IF NOT EXISTS experiments (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    description TEXT NOT NULL DEFAULT '',
                    status TEXT NOT NULL,
                    matrix_yaml TEXT NOT NULL DEFAULT '',
                    created_at TEXT NOT NULL,
                    finished_at TEXT,
                    run_ids_json TEXT NOT NULL DEFAULT '[]'
                );
                CREATE TABLE IF NOT EXISTS runs (
                    id TEXT PRIMARY KEY,
                    experiment_id TEXT NOT NULL REFERENCES experiments(id) ON DELETE CASCADE,
                    cell_label TEXT NOT NULL,
                    status TEXT NOT NULL,
                    device_serial TEXT NOT NULL,
                    device_model TEXT NOT NULL,
                    model_id TEXT NOT NULL,
                    engine TEXT NOT NULL,
                    harness_mode TEXT NOT NULL,
                    started_at TEXT NOT NULL,
                    finished_at TEXT,
                    payload TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_runs_exp ON runs(experiment_id, started_at DESC);
                CREATE TABLE IF NOT EXISTS items (
                    id TEXT PRIMARY KEY,
                    run_id TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
                    seq INTEGER NOT NULL,
                    payload TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_items_run ON items(run_id, seq ASC);
                CREATE TABLE IF NOT EXISTS traces (
                    id TEXT PRIMARY KEY,
                    run_id TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
                    item_id TEXT NOT NULL,
                    file_path TEXT NOT NULL,
                    payload TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_traces_run ON traces(run_id);
                """
            )

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    # --- Device Aliases & Tags ---

    def set_device_alias(self, serial: str, alias: str, tags: list[str] | None = None) -> None:
        with self._lock, self._conn:
            self._conn.execute(
                "INSERT OR REPLACE INTO device_aliases(serial, alias, tags_json) VALUES (?, ?, ?)",
                (serial, alias, json.dumps(tags or [])),
            )

    def get_device_alias(self, serial: str) -> tuple[str, list[str]]:
        with self._lock:
            row = self._conn.execute(
                "SELECT alias, tags_json FROM device_aliases WHERE serial = ?", (serial,)
            ).fetchone()
            if not row:
                return "", []
            return row["alias"], json.loads(row["tags_json"])

    # --- Models & Datasets ---

    def upsert_model(self, model: ModelArtifact) -> None:
        with self._lock, self._conn:
            self._conn.execute(
                "INSERT OR REPLACE INTO models(id, payload) VALUES (?, ?)",
                (model.id, model.model_dump_json()),
            )

    def list_models(self) -> list[ModelArtifact]:
        with self._lock:
            rows = self._conn.execute("SELECT payload FROM models ORDER BY id ASC").fetchall()
            return [ModelArtifact.model_validate_json(r["payload"]) for r in rows]

    def get_model(self, model_id: str) -> ModelArtifact | None:
        with self._lock:
            row = self._conn.execute(
                "SELECT payload FROM models WHERE id = ?", (model_id,)
            ).fetchone()
            return ModelArtifact.model_validate_json(row["payload"]) if row else None

    def upsert_dataset(self, dataset: DatasetRecord) -> None:
        with self._lock, self._conn:
            self._conn.execute(
                "INSERT OR REPLACE INTO datasets(id, payload) VALUES (?, ?)",
                (dataset.id, dataset.model_dump_json()),
            )

    def list_datasets(self) -> list[DatasetRecord]:
        with self._lock:
            rows = self._conn.execute("SELECT payload FROM datasets ORDER BY id ASC").fetchall()
            return [DatasetRecord.model_validate_json(r["payload"]) for r in rows]

    def get_dataset(self, dataset_id: str) -> DatasetRecord | None:
        with self._lock:
            row = self._conn.execute(
                "SELECT payload FROM datasets WHERE id = ?", (dataset_id,)
            ).fetchone()
            return DatasetRecord.model_validate_json(row["payload"]) if row else None

    # --- Experiments & Runs ---

    def save_experiment(self, exp: ExperimentRecord) -> None:
        with self._lock, self._conn:
            self._conn.execute(
                """
                INSERT INTO experiments
                (id, name, description, status, matrix_yaml, created_at, finished_at, run_ids_json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    description = excluded.description,
                    status = excluded.status,
                    matrix_yaml = excluded.matrix_yaml,
                    finished_at = excluded.finished_at,
                    run_ids_json = excluded.run_ids_json
                """,
                (
                    exp.id,
                    exp.name,
                    exp.description,
                    exp.status,
                    exp.matrix_yaml,
                    exp.created_at,
                    exp.finished_at,
                    json.dumps(exp.run_ids),
                ),
            )

    def list_experiments(self) -> list[ExperimentRecord]:
        with self._lock:
            rows = self._conn.execute(
                "SELECT * FROM experiments ORDER BY created_at DESC"
            ).fetchall()
            return [
                ExperimentRecord(
                    id=r["id"],
                    name=r["name"],
                    description=r["description"],
                    status=r["status"],
                    matrix_yaml=r["matrix_yaml"],
                    created_at=r["created_at"],
                    finished_at=r["finished_at"],
                    run_ids=json.loads(r["run_ids_json"]),
                )
                for r in rows
            ]

    def get_experiment(self, exp_id: str) -> ExperimentRecord | None:
        with self._lock:
            r = self._conn.execute(
                "SELECT * FROM experiments WHERE id = ?", (exp_id,)
            ).fetchone()
            if not r:
                return None
            return ExperimentRecord(
                id=r["id"],
                name=r["name"],
                description=r["description"],
                status=r["status"],
                matrix_yaml=r["matrix_yaml"],
                created_at=r["created_at"],
                finished_at=r["finished_at"],
                run_ids=json.loads(r["run_ids_json"]),
            )

    def save_run(self, run: RunRecord) -> None:
        # Store header payload without duplicating heavy items array inside runs.payload
        header = run.model_copy(update={"items": []})
        with self._lock, self._conn:
            self._conn.execute(
                """
                INSERT INTO runs
                (id, experiment_id, cell_label, status, device_serial, device_model,
                 model_id, engine, harness_mode, started_at, finished_at, payload)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    cell_label = excluded.cell_label,
                    status = excluded.status,
                    finished_at = excluded.finished_at,
                    payload = excluded.payload
                """,
                (
                    run.id,
                    run.experiment_id,
                    run.cell_label,
                    run.status,
                    run.device_snapshot.serial,
                    run.device_snapshot.model,
                    run.model_artifact.id,
                    run.config.engine,
                    run.config.harness.mode,
                    run.started_at,
                    run.finished_at,
                    header.model_dump_json(),
                ),
            )

    def append_item(self, run_id: str, seq: int, item: ItemExecution) -> None:
        item.run_id = run_id
        with self._lock, self._conn:
            self._conn.execute(
                "INSERT OR REPLACE INTO items(id, run_id, seq, payload) VALUES (?, ?, ?, ?)",
                (item.id, run_id, seq, item.model_dump_json()),
            )
            if item.trace is not None:
                self._conn.execute(
                    "INSERT OR REPLACE INTO traces(id, run_id, item_id, file_path, payload) "
                    "VALUES (?, ?, ?, ?, ?)",
                    (
                        item.trace.id,
                        run_id,
                        item.id,
                        item.trace.file_path,
                        item.trace.model_dump_json(),
                    ),
                )

    def list_runs(self, experiment_id: str | None = None, include_items: bool = False) -> list[RunRecord]:
        with self._lock:
            if experiment_id:
                rows = self._conn.execute(
                    "SELECT payload FROM runs WHERE experiment_id = ? ORDER BY started_at DESC",
                    (experiment_id,),
                ).fetchall()
            else:
                rows = self._conn.execute(
                    "SELECT payload FROM runs ORDER BY started_at DESC"
                ).fetchall()
            runs = [RunRecord.model_validate_json(r["payload"]) for r in rows]
            if include_items and runs:
                ids = [r.id for r in runs]
                placeholders = ",".join("?" for _ in ids)
                item_rows = self._conn.execute(
                    f"SELECT run_id, payload FROM items WHERE run_id IN ({placeholders}) "
                    "ORDER BY run_id ASC, seq ASC",
                    ids,
                ).fetchall()
                by_run: dict[str, list[ItemExecution]] = defaultdict(list)
                for ir in item_rows:
                    by_run[ir["run_id"]].append(ItemExecution.model_validate_json(ir["payload"]))
                for run in runs:
                    run.items = by_run.get(run.id, [])
            return runs

    def get_run(self, run_id: str, include_items: bool = True) -> RunRecord | None:
        with self._lock:
            row = self._conn.execute("SELECT payload FROM runs WHERE id = ?", (run_id,)).fetchone()
            if not row:
                return None
            run = RunRecord.model_validate_json(row["payload"])
            if include_items:
                run.items = self.list_items(run.id)
            return run

    def list_items(self, run_id: str) -> list[ItemExecution]:
        with self._lock:
            rows = self._conn.execute(
                "SELECT payload FROM items WHERE run_id = ? ORDER BY seq ASC", (run_id,)
            ).fetchall()
            return [ItemExecution.model_validate_json(r["payload"]) for r in rows]

    def get_trace(self, trace_id: str) -> PerfettoTraceRecord | None:
        with self._lock:
            row = self._conn.execute(
                "SELECT payload FROM traces WHERE id = ?", (trace_id,)
            ).fetchone()
            return PerfettoTraceRecord.model_validate_json(row["payload"]) if row else None

    def delete_run(self, run_id: str) -> bool:
        trace_paths: list[str] = []
        with self._lock, self._conn:
            run_row = self._conn.execute(
                "SELECT experiment_id FROM runs WHERE id = ?", (run_id,)
            ).fetchone()
            if not run_row:
                return False
            exp_id = run_row["experiment_id"]
            trace_rows = self._conn.execute(
                "SELECT file_path FROM traces WHERE run_id = ?", (run_id,)
            ).fetchall()
            trace_paths = [r["file_path"] for r in trace_rows if r["file_path"]]
            self._conn.execute("DELETE FROM traces WHERE run_id = ?", (run_id,))
            cur = self._conn.execute("DELETE FROM runs WHERE id = ?", (run_id,))
            exp_row = self._conn.execute(
                "SELECT run_ids_json FROM experiments WHERE id = ?", (exp_id,)
            ).fetchone()
            if exp_row:
                run_ids = [rid for rid in json.loads(exp_row["run_ids_json"]) if rid != run_id]
                self._conn.execute(
                    "UPDATE experiments SET run_ids_json = ? WHERE id = ?",
                    (json.dumps(run_ids), exp_id),
                )
            deleted = cur.rowcount > 0

        traces_root = self.traces_dir.resolve()
        for raw_path in trace_paths:
            try:
                p = Path(raw_path).resolve()
                if p.is_relative_to(traces_root) and p.is_file():
                    p.unlink(missing_ok=True)
            except OSError:
                logger.warning("Failed removing trace file %s for run %s", raw_path, run_id, exc_info=True)
        return deleted
