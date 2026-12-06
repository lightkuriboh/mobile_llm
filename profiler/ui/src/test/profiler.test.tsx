import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { App } from "../App";
import { openTraceInPerfettoUi, profilerApi, subscribeEvents } from "../api/client";
import { DeviceInspectorDrawer } from "../components/DeviceInspectorDrawer";
import { MultiTrackChart } from "../components/MultiTrackChart";
import { SortableTable } from "../components/SortableTable";
import type {
  ComparisonReport,
  DaemonHealth,
  DatasetRecord,
  DeviceSnapshot,
  ExperimentRecord,
  ItemExecution,
  ModelArtifact,
  RunRecord,
  SoftwareSnapshot,
} from "../types/profiler";
import { CatalogView } from "../views/CatalogView";
import { CompareView } from "../views/CompareView";
import { FleetView } from "../views/FleetView";
import { LiveMonitorView } from "../views/LiveMonitorView";
import { MatrixBuilderView } from "../views/MatrixBuilderView";
import { ReportView } from "../views/ReportView";

const mockHealth: DaemonHealth = {
  status: "ok",
  version: "0.1.0",
  home_dir: "/tmp/mllm",
  adb_available: true,
  trace_processor_available: true,
  mock_fleet_enabled: true,
  supported_harnesses: ["app", "native_cli"],
  planned_platforms: [{ platform: "ios", phase: "Phase 3", stack: "devicectl + xctrace" }],
  planned_p1_evaluators: [
    {
      id: "llm_judge",
      name: "LLM-as-a-Judge",
      status: "planned_p1",
      description: "Rubric judge scoring",
    },
  ],
};

const mockDevices: DeviceSnapshot[] = [
  {
    id: "dev_1",
    platform: "android",
    serial: "mock-pixel-10-pro",
    alias: "Pixel 10 Pro",
    tags: ["flagship"],
    transport: "usb",
    state: "idle",
    manufacturer: "Google",
    model: "Google Pixel 10 Pro",
    codename: "mustang",
    soc: "Google Tensor G5",
    abis: ["arm64-v8a"],
    cpu_cores: 8,
    cpu_clusters: [{ name: "Prime", cores: 1, min_mhz: 1050, max_mhz: 3780, cur_mhz: 2900 }],
    cpu_isa: ["asimddp", "i8mm"],
    gpu_renderer: "PowerVR DXT",
    vulkan_version: "1.3.285",
    vulkan_extensions: ["shaderFloat16"],
    npu_info: "Google Tensor EdgeTPU",
    is_google_pixel: true,
    pixel_tpu_detected: true,
    total_ram_mb: 15680,
    avail_ram_mb: 10200,
    swap_total_mb: 4096,
    storage_free_mb: 120000,
    battery_level_pct: 88,
    battery_temp_c: 32.1,
    charging_state: "DISCHARGING",
    usb_powered: false,
    thermal_status: "NONE",
    thermal_zones: { battery: 32.1 },
    power_rails: ["VDD_CPU", "VDD_TPU"],
    is_emulator: false,
    captured_at: "2026-12-06T00:00:00Z",
  },
  {
    id: "dev_2",
    platform: "android",
    serial: "mock-budget-6gb",
    alias: "Budget 6GB",
    tags: ["budget"],
    transport: "mock",
    state: "cooling_down",
    manufacturer: "Xiaomi",
    model: "Redmi Note 14",
    codename: "malachite",
    soc: "Dimensity 7300",
    abis: ["arm64-v8a"],
    cpu_cores: 8,
    cpu_clusters: [],
    cpu_isa: [],
    gpu_renderer: "Mali-G615",
    vulkan_version: "1.3.261",
    vulkan_extensions: [],
    npu_info: "MediaTek APU",
    is_google_pixel: false,
    pixel_tpu_detected: false,
    total_ram_mb: 5780,
    avail_ram_mb: 2900,
    swap_total_mb: 2048,
    storage_free_mb: 24000,
    battery_level_pct: 64,
    battery_temp_c: 40.5,
    charging_state: "CHARGING",
    usb_powered: true,
    thermal_status: "MODERATE",
    thermal_zones: {},
    power_rails: [],
    is_emulator: false,
    captured_at: "2026-12-06T00:00:00Z",
  },
];

const mockSoftware: SoftwareSnapshot = {
  id: "sw_1",
  platform: "android",
  os_version: "Android 16",
  sdk_int: 36,
  build_fingerprint: "google/mustang/release-keys",
  security_patch: "2026-11-05",
  kernel_version: "6.6.48",
  selinux_mode: "Enforcing",
  rooted: false,
  harness_mode: "app",
  harness_version: "0.1.0",
  engine_versions: { llama_cpp: "llamadart 0.23.1" },
  attestation_report: {
    securityLevel: "STRONGBOX",
    verifiedBootState: "VERIFIED",
    deviceLocked: true,
  },
  captured_at: "2026-12-06T00:00:00Z",
};

const mockModels: ModelArtifact[] = [
  {
    id: "e4bQ4",
    label: "Gemma 4 E4B · Q4_K_P",
    family: "gemma4",
    format: "gguf",
    engine: "llama_cpp",
    quant: "Q4_K_P",
    params_b: 4.5,
    bytes: 5_369_246_688,
    sha256: "05146429870f4ec4c168",
    local_path: "",
    supports_mtp: false,
    supports_npu: false,
    supports_gpu: true,
    supports_lora: true,
    embedded_vision: false,
    embedded_audio: false,
  },
  {
    id: "e4bLite",
    label: "Gemma 4 E4B-IT · LiteRT",
    family: "gemma4",
    format: "litertlm",
    engine: "litert_lm",
    quant: "INT4",
    params_b: 4.5,
    bytes: 3_659_530_240,
    sha256: "0b2a8980ce155fd97673",
    local_path: "",
    supports_mtp: true,
    supports_npu: true,
    supports_gpu: true,
    supports_lora: true,
    embedded_vision: true,
    embedded_audio: true,
  },
];

const mockDatasets: DatasetRecord[] = [
  {
    id: "starter_text_throughput",
    name: "Starter Text Throughput",
    path: "/tmp/starter.jsonl",
    sha256: "abcdef1234567890",
    item_count: 4,
    categories: ["throughput_kv"],
    validators: ["expected_contains"],
    items: [{ id: "kv_turn_pair", category: "throughput_kv", prompt: "Explain KV cache" }],
  },
];

const mockItem: ItemExecution = {
  id: "itm_1",
  dataset_item_id: "kv_turn_pair",
  turn_index: 0,
  iteration: 1,
  is_warmup: false,
  status: "complete",
  prompt_preview: "Explain KV caching",
  output_text: '{"topic":"kv","quantized":true}',
  error_message: null,
  logcat_tail: null,
  metrics: {
    backend: "vulkan",
    load_ms: 420,
    prefill_ms: 180,
    prefill_tps: 240,
    ttft_ms: 210,
    engine_ttft_ms: 190,
    decode_ms: 1500,
    elapsed_ms: 2130,
    tokens_per_second: 32.5,
    itl_mean_ms: 30.8,
    itl_p50_ms: 30.1,
    itl_p95_ms: 35.4,
    itl_p99_ms: 42.2,
    input_tokens: 64,
    cached_prompt_tokens: 32,
    kv_hit_pct: 50,
    output_tokens: 48,
    speculative_mode: "off",
    acceptance_rate_pct: null,
    peak_rss_mb: 2400,
    peak_pss_mb: 2290,
    peak_temp_c: 34.8,
    thermal_status: "NONE",
    avg_power_w: 4.5,
    energy_mj_per_tok: 140.2,
  },
  token_timestamps_ms: [210, 240, 272, 305, 355],
  health_samples: [
    {
      t_ms: 0,
      app_rss_mb: 1900,
      peak_rss_mb: 2400,
      app_pss_mb: 1820,
      vulkan_mem_mb: 600,
      device_used_ram_mb: 5200,
      device_avail_ram_mb: 10480,
      device_total_ram_mb: 15680,
      cpu_percent: 45,
      cpu_cluster_mhz: { Prime: 2800 },
      gpu_percent: 72,
      gpu_mhz: 900,
      tpu_percent: 65,
      is_google_pixel: true,
      pixel_tpu_detected: true,
      thermal_status: "NONE",
      battery_temp_c: 32.1,
      soc_temp_c: 38.2,
      power_w: 4.2,
    },
    {
      t_ms: 1000,
      app_rss_mb: 2400,
      peak_rss_mb: 2400,
      app_pss_mb: 2290,
      vulkan_mem_mb: 740,
      device_used_ram_mb: 5700,
      device_avail_ram_mb: 9980,
      device_total_ram_mb: 15680,
      cpu_percent: 58,
      cpu_cluster_mhz: { Prime: 2900 },
      gpu_percent: 81,
      gpu_mhz: 940,
      tpu_percent: 78,
      is_google_pixel: true,
      pixel_tpu_detected: true,
      thermal_status: "NONE",
      battery_temp_c: 34.8,
      soc_temp_c: 41.0,
      power_w: 4.8,
    },
  ],
  evaluations: [{ evaluator_type: "validator_p0", metric_name: "valid_json", passed: true, score: 1, detail: "JSON: VALID" }],
  trace: {
    id: "trc_1",
    format: "perfetto",
    preset: "standard",
    file_path: "/tmp/trc_1.perfetto-trace",
    compressed_bytes: 1024,
    duration_ms: 2130,
    phase_markers: [
      { name: "mllm_model_load", start_ms: 0, end_ms: 420 },
      { name: "mllm_prefill", start_ms: 420, end_ms: 600 },
      { name: "mllm_decode_loop", start_ms: 630, end_ms: 2130 },
    ],
    extracted_sql_metrics: {},
  },
  started_at: "2026-12-06T00:00:00Z",
};

const makeRun = (id: string, mode: "app" | "native_cli", tps: number): RunRecord => ({
  id,
  experiment_id: "exp_1",
  cell_label: `Pixel 10 Pro · Gemma 4 E4B (${mode})`,
  status: "complete",
  device_snapshot: mockDevices[0],
  software_snapshot: { ...mockSoftware, harness_mode: mode },
  model_artifact: mockModels[0],
  dataset_id: "starter_text_throughput",
  dataset_name: "Starter Text Throughput",
  dataset_sha256: "abcdef1234567890",
  config: {
    name: `${mode}_vulkan`,
    harness: { mode, flags: {} },
    engine: "llama_cpp",
    backend: "vulkan",
    context_window: 2048,
    max_output_tokens: 96,
    threads: 4,
    kv_cache_type: "q8_0",
    flash_attention: true,
    temperature: 0,
    seed: 42,
    speculative_mode: "off",
    json_mode: false,
    perfetto: { preset: "standard", retention: "first_and_anomalies" },
    execution: { warmups: 1, repeats: 2, reset_mode: "reset_kv_session" },
  },
  actual_backend: "vulkan",
  summary_stats: {
    tokens_per_second: { count: 4, mean: tps, std: 0.8, cv_pct: 2.4, min: tps - 1, p50: tps, p90: tps + 0.5, p95: tps + 0.8, p99: tps + 1, max: tps + 1 },
    ttft_ms: { count: 4, mean: mode === "app" ? 210 : 185, std: 10, cv_pct: 4.8, min: 175, p50: 200, p90: 220, p95: 225, p99: 230, max: 230 },
    itl_p95_ms: { count: 4, mean: 35.4, std: 2, cv_pct: 5.6, min: 32, p50: 35, p90: 37, p95: 38, p99: 39, max: 39 },
    itl_p99_ms: { count: 4, mean: 42.2, std: 3, cv_pct: 7.1, min: 38, p50: 42, p90: 45, p95: 46, p99: 47, max: 47 },
    peak_rss_mb: { count: 4, mean: mode === "app" ? 2400 : 2250, std: 12, cv_pct: 0.5, min: 2240, p50: 2390, p90: 2410, p95: 2415, p99: 2420, max: 2420 },
    peak_pss_mb: { count: 4, mean: 2290, std: 10, cv_pct: 0.4, min: 2280, p50: 2290, p90: 2300, p95: 2305, p99: 2310, max: 2310 },
    peak_temp_c: { count: 4, mean: 34.8, std: 0.4, cv_pct: 1.1, min: 34.2, p50: 34.8, p90: 35.1, p95: 35.2, p99: 35.3, max: 35.3 },
    energy_mj_per_tok: { count: 4, mean: 140.2, std: 5, cv_pct: 3.5, min: 135, p50: 140, p90: 145, p95: 146, p99: 147, max: 147 },
  },
  drift_warnings: ["Device was USB-powered during run"],
  validation_pass_rate_pct: 100,
  started_at: "2026-12-06T00:00:00Z",
  finished_at: "2026-12-06T00:01:00Z",
  items: [mockItem],
});

const mockRuns: RunRecord[] = [makeRun("run_app", "app", 32.5), makeRun("run_nat", "native_cli", 35.1)];

const mockExperiments: ExperimentRecord[] = [
  {
    id: "exp_1",
    name: "fleet_sweep",
    description: "",
    status: "running",
    matrix_yaml: "experiment:\n  name: fleet_sweep\n",
    created_at: "2026-12-06T00:00:00Z",
    finished_at: null,
    run_ids: ["run_app", "run_nat"],
  },
];

const mockCompare: ComparisonReport = {
  baseline_run_id: "run_app",
  run_ids: ["run_app", "run_nat"],
  provenance_diffs: [
    { field: "Harness Mode", differs: true, values: { run_app: "app", run_nat: "native_cli" } },
    { field: "Device", differs: false, values: { run_app: "Pixel 10 Pro", run_nat: "Pixel 10 Pro" } },
  ],
  metric_table: {
    tokens_per_second: {
      run_app: mockRuns[0].summary_stats.tokens_per_second,
      run_nat: mockRuns[1].summary_stats.tokens_per_second,
    },
    ttft_ms: {
      run_app: mockRuns[0].summary_stats.ttft_ms,
      run_nat: mockRuns[1].summary_stats.ttft_ms,
    },
  },
  deltas_vs_baseline: {
    run_nat: [
      {
        metric: "tokens_per_second",
        baseline_mean: 32.5,
        candidate_mean: 35.1,
        delta_pct: 8.0,
        ratio: 1.08,
        p_value: 0.012,
        significant: true,
        verdict: "improved",
      },
      {
        metric: "ttft_ms",
        baseline_mean: 210,
        candidate_mean: 185,
        delta_pct: -11.9,
        ratio: 0.881,
        p_value: 0.02,
        significant: true,
        verdict: "improved",
      },
    ],
  },
  pareto_points: [
    {
      run_id: "run_app",
      label: "App",
      device: "Pixel 10 Pro",
      harness_mode: "app",
      engine: "llama_cpp",
      backend: "vulkan",
      tokens_per_second: 32.5,
      ttft_ms: 210,
      peak_rss_mb: 2400,
      energy_mj_per_tok: 140.2,
    },
    {
      run_id: "run_nat",
      label: "Native",
      device: "Pixel 10 Pro",
      harness_mode: "native_cli",
      engine: "llama_cpp",
      backend: "vulkan",
      tokens_per_second: 35.1,
      ttft_ms: 185,
      peak_rss_mb: 2250,
      energy_mj_per_tok: 128.4,
    },
  ],
};

class FakeWebSocket {
  static instances: FakeWebSocket[] = [];
  onmessage: ((ev: { data: string }) => void) | null = null;
  onclose: (() => void) | null = null;
  close = vi.fn();
  constructor(public url: string) {
    FakeWebSocket.instances.push(this);
  }
}

beforeEach(() => {
  FakeWebSocket.instances = [];
  vi.stubGlobal("WebSocket", FakeWebSocket);
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = String(input);
      const okJson = (data: unknown) =>
        ({
          ok: true,
          status: 200,
          statusText: "OK",
          json: async () => data,
          text: async () => JSON.stringify(data),
          arrayBuffer: async () => new Uint8Array([10, 20, 30]).buffer,
        }) as Response;

      if (url.endsWith("/api/health")) return okJson(mockHealth);
      if (url.endsWith("/api/devices")) return okJson(mockDevices);
      if (url.endsWith("/api/devices/mock")) return okJson({ mock_fleet_enabled: false, devices: [] });
      if (url.endsWith("/api/devices/wireless")) return okJson({ ok: true, message: "Connected" });
      if (url.includes("/software")) return okJson(mockSoftware);
      if (url.endsWith("/api/models")) return okJson(mockModels);
      if (url.endsWith("/api/datasets") && init?.method === "POST") {
        return okJson({ ...mockDatasets[0], id: "custom_suite", name: "Custom Suite" });
      }
      if (url.endsWith("/api/datasets")) return okJson(mockDatasets);
      if (url.endsWith("/api/experiments/sample")) return okJson({ yaml: "experiment:\n  name: sample\n" });
      if (url.endsWith("/api/experiments/validate")) {
        return okJson({
          valid: true,
          total_cells: 2,
          issues: [{ severity: "warning", device: "mock-budget-6gb", cell_label: "Budget", code: "OOM_RISK", message: "High RAM" }],
        });
      }
      if (url.endsWith("/api/experiments/run")) return okJson(mockExperiments[0]);
      if (url.includes("/control")) return okJson({ ok: true });
      if (url.endsWith("/api/experiments")) return okJson(mockExperiments);
      if (url.endsWith("/api/runs")) return okJson(mockRuns);
      if (url.includes("/api/runs/run_")) return okJson(mockRuns[0]);
      if (url.endsWith("/api/compare")) return okJson(mockCompare);
      if (url.endsWith("/api/events/recent")) {
        return okJson([
          { type: "run_completed", timestamp: "2026-12-06T12:00:00Z", device: "mock-pixel-10-pro", tps: 32.5, ttft_ms: 210, status: "complete" },
        ]);
      }
      if (url.includes("/raw")) return okJson({});
      return { ok: false, status: 404, statusText: "Not Found", text: async () => "missing" } as Response;
    })
  );
});

afterEach(() => {
  vi.restoreAllMocks();
});

describe("API Client & Perfetto Deep-Link", () => {
  it("covers REST helpers, WebSocket events, and Perfetto postMessage handshake", async () => {
    expect((await profilerApi.health()).status).toBe("ok");
    await profilerApi.registerModel({ id: "m1", label: "M1" });
    expect(profilerApi.exportUrl("run_1", "bundle")).toContain("format=bundle");

    const received: unknown[] = [];
    const unsub = subscribeEvents((ev) => received.push(ev));
    FakeWebSocket.instances[0].onmessage?.({ data: JSON.stringify({ type: "ping", timestamp: "t" }) });
    FakeWebSocket.instances[0].onmessage?.({ data: "bad-json" });
    expect(received).toHaveLength(1);
    unsub();

    const posted: unknown[] = [];
    vi.stubGlobal(
      "open",
      vi.fn(() => ({
        postMessage: (msg: unknown) => {
          posted.push(msg);
          if (msg === "PING") {
            window.dispatchEvent(new MessageEvent("message", { data: "PONG" }));
          }
        },
      }))
    );
    const msg = await openTraceInPerfettoUi("trc_1", "Test Trace", 1.0, 2.0);
    expect(msg).toContain("Perfetto UI");
    expect(posted.length).toBeGreaterThanOrEqual(2);

    // Popup blocked path
    vi.stubGlobal("open", vi.fn(() => null));
    expect(await openTraceInPerfettoUi("trc_1", "Blocked")).toContain("Popup blocked");
  });
});

describe("Shared Components", () => {
  it("SortableTable sorts ascending/descending and announces status", () => {
    const onRow = vi.fn();
    render(
      <SortableTable
        caption="Metrics"
        rows={[
          { name: "Beta", val: 20 },
          { name: "Alpha", val: 10 },
        ]}
        rowKey={(r) => r.name}
        onRowClick={onRow}
        columns={[
          { key: "name", label: "Name", sortValue: (r) => r.name, render: (r) => r.name },
          { key: "val", label: "Value", numeric: true, sortValue: (r) => r.val, render: (r) => r.val },
        ]}
      />
    );
    const valBtn = screen.getByRole("button", { name: /Value/i });
    fireEvent.click(valBtn);
    expect(screen.getByRole("status")).toHaveTextContent("Sorted by Value, ascending");
    fireEvent.click(valBtn);
    expect(screen.getByRole("status")).toHaveTextContent("Sorted by Value, descending");
    fireEvent.click(screen.getByText("Alpha"));
    expect(onRow).toHaveBeenCalled();
  });

  it("DeviceInspectorDrawer opens modal and displays HW/SW snapshot", async () => {
    const onClose = vi.fn();
    render(<DeviceInspectorDrawer device={mockDevices[0]} onClose={onClose} />);
    await waitFor(() => expect(screen.getByText(/Android 16/)).toBeInTheDocument());
    expect(screen.getByText(/Google Tensor G5/)).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Close" }));
    expect(onClose).toHaveBeenCalled();
  });

  it("MultiTrackChart renders synchronized tracks, hover crosshair, and Perfetto slices", () => {
    const onOpen = vi.fn();
    const { container } = render(<MultiTrackChart item={mockItem} onOpenPerfetto={onOpen} />);
    const svg = container.querySelector("svg")!;
    fireEvent.mouseMove(svg, { clientX: 120 });
    fireEvent.mouseLeave(svg);
    fireEvent.click(screen.getByRole("button", { name: /Open Full Trace in Perfetto UI/i }));
    expect(onOpen).toHaveBeenCalledWith("trc_1");
    fireEvent.click(screen.getByRole("button", { name: "prefill" }));
    expect(onOpen).toHaveBeenCalledWith("trc_1", 1.42, 1.6);
  });
});

describe("Views & Full Workbench App", () => {
  it("FleetView handles empty state, populated devices, wireless dialog, and mock toggle", async () => {
    const onRefresh = vi.fn();
    const { rerender } = render(<FleetView devices={[]} health={mockHealth} onRefresh={onRefresh} />);
    expect(screen.getByText(/No Android devices detected/)).toBeInTheDocument();

    rerender(<FleetView devices={mockDevices} health={mockHealth} onRefresh={onRefresh} />);
    fireEvent.click(screen.getByRole("button", { name: /Switch to Wi-Fi ADB/i }));
    await waitFor(() => expect(screen.getByText(/Connected/)).toBeInTheDocument());
    fireEvent.click(screen.getByRole("button", { name: "+ Wireless ADB" }));
    fireEvent.change(screen.getByLabelText("Device IP : Port"), { target: { value: "10.0.0.5:5555" } });
    fireEvent.click(screen.getByRole("button", { name: "Connect" }));
    await waitFor(() => expect(onRefresh).toHaveBeenCalled());
  });

  it("CatalogView renders models, datasets, P1 roadmap, and uploads JSONL", async () => {
    const onRefresh = vi.fn();
    render(
      <CatalogView models={mockModels} datasets={mockDatasets} health={mockHealth} onRefresh={onRefresh} />
    );
    expect(screen.getByText("LLM-as-a-Judge")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Save Dataset Snapshot" }));
    await waitFor(() => expect(screen.getByText(/Registered dataset/)).toBeInTheDocument());
  });

  it("MatrixBuilderView builds visual grid, switches to YAML, validates, and launches", async () => {
    const onLaunched = vi.fn();
    render(
      <MatrixBuilderView
        devices={mockDevices}
        models={mockModels}
        datasets={mockDatasets}
        onLaunched={onLaunched}
      />
    );
    fireEvent.change(screen.getByLabelText("Harness mode for app_llama_vulkan_q8kv"), {
      target: { value: "native_cli" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Run Preflight Checks" }));
    await waitFor(() => expect(screen.getByText(/Preflight PASSED/)).toBeInTheDocument());

    fireEvent.click(screen.getByRole("tab", { name: "Declarative YAML Spec" }));
    fireEvent.click(screen.getByRole("button", { name: "Load Sample Multi-Phone YAML" }));
    await waitFor(() => expect(screen.getByLabelText("Experiment YAML manifest")).toHaveValue("experiment:\n  name: sample\n"));

    fireEvent.click(screen.getByRole("button", { name: /Launch Fleet Experiment/i }));
    await waitFor(() => expect(onLaunched).toHaveBeenCalledWith("exp_1"));
  });

  it("LiveMonitorView, ReportView, and CompareView render reports, controls, and Pareto plots", async () => {
    const onInspect = vi.fn();
    const onRefresh = vi.fn();
    render(
      <LiveMonitorView
        experiments={mockExperiments}
        runs={mockRuns}
        events={[{ type: "item_completed", timestamp: "2026-12-06T12:00:00Z", device: "mock-pixel-10-pro", tps: 32.5 }]}
        onInspectRun={onInspect}
        onRefresh={onRefresh}
      />
    );
    fireEvent.click(screen.getByRole("button", { name: "Pause All" }));
    fireEvent.click(screen.getAllByRole("button", { name: "Report" })[0]);
    expect(onInspect).toHaveBeenCalledWith("run_app");

    render(<ReportView runs={mockRuns} selectedRunId="run_app" onSelectRun={vi.fn()} />);
    await waitFor(() => expect(screen.getByText(/Provenance Snapshot/)).toBeInTheDocument());
    expect(screen.getByText(/Device was USB-powered/)).toBeInTheDocument();

    render(<CompareView runs={mockRuns} />);
    await waitFor(() => expect(screen.getByText(/Provenance & Configuration Diff Matrix/)).toBeInTheDocument());
    fireEvent.click(screen.getByRole("button", { name: /Energy \(mJ\/tok\)/i }));
    expect(screen.getByText(/Energy per Token/)).toBeInTheDocument();
  });

  it("App workbench navigates across all 6 screens and toggles theme", async () => {
    render(<App />);
    await waitFor(() => expect(screen.getByText("Device Fleet")).toBeInTheDocument());

    fireEvent.click(screen.getByRole("button", { name: /Theme:/i }));
    expect(document.documentElement.getAttribute("data-theme")).toBe("light");

    fireEvent.click(screen.getByRole("button", { name: /Models & Datasets/i }));
    expect(screen.getByText("Models & Datasets Registry")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: /Matrix Builder/i }));
    expect(screen.getByText(/Phone × Run-Config Experiment Matrix/)).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: /Live Monitor/i }));
    expect(screen.getByText("Live Multi-Phone Monitor")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: /Run Reports & Traces/i }));
    await waitFor(() => expect(screen.getByText(/Run Report & Perfetto Trace Explorer/)).toBeInTheDocument());

    fireEvent.click(screen.getByRole("button", { name: /Compare Lab/i }));
    expect(screen.getByText(/Cross-Device & App-vs-Native Comparison Lab/)).toBeInTheDocument();
  });
});

describe("Targeted UI Coverage Additions (90%+ Gate)", () => {
  it("ReportView covers empty state, selectors, sorting, Perfetto deep-link & dismiss", async () => {
    const onSelect = vi.fn();
    const { rerender } = render(
      <ReportView runs={[]} selectedRunId={null} onSelectRun={onSelect} />
    );
    expect(screen.getByText(/No profiling runs recorded yet/)).toBeInTheDocument();

    vi.stubGlobal("open", vi.fn(() => null));
    rerender(<ReportView runs={mockRuns} selectedRunId="run_app" onSelectRun={onSelect} />);
    await waitFor(() => expect(screen.getByText(/Provenance Snapshot/)).toBeInTheDocument());

    fireEvent.change(screen.getByLabelText("Select recorded run"), {
      target: { value: "run_nat" },
    });
    expect(onSelect).toHaveBeenCalledWith("run_nat");

    fireEvent.change(screen.getByLabelText("Select item timeline"), { target: { value: "0" } });
    fireEvent.click(screen.getByRole("button", { name: /Perfetto ↗/i }));
    await waitFor(() => expect(screen.getByText(/Popup blocked/)).toBeInTheDocument());
    fireEvent.click(screen.getByRole("button", { name: "Dismiss" }));

    // Exercise sortable columns in both summary and per-item tables
    for (const col of ["Metric", "Mean", "P50", "P95", "TTFT (ms)", "Decode (tok/s)", "KV Hit", "Peak RSS"]) {
      fireEvent.click(screen.getByRole("button", { name: new RegExp(col.replace(/[()]/g, "\\$&"), "i") }));
    }
    fireEvent.click(screen.getByText("kv_turn_pair"));
  });

  it("FleetView, CatalogView, MatrixBuilderView, LiveMonitorView, CompareView & App cover remaining branches", async () => {
    const onRefresh = vi.fn();
    // FleetView mock toggle, inspector drawer open, dismiss banner, cancel wireless dialog
    const { unmount: unmountFleet } = render(
      <FleetView devices={mockDevices} health={mockHealth} onRefresh={onRefresh} />
    );
    fireEvent.click(screen.getByRole("button", { name: /Mock 3-Phone Lab/i }));
    await waitFor(() => expect(onRefresh).toHaveBeenCalled());
    fireEvent.click(screen.getAllByRole("button", { name: "Inspect HW / SW" })[0]);
    await waitFor(() => expect(screen.getByText(/Compute & Related Hardware/)).toBeInTheDocument());
    fireEvent.click(screen.getAllByRole("button", { name: "Close" })[0]);
    fireEvent.click(screen.getByRole("button", { name: "+ Wireless ADB" }));
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
    unmountFleet();

    // CatalogView input edits, table sorting, and upload error path
    const { unmount: unmountCat } = render(
      <CatalogView models={mockModels} datasets={mockDatasets} health={mockHealth} onRefresh={onRefresh} />
    );
    fireEvent.change(screen.getByLabelText("Dataset ID"), { target: { value: "ds_err" } });
    fireEvent.change(screen.getByLabelText("Display Name"), { target: { value: "Err DS" } });
    fireEvent.change(screen.getByLabelText(/JSONL Records/), { target: { value: "{}" } });
    for (const col of ["Model", "Engine / Format", "Quant", "Size (GiB)"]) {
      fireEvent.click(screen.getByRole("button", { name: new RegExp(col.replace(/[()]/g, "\\$&"), "i") }));
    }
    vi.spyOn(profilerApi, "uploadDataset").mockRejectedValueOnce(new Error("400 Bad JSONL"));
    fireEvent.click(screen.getByRole("button", { name: "Save Dataset Snapshot" }));
    await waitFor(() => expect(screen.getByText(/400 Bad JSONL/)).toBeInTheDocument());
    unmountCat();

    // MatrixBuilderView form controls, grid select, and YAML regenerate
    const { unmount: unmountMat } = render(
      <MatrixBuilderView
        devices={mockDevices}
        models={mockModels}
        datasets={mockDatasets}
        onLaunched={vi.fn()}
      />
    );
    fireEvent.change(screen.getByLabelText("Experiment Name"), { target: { value: "custom_exp" } });
    fireEvent.change(screen.getByLabelText("Input Dataset"), {
      target: { value: "starter_text_throughput" },
    });
    fireEvent.change(screen.getByLabelText(/Cooldown Target/), { target: { value: "35" } });
    fireEvent.click(screen.getByLabelText(/Thermal cooldown gate/));
    fireEvent.click(screen.getByLabelText(/Toggle Airplane Mode/));
    fireEvent.change(screen.getByLabelText("Backend for app_llama_vulkan_q8kv"), {
      target: { value: "cpu" },
    });
    fireEvent.change(screen.getByLabelText("KV cache for app_llama_vulkan_q8kv"), {
      target: { value: "q4_0" },
    });
    fireEvent.change(screen.getByLabelText("Perfetto preset for app_llama_vulkan_q8kv"), {
      target: { value: "power_rails" },
    });
    fireEvent.change(screen.getByLabelText("Model for Pixel 10 Pro app_llama_vulkan_q8kv"), {
      target: { value: "e4bLite" },
    });
    fireEvent.click(screen.getByRole("tab", { name: "Declarative YAML Spec" }));
    fireEvent.click(screen.getByRole("button", { name: "Regenerate from Visual Grid" }));
    fireEvent.change(screen.getByLabelText("Experiment YAML manifest"), {
      target: { value: "experiment:\n  name: edited\n" },
    });
    unmountMat();

    // LiveMonitorView empty & paused states
    const { rerender: rerenderMon, unmount: unmountMon } = render(
      <LiveMonitorView experiments={[]} runs={[]} events={[]} onInspectRun={vi.fn()} onRefresh={onRefresh} />
    );
    expect(screen.getByText(/No experiments launched yet/)).toBeInTheDocument();
    rerenderMon(
      <LiveMonitorView
        experiments={[{ ...mockExperiments[0], status: "paused" }]}
        runs={mockRuns}
        events={[]}
        onInspectRun={vi.fn()}
        onRefresh={onRefresh}
      />
    );
    fireEvent.click(screen.getByRole("button", { name: "Resume" }));
    unmountMon();

    // CompareView < 2 runs & run chip toggle
    const { rerender: rerenderCmp, unmount: unmountCmp } = render(
      <CompareView runs={[mockRuns[0]]} />
    );
    expect(screen.getByText(/Run at least 2 completed/)).toBeInTheDocument();
    rerenderCmp(<CompareView runs={mockRuns} />);
    await waitFor(() => expect(screen.getByText(/Pareto Frontier/)).toBeInTheDocument());
    fireEvent.click(screen.getByRole("button", { name: /Peak RSS \(MB\)/i }));
    fireEvent.click(screen.getByRole("button", { name: /\[BASE\]/i }));
    unmountCmp();

    // App WebSocket event broadcast & daemon error banner
    vi.spyOn(profilerApi, "health").mockRejectedValueOnce(new Error("ECONNREFUSED"));
    const { unmount: unmountApp } = render(<App />);
    await waitFor(() => expect(screen.getByText(/Unable to reach Python profiling daemon/)).toBeInTheDocument());
    FakeWebSocket.instances[FakeWebSocket.instances.length - 1]?.onmessage?.({
      data: JSON.stringify({ type: "run_completed", timestamp: "2026-12-06T12:01:00Z" }),
    });
    unmountApp();
  });
});
