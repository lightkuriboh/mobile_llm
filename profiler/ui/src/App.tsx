import { useCallback, useEffect, useRef, useState } from "react";
import { DAEMON_DISPLAY_URL, profilerApi, subscribeEvents } from "./api/client";
import type {
  DaemonHealth,
  DatasetRecord,
  DeviceSnapshot,
  ExperimentRecord,
  LiveEvent,
  ModelArtifact,
  RunRecord,
} from "./types/profiler";
import { CatalogView } from "./views/CatalogView";
import { CompareView } from "./views/CompareView";
import { FleetView } from "./views/FleetView";
import { LiveMonitorView } from "./views/LiveMonitorView";
import { MatrixBuilderView } from "./views/MatrixBuilderView";
import { ReportView } from "./views/ReportView";

type Page = "fleet" | "catalog" | "matrix" | "monitor" | "report" | "compare";

const REFRESH_EVENT_TYPES = new Set([
  "run_started",
  "run_completed",
  "experiment_started",
  "experiment_paused",
  "experiment_resumed",
  "experiment_cancel_requested",
  "experiment_completed",
  "fleet_updated",
]);

function mergeEvents(existing: LiveEvent[], incoming: LiveEvent[]): LiveEvent[] {
  const seenSeq = new Set<number>();
  const merged: LiveEvent[] = [];
  for (const ev of [...existing, ...incoming]) {
    if (ev.type === "ping" || ev.type === "pong") continue;
    if (typeof ev.seq === "number" && Number.isFinite(ev.seq)) {
      if (seenSeq.has(ev.seq)) continue;
      seenSeq.add(ev.seq);
    }
    merged.push(ev);
  }
  return merged.slice(-150);
}

export function App() {
  const [page, setPage] = useState<Page>("fleet");
  const [theme, setTheme] = useState<"system" | "dark" | "light">("dark");
  const [health, setHealth] = useState<DaemonHealth | null>(null);
  const [devices, setDevices] = useState<DeviceSnapshot[]>([]);
  const [models, setModels] = useState<ModelArtifact[]>([]);
  const [datasets, setDatasets] = useState<DatasetRecord[]>([]);
  const [experiments, setExperiments] = useState<ExperimentRecord[]>([]);
  const [runs, setRuns] = useState<RunRecord[]>([]);
  const [events, setEvents] = useState<LiveEvent[]>([]);
  const [selectedRunId, setSelectedRunId] = useState<string | null>(null);
  const [daemonErr, setDaemonErr] = useState<string | null>(null);

  const refreshControllerRef = useRef<AbortController | null>(null);
  const debounceTimerRef = useRef<number | undefined>(undefined);
  const hadDaemonErrRef = useRef(false);

  useEffect(() => {
    const html = document.documentElement;
    if (theme === "system") {
      html.removeAttribute("data-theme");
    } else {
      html.setAttribute("data-theme", theme);
    }
  }, [theme]);

  const refreshAll = useCallback(async () => {
    refreshControllerRef.current?.abort();
    const controller = new AbortController();
    refreshControllerRef.current = controller;
    const { signal } = controller;
    try {
      const [h, d, m, ds, exps, rns, evs] = await Promise.all([
        profilerApi.health(signal),
        profilerApi.devices(signal),
        profilerApi.models(signal),
        profilerApi.datasets(signal),
        profilerApi.experiments(signal),
        profilerApi.runs(undefined, signal),
        profilerApi.recentEvents(signal),
      ]);
      if (signal.aborted) return;
      setHealth(h);
      setDevices(d);
      setModels(m);
      setDatasets(ds);
      setExperiments(exps);
      setRuns(rns);
      setEvents((prev) => mergeEvents(evs, prev));
      hadDaemonErrRef.current = false;
      setDaemonErr(null);
    } catch (err) {
      if (signal.aborted) return;
      hadDaemonErrRef.current = true;
      setDaemonErr(
        `Unable to reach Python profiling daemon at ${DAEMON_DISPLAY_URL} (${String(err)}). Start it with: mllm-prof serve --mock`
      );
    }
  }, []);

  const scheduleRefresh = useCallback(() => {
    if (debounceTimerRef.current !== undefined) {
      window.clearTimeout(debounceTimerRef.current);
    }
    debounceTimerRef.current = window.setTimeout(() => {
      debounceTimerRef.current = undefined;
      void refreshAll();
    }, 250);
  }, [refreshAll]);

  useEffect(() => {
    void refreshAll();
    const unsub = subscribeEvents(
      (ev) => {
        setEvents((prev) => mergeEvents(prev, [ev]));
        if (REFRESH_EVENT_TYPES.has(ev.type)) {
          scheduleRefresh();
        }
      },
      {
        onOpen: () => {
          if (hadDaemonErrRef.current) {
            void refreshAll();
          }
        },
      }
    );
    return () => {
      unsub();
      if (debounceTimerRef.current !== undefined) {
        window.clearTimeout(debounceTimerRef.current);
      }
      refreshControllerRef.current?.abort();
    };
  }, [refreshAll, scheduleRefresh]);

  const navItems: Array<{ id: Page; label: string; badge?: string | number }> = [
    { id: "fleet", label: "Fleet & Devices", badge: devices.length },
    { id: "catalog", label: "Models & Datasets", badge: `${models.length}/${datasets.length}` },
    { id: "matrix", label: "Matrix Builder" },
    {
      id: "monitor",
      label: "Live Monitor",
      badge: experiments.filter((e) => e.status === "running").length || undefined,
    },
    { id: "report", label: "Run Reports & Traces", badge: runs.length },
    { id: "compare", label: "Compare Lab" },
  ];

  const daemonHostLabel = (() => {
    try {
      const u = new URL(DAEMON_DISPLAY_URL);
      return u.port ? `:${u.port}` : u.host;
    } catch {
      return DAEMON_DISPLAY_URL;
    }
  })();

  return (
    <div className="workbench">
      <aside className="sidebar">
        <div className="brand">
          <div className="brand-title">
            <span className={`dot ${daemonErr ? "err" : "ok"}`} />
            <span>Pocket Profiler</span>
          </div>
          <div className="brand-sub mono">
            Mobile LLM Workbench · v{health?.version ?? "0.1.0"}
          </div>
        </div>

        <nav className="nav-list" aria-label="Primary workbench views">
          {navItems.map((item) => (
            <button
              key={item.id}
              type="button"
              className="nav-btn"
              aria-current={page === item.id ? "page" : undefined}
              onClick={() => setPage(item.id)}
            >
              <span>{item.label}</span>
              {item.badge !== undefined && <span className="badge mono">{item.badge}</span>}
            </button>
          ))}
        </nav>

        <div className="sidebar-footer">
          <div className="mono" style={{ fontSize: 11, color: "var(--text-muted)" }}>
            Daemon: {daemonErr ? "OFFLINE" : `Python ${daemonHostLabel}`}
            <br />
            ADB: {health?.adb_available ? "Ready" : "Not on PATH"}
          </div>
          <button
            type="button"
            className="btn sm"
            onClick={() => setTheme((t) => (t === "dark" ? "light" : "dark"))}
          >
            Theme: {theme === "dark" ? "Dark" : "Light"}
          </button>
        </div>
      </aside>

      <main className="main-pane">
        {daemonErr && <div className="alert err">{daemonErr}</div>}

        {page === "fleet" && (
          <FleetView devices={devices} health={health} onRefresh={refreshAll} />
        )}
        {page === "catalog" && (
          <CatalogView models={models} datasets={datasets} health={health} onRefresh={refreshAll} />
        )}
        {page === "matrix" && (
          <MatrixBuilderView
            devices={devices}
            models={models}
            datasets={datasets}
            onLaunched={() => {
              void refreshAll();
              setPage("monitor");
            }}
          />
        )}
        {page === "monitor" && (
          <LiveMonitorView
            experiments={experiments}
            runs={runs}
            events={events}
            onInspectRun={(rid) => {
              setSelectedRunId(rid);
              setPage("report");
            }}
            onRefresh={refreshAll}
          />
        )}
        {page === "report" && (
          <ReportView
            runs={runs}
            selectedRunId={selectedRunId}
            onSelectRun={setSelectedRunId}
          />
        )}
        {page === "compare" && <CompareView runs={runs} />}
      </main>

      <footer className="fleet-strip" aria-label="Live attached fleet status">
        <strong style={{ fontSize: 11.5, color: "var(--text-muted)" }}>FLEET</strong>
        {devices.length === 0 ? (
          <span style={{ color: "var(--text-muted)" }}>0 devices attached</span>
        ) : (
          devices.map((d) => (
            <span key={d.serial} className="fleet-pill mono">
              <span
                className={`dot ${
                  d.state === "running"
                    ? "accent"
                    : d.state === "cooling_down"
                      ? "warn"
                      : d.state === "error" || d.state === "offline"
                        ? "err"
                        : "ok"
                }`}
              />
              {d.alias || d.serial} · {d.battery_temp_c ?? "—"}°C · {d.battery_level_pct ?? "—"}%
            </span>
          ))
        )}
      </footer>
    </div>
  );
}
