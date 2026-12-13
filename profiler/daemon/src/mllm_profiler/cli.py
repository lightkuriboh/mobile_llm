"""`mllm-prof` Headless CLI & Daemon Launcher for local runs and CI/CD regression gates."""

from __future__ import annotations

import asyncio
import json
import logging
import sys
from pathlib import Path

import click
import uvicorn

from .api import create_app
from .db import ProfilerStore
from .orchestrator import DeviceManager, ExperimentOrchestrator
from .reports import (
    COMPARE_METRICS,
    build_comparison_report,
    export_run_bundle_bytes,
    export_run_csv,
    export_run_markdown,
)
from .sync import seed_defaults


def _configure_logging(verbose: bool = False) -> None:
    logging.basicConfig(
        level=logging.DEBUG if verbose else logging.INFO,
        format="%(asctime)s %(levelname)s [%(name)s] %(message)s",
        force=False,
    )


@click.group()
@click.option("-v", "--verbose", is_flag=True, help="Enable debug logging.")
def main(verbose: bool) -> None:
    """Mobile LLM Profiler CLI (`mllm-prof`)."""
    _configure_logging(verbose=verbose)


@main.command()
@click.option("--host", default="127.0.0.1", show_default=True)
@click.option("--port", default=8765, show_default=True, type=int)
@click.option("--mock", is_flag=True, help="Enable realistic 3-phone mock lab fleet.")
@click.option("--home", type=click.Path(path_type=Path), default=None)
def serve(host: str, port: int, mock: bool, home: Path | None) -> None:
    """Start the local REST + WebSocket profiling daemon."""
    app = create_app(home_dir=home, enable_mock=mock)
    uvicorn.run(app, host=host, port=port, log_level="info")


@main.command()
@click.option("--mock", is_flag=True, help="Include mock lab fleet devices.")
@click.option("--json-out", "as_json", is_flag=True, help="Output machine-readable JSON.")
@click.option("--home", type=click.Path(path_type=Path), default=None)
def devices(mock: bool, as_json: bool, home: Path | None) -> None:
    """Discover attached phones and print HW/SoC/RAM/Thermal vitals."""
    store = ProfilerStore(home_dir=home)
    try:
        dm = DeviceManager(store, enable_mock=mock)
        snaps = asyncio.run(dm.list_devices())
    finally:
        store.close()
    if as_json:
        click.echo(json.dumps([s.model_dump() for s in snaps], indent=2))
        return
    if not snaps:
        click.echo("No Android devices detected via ADB. Pass --mock to test with the 3-phone lab fleet.")
        return
    for d in snaps:
        click.echo(
            f"- {d.serial:20s} | {d.model} ({d.soc}) | {d.total_ram_mb:.0f} MB RAM | "
            f"Vulkan {d.vulkan_version} | {d.battery_temp_c or '?'}°C ({d.thermal_status})"
        )


@main.command()
@click.argument("manifest_path", type=click.Path(exists=True, path_type=Path))
@click.option("--mock", is_flag=True, help="Enable mock lab fleet.")
@click.option("--home", type=click.Path(path_type=Path), default=None)
def validate(manifest_path: Path, mock: bool, home: Path | None) -> None:
    """Validate an experiment YAML manifest and run preflight compatibility checks."""
    store = ProfilerStore(home_dir=home)
    try:
        seed_defaults(store)
        dm = DeviceManager(store, enable_mock=mock)
        orch = ExperimentOrchestrator(store, dm)
        manifest, _ = orch.parse_manifest(manifest_path.read_text(encoding="utf-8"))
        res = asyncio.run(orch.preflight(manifest, base_dir=manifest_path.parent))
    finally:
        store.close()
    click.echo(f"Preflight valid={res.valid} · cells={res.total_cells} · issues={len(res.issues)}")
    for iss in res.issues:
        click.echo(f"  [{iss.severity.upper()}] {iss.cell_label} ({iss.code}): {iss.message}")
    if not res.valid:
        sys.exit(1)


@main.command()
@click.argument("manifest_path", type=click.Path(exists=True, path_type=Path))
@click.option("--mock", is_flag=True, help="Run against the 3-phone mock lab fleet.")
@click.option("--out", type=click.Path(path_type=Path), default=None, help="Export Markdown/CSV reports to directory.")
@click.option("--home", type=click.Path(path_type=Path), default=None)
def run(manifest_path: Path, mock: bool, out: Path | None, home: Path | None) -> None:
    """Execute a multi-phone Phone × Run-Config experiment manifest headlessly."""
    store = ProfilerStore(home_dir=home)
    try:
        seed_defaults(store)
        dm = DeviceManager(store, enable_mock=mock)

        async def on_event(ev: dict) -> None:
            t = ev.get("type")
            if t in ("experiment_started", "run_started", "run_completed", "experiment_completed"):
                click.echo(
                    f"[{t}] {json.dumps({k: v for k, v in ev.items() if k not in ('type', 'timestamp')})}"
                )

        orch = ExperimentOrchestrator(store, dm, on_event=on_event)
        exp = asyncio.run(
            orch.start_experiment(
                manifest_path.read_text(encoding="utf-8"),
                base_dir=manifest_path.parent,
                wait=True,
            )
        )
        click.echo(f"\nExperiment {exp.id} finished with status={exp.status} ({len(exp.run_ids)} runs).")
        if out:
            out.mkdir(parents=True, exist_ok=True)
            for rid in exp.run_ids:
                r = store.get_run(rid, include_items=True)
                if r:
                    (out / f"{rid}.md").write_text(export_run_markdown(r), encoding="utf-8")
                    (out / f"{rid}.csv").write_text(export_run_csv(r), encoding="utf-8")
            click.echo(f"Exported reports to {out.resolve()}")
    finally:
        store.close()


@main.command()
@click.argument("run_ids", nargs=-1, required=True)
@click.option(
    "--fail-on-regression",
    default="",
    help="Optional CI regression thresholds, e.g. 'ttft_ms:+15,tokens_per_second:-10'",
)
@click.option("--home", type=click.Path(path_type=Path), default=None)
def compare(run_ids: tuple[str, ...], fail_on_regression: str, home: Path | None) -> None:
    """Compare two or more recorded runs and optionally enforce CI regression thresholds."""
    store = ProfilerStore(home_dir=home)
    try:
        runs = []
        for rid in run_ids:
            r = store.get_run(rid, include_items=True)
            if not r:
                raise click.ClickException(f"Run '{rid}' not found.")
            runs.append(r)
        report = build_comparison_report(runs)
    finally:
        store.close()
    click.echo(report.model_dump_json(indent=2))

    if fail_on_regression:
        thresholds: dict[str, float] = {}
        for raw_pair in fail_on_regression.split(","):
            pair = raw_pair.strip()
            if not pair:
                continue
            if ":" not in pair:
                raise click.ClickException(
                    f"Malformed regression threshold '{pair}'; expected 'metric:limit'."
                )
            k, v = pair.split(":", 1)
            metric_name = k.strip()
            if metric_name not in COMPARE_METRICS:
                raise click.ClickException(
                    f"Unknown comparison metric '{metric_name}'. Valid: {', '.join(COMPARE_METRICS)}"
                )
            try:
                thresholds[metric_name] = float(v.strip().rstrip("%"))
            except ValueError as exc:
                raise click.ClickException(
                    f"Invalid numeric threshold for '{metric_name}': '{v.strip()}'"
                ) from exc

        violations: list[str] = []
        for cand_id, deltas in report.deltas_vs_baseline.items():
            for d in deltas:
                if d.metric in thresholds and d.delta_pct is not None:
                    lim = thresholds[d.metric]
                    breached = (
                        (d.delta_pct < lim if d.direction == "higher_better" else d.delta_pct > lim)
                        if lim == 0.0
                        else ((lim > 0 and d.delta_pct > lim) or (lim < 0 and d.delta_pct < lim))
                    )
                    if breached:
                        violations.append(
                            f"{cand_id} {d.metric}: {d.delta_pct:+.2f}% breached limit {lim:+.2f}%"
                        )
        if violations:
            for v in violations:
                click.echo(f"REGRESSION: {v}", err=True)
            sys.exit(2)


@main.command()
@click.argument("run_id")
@click.option("--format", "fmt", type=click.Choice(["markdown", "csv", "json", "bundle"]), default="markdown")
@click.option("--out", type=click.Path(path_type=Path), required=True)
@click.option("--home", type=click.Path(path_type=Path), default=None)
def export(run_id: str, fmt: str, out: Path, home: Path | None) -> None:
    """Export a single run report or reproducible `.mllmrun.zip` bundle."""
    store = ProfilerStore(home_dir=home)
    try:
        r = store.get_run(run_id, include_items=True)
        if not r:
            raise click.ClickException(f"Run '{run_id}' not found.")
        if fmt == "markdown":
            out.write_text(export_run_markdown(r), encoding="utf-8")
        elif fmt == "csv":
            out.write_text(export_run_csv(r), encoding="utf-8")
        elif fmt == "bundle":
            exp = store.get_experiment(r.experiment_id)
            out.write_bytes(export_run_bundle_bytes(r, experiment_yaml=exp.matrix_yaml if exp else ""))
        else:
            out.write_text(r.model_dump_json(indent=2), encoding="utf-8")
    finally:
        store.close()
    click.echo(f"Wrote {out.resolve()}")


if __name__ == "__main__":
    main()
