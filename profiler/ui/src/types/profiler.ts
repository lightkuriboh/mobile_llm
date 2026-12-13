export interface CpuCluster {
  name: string;
  cores: number;
  min_mhz: number;
  max_mhz: number;
  cur_mhz: number | null;
}

export interface DeviceSnapshot {
  id: string;
  platform: "android" | "ios";
  serial: string;
  alias: string;
  tags: string[];
  transport: "usb" | "wireless" | "emulator" | "mock";
  state: "idle" | "syncing" | "warming_up" | "running" | "cooling_down" | "error" | "offline";
  manufacturer: string;
  model: string;
  codename: string;
  soc: string;
  abis: string[];
  cpu_cores: number;
  cpu_clusters: CpuCluster[];
  cpu_isa: string[];
  gpu_renderer: string;
  vulkan_version: string;
  vulkan_extensions: string[];
  npu_info: string;
  is_google_pixel: boolean;
  pixel_tpu_detected: boolean;
  total_ram_mb: number;
  avail_ram_mb: number;
  swap_total_mb: number;
  storage_free_mb: number;
  battery_level_pct: number | null;
  battery_temp_c: number | null;
  charging_state: string;
  usb_powered: boolean | null;
  thermal_status: string;
  thermal_zones: Record<string, number>;
  power_rails: string[];
  is_emulator: boolean;
  captured_at: string;
}

export interface SoftwareSnapshot {
  id: string;
  platform: "android" | "ios";
  os_version: string;
  sdk_int: number;
  build_fingerprint: string;
  security_patch: string;
  kernel_version: string;
  selinux_mode: string;
  rooted: boolean;
  harness_mode: "app" | "native_cli";
  harness_version: string;
  engine_versions: Record<string, string>;
  attestation_report: Record<string, unknown> | null;
  captured_at: string;
}

export interface ModelArtifact {
  id: string;
  label: string;
  family: string;
  format: "gguf" | "litertlm" | "pte" | "onnx";
  engine: "llama_cpp" | "litert_lm" | "onnx" | "executorch";
  quant: string;
  params_b: number | null;
  bytes: number;
  sha256: string;
  local_path: string;
  projector_path?: string;
  projector_bytes?: number;
  supports_mtp: boolean;
  supports_npu: boolean;
  supports_gpu: boolean;
  supports_lora: boolean;
  embedded_vision: boolean;
  embedded_audio: boolean;
}

export interface DatasetRecord {
  id: string;
  name: string;
  path: string;
  sha256: string;
  item_count: number;
  categories: string[];
  validators: string[];
  items: Array<{
    id: string;
    category: string;
    prompt?: string | null;
    turns?: Array<{ prompt: string }>;
    json_mode?: boolean | null;
  }>;
}

export interface HealthSample {
  t_ms: number;
  app_rss_mb: number;
  peak_rss_mb: number | null;
  app_pss_mb: number | null;
  vulkan_mem_mb: number | null;
  device_used_ram_mb: number | null;
  device_avail_ram_mb: number | null;
  device_total_ram_mb: number | null;
  cpu_percent: number | null;
  cpu_cluster_mhz: Record<string, number>;
  gpu_percent: number | null;
  gpu_mhz: number | null;
  tpu_percent: number | null;
  is_google_pixel: boolean;
  pixel_tpu_detected: boolean;
  thermal_status: string | null;
  battery_temp_c: number | null;
  soc_temp_c: number | null;
  power_w: number | null;
}

export interface InferenceMetrics {
  backend: string | null;
  load_ms: number | null;
  prefill_ms: number | null;
  prefill_tps: number | null;
  ttft_ms: number | null;
  engine_ttft_ms: number | null;
  decode_ms: number | null;
  elapsed_ms: number;
  tokens_per_second: number | null;
  itl_mean_ms: number | null;
  itl_p50_ms: number | null;
  itl_p95_ms: number | null;
  itl_p99_ms: number | null;
  input_tokens: number | null;
  cached_prompt_tokens: number | null;
  kv_hit_pct: number | null;
  output_tokens: number | null;
  speculative_mode: string | null;
  acceptance_rate_pct: number | null;
  peak_rss_mb: number | null;
  peak_pss_mb: number | null;
  peak_temp_c: number | null;
  thermal_status: string | null;
  avg_power_w: number | null;
  energy_mj_per_tok: number | null;
}

export interface PerfettoTraceRecord {
  id: string;
  format: "perfetto" | "xctrace";
  preset: string;
  file_path: string;
  compressed_bytes: number;
  duration_ms: number;
  phase_markers: Array<{ name: string; start_ms: number; end_ms: number }>;
  extracted_sql_metrics: Record<string, unknown>;
}

export interface EvaluationScore {
  evaluator_type: string;
  metric_name: string;
  passed: boolean | null;
  score: number | null;
  detail: string;
}

export interface ItemExecution {
  id: string;
  dataset_item_id: string;
  turn_index: number;
  iteration: number;
  is_warmup: boolean;
  status: string;
  prompt_preview: string;
  output_text: string;
  error_message: string | null;
  logcat_tail: string | null;
  metrics: InferenceMetrics;
  token_timestamps_ms: number[];
  rolling_tps?: Array<{ t_ms: number; tps: number }>;
  health_samples: HealthSample[];
  evaluations: EvaluationScore[];
  trace: PerfettoTraceRecord | null;
  started_at: string;
}

export interface MetricSummary {
  count: number;
  mean: number;
  std: number;
  cv_pct: number;
  min: number;
  p50: number;
  p90: number;
  p95: number;
  p99: number;
  max: number;
}

export interface RunConfig {
  name: string;
  harness: { mode: "app" | "native_cli"; flags: Record<string, unknown> };
  engine: string;
  backend: string;
  context_window: number;
  max_output_tokens: number;
  threads: number;
  kv_cache_type: string;
  flash_attention: boolean;
  temperature: number;
  seed: number | null;
  speculative_mode: string;
  json_mode: boolean;
  perfetto: { preset: string; retention: string };
  execution: { warmups: number; repeats: number; reset_mode: string };
}

export interface RunRecord {
  id: string;
  experiment_id: string;
  cell_label: string;
  status: string;
  device_snapshot: DeviceSnapshot;
  software_snapshot: SoftwareSnapshot;
  model_artifact: ModelArtifact;
  dataset_id: string;
  dataset_name: string;
  dataset_sha256: string;
  config: RunConfig;
  actual_backend: string | null;
  summary_stats: Record<string, MetricSummary>;
  drift_warnings: string[];
  validation_pass_rate_pct: number | null;
  started_at: string;
  finished_at: string | null;
  items: ItemExecution[];
}

export interface ExperimentRecord {
  id: string;
  name: string;
  description: string;
  status: string;
  matrix_yaml: string;
  created_at: string;
  finished_at: string | null;
  run_ids: string[];
}

export interface PreflightResult {
  valid: boolean;
  total_cells: number;
  issues: Array<{
    severity: "error" | "warning" | "info";
    device: string;
    cell_label: string;
    code: string;
    message: string;
  }>;
}

export interface ComparisonReport {
  baseline_run_id: string;
  run_ids: string[];
  provenance_diffs: Array<{
    field: string;
    differs: boolean;
    values: Record<string, string>;
  }>;
  metric_table: Record<string, Record<string, MetricSummary | null>>;
  deltas_vs_baseline: Record<
    string,
    Array<{
      metric: string;
      direction?: "higher_better" | "lower_better";
      baseline_mean: number | null;
      candidate_mean: number | null;
      delta_pct: number | null;
      ratio: number | null;
      p_value: number | null;
      significant: boolean;
      verdict: "improved" | "regressed" | "neutral";
    }>
  >;
  pareto_points: Array<{
    run_id: string;
    label: string;
    device: string;
    harness_mode: string;
    engine: string;
    backend: string;
    tokens_per_second: number | null;
    ttft_ms: number | null;
    peak_rss_mb: number | null;
    energy_mj_per_tok: number | null;
  }>;
}

export interface DaemonHealth {
  status: string;
  version: string;
  home_dir: string;
  adb_available: boolean;
  trace_processor_available: boolean;
  mock_fleet_enabled: boolean;
  supported_harnesses: string[];
  planned_platforms: Array<{ platform: string; phase: string; stack: string }>;
  planned_p1_evaluators: Array<{ id: string; name: string; status: string; description: string }>;
}

export interface LiveEvent {
  type: string;
  seq?: number;
  timestamp?: string;
  [key: string]: unknown;
}
