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

const RAW_DAEMON_BASE =
  (import.meta.env.VITE_DAEMON_URL as string | undefined) ||
  (window.location.port === "5173" ? "" : "http://127.0.0.1:8765");

const DAEMON_BASE = RAW_DAEMON_BASE.replace(/\/+$/, "");

export const DAEMON_DISPLAY_URL = DAEMON_BASE || window.location.origin;

async function apiFetch<T>(path: string, init?: RequestInit): Promise<T> {
  const headers = new Headers(init?.headers);
  if (init?.body !== undefined && !headers.has("Content-Type")) {
    headers.set("Content-Type", "application/json");
  }
  const res = await fetch(`${DAEMON_BASE}${path}`, {
    ...init,
    headers,
  });
  if (!res.ok) {
    const detail = await res.text();
    throw new Error(`${res.status} ${res.statusText}: ${detail}`);
  }
  return (await res.json()) as T;
}

export const profilerApi = {
  health: (signal?: AbortSignal) => apiFetch<DaemonHealth>("/api/health", { signal }),
  devices: (signal?: AbortSignal) => apiFetch<DeviceSnapshot[]>("/api/devices", { signal }),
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
  deviceSoftware: (serial: string, harnessMode = "app", signal?: AbortSignal) =>
    apiFetch<SoftwareSnapshot>(
      `/api/devices/${encodeURIComponent(serial)}/software?harness_mode=${encodeURIComponent(harnessMode)}`,
      { signal }
    ),
  models: (signal?: AbortSignal) => apiFetch<ModelArtifact[]>("/api/models", { signal }),
  registerModel: (model: Partial<ModelArtifact> & { id: string; label: string }) =>
    apiFetch<ModelArtifact>("/api/models", { method: "POST", body: JSON.stringify(model) }),
  datasets: (signal?: AbortSignal) => apiFetch<DatasetRecord[]>("/api/datasets", { signal }),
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
  experiments: (signal?: AbortSignal) =>
    apiFetch<ExperimentRecord[]>("/api/experiments", { signal }),
  runs: (experimentId?: string, signal?: AbortSignal) =>
    apiFetch<RunRecord[]>(
      experimentId ? `/api/runs?experiment_id=${encodeURIComponent(experimentId)}` : "/api/runs",
      { signal }
    ),
  runDetail: (runId: string, signal?: AbortSignal) =>
    apiFetch<RunRecord>(`/api/runs/${encodeURIComponent(runId)}`, { signal }),
  compare: (runIds: string[], signal?: AbortSignal) =>
    apiFetch<ComparisonReport>("/api/compare", {
      method: "POST",
      body: JSON.stringify({ run_ids: runIds }),
      signal,
    }),
  recentEvents: (signal?: AbortSignal) =>
    apiFetch<LiveEvent[]>("/api/events/recent", { signal }),
  exportUrl: (runId: string, format: "markdown" | "json" | "jsonl" | "csv" | "bundle") =>
    `${DAEMON_BASE}/api/runs/${encodeURIComponent(runId)}/export?format=${encodeURIComponent(format)}`,
  traceRawUrl: (traceId: string) => `${DAEMON_BASE}/api/traces/${encodeURIComponent(traceId)}/raw`,
};

const EXPORT_EXTENSIONS: Record<"markdown" | "json" | "jsonl" | "csv" | "bundle", string> = {
  markdown: "md",
  json: "json",
  jsonl: "jsonl",
  csv: "csv",
  bundle: "mllmrun.zip",
};

/**
 * Download an exported report or bundle via fetch -> Blob -> ObjectURL so
 * cross-origin downloads work reliably inside Tauri WebViews as well as browsers.
 */
export async function downloadRunExport(
  runId: string,
  format: "markdown" | "json" | "jsonl" | "csv" | "bundle"
): Promise<void> {
  const res = await fetch(profilerApi.exportUrl(runId, format));
  if (!res.ok) {
    const detail = await res.text();
    throw new Error(`Export failed (${res.status}): ${detail}`);
  }
  const blob = await res.blob();
  const objUrl = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = objUrl;
  a.download = `${runId}.${EXPORT_EXTENSIONS[format]}`;
  document.body.appendChild(a);
  a.click();
  a.remove();
  window.setTimeout(() => URL.revokeObjectURL(objUrl), 5000);
}

export interface SubscribeEventsOptions {
  onOpen?: () => void;
}

export function subscribeEvents(
  onEvent: (ev: LiveEvent) => void,
  options?: SubscribeEventsOptions
): () => void {
  const proto = window.location.protocol === "https:" ? "wss:" : "ws:";
  const baseWsUrl = DAEMON_BASE.startsWith("http")
    ? `${DAEMON_BASE.replace(/^http/, "ws")}/ws/events`
    : `${proto}//${window.location.host}/ws/events`;
  let ws: WebSocket | null = null;
  let closed = false;
  let reconnectTimer: number | undefined;
  let keepaliveTimer: number | undefined;
  let backoffMs = 1000;
  let lastSeq = 0;

  const clearKeepalive = () => {
    if (keepaliveTimer !== undefined) {
      window.clearInterval(keepaliveTimer);
      keepaliveTimer = undefined;
    }
  };

  const connect = () => {
    if (closed) return;
    const url = lastSeq > 0 ? `${baseWsUrl}?since_seq=${lastSeq}` : baseWsUrl;
    ws = new WebSocket(url);
    ws.onopen = () => {
      backoffMs = 1000;
      clearKeepalive();
      keepaliveTimer = window.setInterval(() => {
        if (ws && ws.readyState === 1) {
          try {
            ws.send("ping");
          } catch {
            // Socket closing
          }
        }
      }, 20_000);
      options?.onOpen?.();
    };
    ws.onmessage = (msg) => {
      try {
        const parsed = JSON.parse(msg.data as string) as LiveEvent;
        if (!parsed || typeof parsed !== "object") return;
        if (parsed.type === "ping") {
          if (ws && ws.readyState === 1) {
            try {
              ws.send("pong");
            } catch {
              // Ignore send error on closing socket
            }
          }
          return;
        }
        if (parsed.type === "pong") return;
        if (typeof parsed.seq === "number" && Number.isFinite(parsed.seq)) {
          if (parsed.seq <= lastSeq) return;
          lastSeq = parsed.seq;
        }
        onEvent(parsed);
      } catch {
        // Ignore malformed event frames.
      }
    };
    ws.onclose = () => {
      clearKeepalive();
      if (!closed) {
        const delay = backoffMs;
        backoffMs = Math.min(15_000, backoffMs * 2);
        reconnectTimer = window.setTimeout(connect, delay);
      }
    };
  };
  connect();

  return () => {
    closed = true;
    clearKeepalive();
    if (reconnectTimer !== undefined) window.clearTimeout(reconnectTimer);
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
  if (
    visStartSec !== undefined &&
    visEndSec !== undefined &&
    Number.isFinite(visStartSec) &&
    Number.isFinite(visEndSec)
  ) {
    params.set("visStart", String(visStartSec));
    params.set("visEnd", String(visEndSec));
  }
  const url = params.toString() ? `${origin}/#!/?${params.toString()}` : origin;
  const win = window.open(url, "_blank");
  if (!win) {
    throw new Error(
      "Popup blocked by browser. Allow popups or download the trace bundle directly."
    );
  }

  return await new Promise<string>((resolve, reject) => {
    let settled = false;
    let pingTimer: number | undefined;
    let timeoutTimer: number | undefined;

    const cleanup = () => {
      if (pingTimer !== undefined) window.clearInterval(pingTimer);
      if (timeoutTimer !== undefined) window.clearTimeout(timeoutTimer);
      window.removeEventListener("message", onMessage);
    };

    const onMessage = (evt: MessageEvent) => {
      if (evt.origin !== origin) return;
      if (evt.source && evt.source !== win) return;
      if (evt.data !== "PONG") return;
      cleanup();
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

    pingTimer = window.setInterval(() => {
      if (win.closed) {
        if (!settled) {
          settled = true;
          cleanup();
          reject(new Error("Perfetto UI tab was closed before trace transfer completed."));
        }
        return;
      }
      try {
        win.postMessage("PING", origin);
      } catch {
        // Window still initializing
      }
    }, 100);

    timeoutTimer = window.setTimeout(() => {
      if (!settled) {
        settled = true;
        cleanup();
        reject(
          new Error(
            "Timed out waiting for Perfetto UI handshake (15s). Check network connectivity to ui.perfetto.dev or export the bundle locally."
          )
        );
      }
    }, 15_000);
  });
}
