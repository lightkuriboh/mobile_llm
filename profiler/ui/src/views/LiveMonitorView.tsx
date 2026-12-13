import { useState } from "react";
import { profilerApi } from "../api/client";
import type { ExperimentRecord, LiveEvent, RunRecord } from "../types/profiler";

interface LiveMonitorViewProps {
  experiments: ExperimentRecord[];
  runs: RunRecord[];
  events: LiveEvent[];
  onInspectRun: (runId: string) => void;
  onRefresh: () => void;
}

export function LiveMonitorView({
  experiments,
  runs,
  events,
  onInspectRun,
  onRefresh,
}: LiveMonitorViewProps) {
  const [controlErr, setControlErr] = useState<string | null>(null);
  const [controlBusy, setControlBusy] = useState(false);

  const latestExp = experiments[0];
  const expRuns = latestExp
    ? runs.filter((r) => r.experiment_id === latestExp.id)
    : runs.slice(0, 8);

  const byDevice = new Map<string, RunRecord[]>();
  for (const r of expRuns) {
    const k = r.device_snapshot.serial;
    byDevice.set(k, [...(byDevice.get(k) ?? []), r]);
  }

  const handleControl = async (action: string, deviceSerial?: string) => {
    if (!latestExp || controlBusy) return;
    setControlErr(null);
    setControlBusy(true);
    try {
      await profilerApi.controlExperiment(latestExp.id, action, deviceSerial);
      onRefresh();
    } catch (err) {
      setControlErr(`Failed to ${action} experiment: ${String(err)}`);
    } finally {
      setControlBusy(false);
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 14 }}>
      <div className="page-header" style={{ marginBottom: 0 }}>
        <div>
          <h1>Live Multi-Phone Monitor</h1>
          <p>
            Concurrent per-phone execution swimlanes updated in real time over WebSocket, with
            thermal cooldown tracking and incremental SQLite persistence.
          </p>
        </div>
        {latestExp && (
          <div className="actions-row">
            <span
              className={`badge ${
                latestExp.status === "running"
                  ? "accent"
                  : latestExp.status === "complete"
                    ? "ok"
                    : latestExp.status === "failed"
                      ? "err"
                      : "warn"
              }`}
            >
              {latestExp.name} · {latestExp.status.toUpperCase()}
            </span>
            {latestExp.status === "running" && (
              <button
                type="button"
                className="btn sm"
                disabled={controlBusy}
                onClick={() => handleControl("pause")}
              >
                Pause All
              </button>
            )}
            {latestExp.status === "paused" && (
              <button
                type="button"
                className="btn sm primary"
                disabled={controlBusy}
                onClick={() => handleControl("resume")}
              >
                Resume
              </button>
            )}
            {(latestExp.status === "running" || latestExp.status === "paused") && (
              <button
                type="button"
                className="btn sm danger"
                disabled={controlBusy}
                onClick={() => handleControl("cancel")}
              >
                Cancel All
              </button>
            )}
            <button type="button" className="btn sm" onClick={onRefresh}>
              Refresh
            </button>
          </div>
        )}
      </div>

      {controlErr && (
        <div className="alert err" style={{ display: "flex", justifyContent: "space-between" }}>
          <span>{controlErr}</span>
          <button type="button" className="btn sm" onClick={() => setControlErr(null)}>
            Dismiss
          </button>
        </div>
      )}

      {byDevice.size === 0 ? (
        <div className="card" style={{ textAlign: "center", padding: 32, color: "var(--text-muted)" }}>
          No experiments launched yet. Build and launch a fleet sweep from the{" "}
          <strong>Matrix Builder</strong> tab.
        </div>
      ) : (
        <div className="grid-2">
          {Array.from(byDevice.entries()).map(([serial, devRuns]) => {
            const dev = devRuns[0].device_snapshot;
            const doneCount = devRuns.filter((r) =>
              ["complete", "partial", "oom_killed", "failed", "cancelled"].includes(r.status)
            ).length;
            const pct = Math.round((doneCount / Math.max(1, devRuns.length)) * 100);
            return (
              <div key={serial} className="card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
                  <div>
                    <strong>{dev.alias || dev.model}</strong>
                    <div className="mono" style={{ fontSize: 11.5, color: "var(--text-muted)" }}>
                      {serial} · {dev.soc}
                    </div>
                  </div>
                  <span className="mono" style={{ fontSize: 12 }}>
                    {doneCount}/{devRuns.length} cells ({pct}%)
                  </span>
                </div>
                <div className="progress-bar">
                  <div className="progress-fill" style={{ width: `${pct}%` }} />
                </div>
                <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
                  {devRuns.map((r) => {
                    const tps = r.summary_stats.tokens_per_second?.mean;
                    const ttft = r.summary_stats.ttft_ms?.mean;
                    const badgeCls =
                      r.status === "complete"
                        ? "ok"
                        : r.status === "oom_killed" || r.status === "failed"
                          ? "err"
                          : r.status === "running"
                            ? "accent"
                            : "warn";
                    return (
                      <div
                        key={r.id}
                        style={{
                          display: "flex",
                          justifyContent: "space-between",
                          alignItems: "center",
                          gap: 8,
                          padding: "7px 10px",
                          borderRadius: 7,
                          border: "1px solid var(--border)",
                          background: "var(--bg-canvas)",
                        }}
                      >
                        <div style={{ minWidth: 0 }}>
                          <div style={{ fontWeight: 600, fontSize: 12.5 }}>
                            {r.model_artifact.label} ·{" "}
                            <span className="mono">{r.config.harness.mode}</span> (
                            {(r.actual_backend || r.config.backend).toUpperCase()})
                          </div>
                          <div className="mono" style={{ fontSize: 11, color: "var(--text-muted)" }}>
                            {typeof tps === "number" ? `${tps.toFixed(1)} tok/s` : "pending"} ·{" "}
                            {typeof ttft === "number" ? `TTFT ${ttft.toFixed(0)} ms` : r.dataset_name}
                          </div>
                        </div>
                        <div className="actions-row">
                          <span className={`badge ${badgeCls}`}>{r.status}</span>
                          <button
                            type="button"
                            className="btn sm"
                            onClick={() => onInspectRun(r.id)}
                          >
                            Report
                          </button>
                        </div>
                      </div>
                    );
                  })}
                </div>
              </div>
            );
          })}
        </div>
      )}

      <div className="card">
        <div className="card-title">Live Telemetry Event Stream ({events.length})</div>
        <div
          className="mono"
          style={{
            maxHeight: 200,
            overflowY: "auto",
            fontSize: 11.5,
            background: "var(--bg-canvas)",
            border: "1px solid var(--border)",
            borderRadius: 7,
            padding: 10,
            display: "flex",
            flexDirection: "column",
            gap: 4,
          }}
        >
          {events.length === 0 ? (
            <span style={{ color: "var(--text-muted)" }}>Waiting for live orchestrator events…</span>
          ) : (
            [...events].reverse().slice(0, 40).map((ev, idx) => {
              const ts =
                typeof ev.timestamp === "string" && ev.timestamp.length >= 19
                  ? ev.timestamp.slice(11, 19)
                  : "--:--:--";
              const tpsVal =
                typeof ev.tps === "number" && Number.isFinite(ev.tps)
                  ? ev.tps
                  : typeof ev.tps_mean === "number" && Number.isFinite(ev.tps_mean)
                    ? ev.tps_mean
                    : null;
              const ttftVal =
                typeof ev.ttft_ms === "number" && Number.isFinite(ev.ttft_ms)
                  ? ev.ttft_ms
                  : null;
              const key =
                typeof ev.seq === "number"
                  ? `seq-${ev.seq}`
                  : `${ev.timestamp ?? "na"}-${ev.type}-${String(ev.device ?? "")}-${idx}`;
              return (
                <div key={key}>
                  <span style={{ color: "var(--text-muted)" }}>{ts}</span>{" "}
                  <strong style={{ color: "var(--accent)" }}>[{ev.type}]</strong>{" "}
                  {ev.device ? `${String(ev.device)} · ` : ""}
                  {ev.cell_label ? String(ev.cell_label) : ""}
                  {tpsVal !== null ? ` · ${tpsVal.toFixed(1)} tok/s` : ""}
                  {ttftVal !== null ? ` · TTFT ${ttftVal.toFixed(0)} ms` : ""}
                  {ev.status ? ` · ${String(ev.status)}` : ""}
                </div>
              );
            })
          )}
        </div>
      </div>
    </div>
  );
}
