import type {
  ComparisonReport,
  DaemonHealth,
  DatasetRecord,
  DeviceSnapshot,
  ExperimentRecord,
  LiveEvent,
  ModelArtifact,
  PreflightResult,
  RunRecord,
  SoftwareSnapshot,
} from "../types/profiler";

const DAEMON_BASE =
  (import.meta.env.VITE_DAEMON_URL as string | undefined) ||
  (window.location.port === "5173" ? "" : "http://127.0.0.1:8765");

async function apiFetch<T>(path: string, init?: RequestInit): Promise<T> {
  const res = await fetch(`${DAEMON_BASE}${path}`, {
    headers: { "Content-Type": "application/json", ...(init?.headers || {}) },
    ...init,
  });
  if (!res.ok) {
    const detail = await res.text();
    throw new Error(`${res.status} ${res.statusText}: ${detail}`);
  }
  return (await res.json()) as T;
}

export const profilerApi = {
  health: () => apiFetch<DaemonHealth>("/api/health"),
  devices: () => apiFetch<DeviceSnapshot[]>("/api/devices"),
  toggleMock: (enabled: boolean) =>
    apiFetch<{ mock_fleet_enabled: boolean; devices: DeviceSnapshot[] }>("/api/devices/mock", {
      method: "POST",
      body: JSON.stringify({ enabled }),
    }),
  wirelessAdb: (payload: { host_port?: string; serial?: string; port?: number }) =>
    apiFetch<{ ok: boolean; message: string }>("/api/devices/wireless", {
      method: "POST",
      body: JSON.stringify(payload),
    }),
  deviceSoftware: (serial: string, harnessMode = "app") =>
    apiFetch<SoftwareSnapshot>(
      `/api/devices/${encodeURIComponent(serial)}/software?harness_mode=${harnessMode}`
    ),
  models: () => apiFetch<ModelArtifact[]>("/api/models"),
  registerModel: (model: Partial<ModelArtifact>) =>
    apiFetch<ModelArtifact>("/api/models", { method: "POST", body: JSON.stringify(model) }),
  datasets: () => apiFetch<DatasetRecord[]>("/api/datasets"),
  uploadDataset: (payload: {
    id: string;
    name: string;
    jsonl_content: string;
    validators: string[];
  }) =>
    apiFetch<DatasetRecord>("/api/datasets", { method: "POST", body: JSON.stringify(payload) }),
  sampleManifest: () => apiFetch<{ yaml: string }>("/api/experiments/sample"),
  validateExperiment: (manifestYaml: string) =>
    apiFetch<PreflightResult>("/api/experiments/validate", {
      method: "POST",
      body: JSON.stringify({ manifest_yaml: manifestYaml }),
    }),
  runExperiment: (manifestYaml: string, wait = false) =>
    apiFetch<ExperimentRecord>("/api/experiments/run", {
      method: "POST",
      body: JSON.stringify({ manifest_yaml: manifestYaml, wait }),
    }),
  controlExperiment: (expId: string, action: string, deviceSerial?: string) =>
    apiFetch<{ ok: boolean }>(`/api/experiments/${encodeURIComponent(expId)}/control`, {
      method: "POST",
      body: JSON.stringify({ action, device_serial: deviceSerial }),
    }),
  experiments: () => apiFetch<ExperimentRecord[]>("/api/experiments"),
  runs: (experimentId?: string) =>
    apiFetch<RunRecord[]>(
      experimentId ? `/api/runs?experiment_id=${encodeURIComponent(experimentId)}` : "/api/runs"
    ),
  runDetail: (runId: string) => apiFetch<RunRecord>(`/api/runs/${encodeURIComponent(runId)}`),
  compare: (runIds: string[]) =>
    apiFetch<ComparisonReport>("/api/compare", {
      method: "POST",
      body: JSON.stringify({ run_ids: runIds }),
    }),
  recentEvents: () => apiFetch<LiveEvent[]>("/api/events/recent"),
  exportUrl: (runId: string, format: "markdown" | "json" | "jsonl" | "csv" | "bundle") =>
    `${DAEMON_BASE}/api/runs/${encodeURIComponent(runId)}/export?format=${format}`,
  traceRawUrl: (traceId: string) => `${DAEMON_BASE}/api/traces/${encodeURIComponent(traceId)}/raw`,
};

export function subscribeEvents(onEvent: (ev: LiveEvent) => void): () => void {
  const proto = window.location.protocol === "https:" ? "wss:" : "ws:";
  const wsUrl =
    DAEMON_BASE.startsWith("http")
      ? `${DAEMON_BASE.replace(/^http/, "ws")}/ws/events`
      : `${proto}//${window.location.host}/ws/events`;
  let ws: WebSocket | null = null;
  let closed = false;
  let timer: number | undefined;

  const connect = () => {
    if (closed) return;
    ws = new WebSocket(wsUrl);
    ws.onmessage = (msg) => {
      try {
        onEvent(JSON.parse(msg.data as string) as LiveEvent);
      } catch {
        // Ignore malformed event frames.
      }
    };
    ws.onclose = () => {
      if (!closed) {
        timer = window.setTimeout(connect, 2000);
      }
    };
  };
  connect();

  return () => {
    closed = true;
    if (timer) window.clearTimeout(timer);
    ws?.close();
  };
}

/**
 * Out-of-the-box zero-upload Perfetto UI deep-link using the official
 * https://ui.perfetto.dev PING/PONG window.postMessage protocol.
 * Trace bytes stay strictly local in memory and are never uploaded to a server.
 */
export async function openTraceInPerfettoUi(
  traceId: string,
  title: string,
  visStartSec?: number,
  visEndSec?: number
): Promise<string> {
  const res = await fetch(profilerApi.traceRawUrl(traceId));
  if (!res.ok) {
    throw new Error(`Failed to load trace ${traceId}: ${res.status}`);
  }
  const buffer = await res.arrayBuffer();
  const origin = "https://ui.perfetto.dev";
  const params = new URLSearchParams();
  if (visStartSec !== undefined && visEndSec !== undefined) {
    params.set("visStart", String(visStartSec));
    params.set("visEnd", String(visEndSec));
  }
  const url = params.toString() ? `${origin}/#!/?${params.toString()}` : origin;
  const win = window.open(url, "_blank");
  if (!win) {
    return "Popup blocked by browser. Allow popups or download the trace file directly.";
  }

  return await new Promise<string>((resolve) => {
    let settled = false;
    const pingTimer = window.setInterval(() => {
      try {
        win.postMessage("PING", origin);
      } catch {
        // Window still initializing
      }
    }, 100);

    const onMessage = (evt: MessageEvent) => {
      if (evt.data !== "PONG") return;
      window.clearInterval(pingTimer);
      window.removeEventListener("message", onMessage);
      win.postMessage(
        {
          perfetto: {
            buffer,
            title,
            fileName: `${traceId}.perfetto-trace`,
          },
        },
        origin
      );
      if (!settled) {
        settled = true;
        resolve("Opened local trace in Perfetto UI.");
      }
    };
    window.addEventListener("message", onMessage);

    window.setTimeout(() => {
      if (!settled) {
        settled = true;
        window.clearInterval(pingTimer);
        window.removeEventListener("message", onMessage);
        resolve("Launched Perfetto UI window (trace ready).");
      }
    }, 6000);
  });
}
