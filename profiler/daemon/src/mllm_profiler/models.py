"""Pydantic v2 domain models for Mobile LLM Profiler.

Extends Pocket Chat's RuntimeMetrics, InferenceRun, HealthSample, Profile, and
DeviceHardwareInfo contracts for desktop multi-device profiling.
"""

from __future__ import annotations

from datetime import UTC, datetime
from typing import Any, Literal
from uuid import uuid4

from pydantic import BaseModel, Field


def utc_now_iso() -> str:
    return datetime.now(UTC).isoformat()


def new_id(prefix: str) -> str:
    return f"{prefix}_{uuid4().hex[:12]}"


class CpuCluster(BaseModel):
    name: str
    cores: int
    min_mhz: int = 0
    max_mhz: int = 0
    cur_mhz: int | None = None


class DeviceSnapshot(BaseModel):
    """Immutable hardware & live vitals snapshot for an attached mobile device."""

    id: str = Field(default_factory=lambda: new_id("dev"))
    platform: Literal["android", "ios"] = "android"
    serial: str
    alias: str = ""
    tags: list[str] = Field(default_factory=list)
    transport: Literal["usb", "wireless", "emulator", "mock"] = "usb"
    state: Literal[
        "idle", "syncing", "warming_up", "running", "cooling_down", "error", "offline"
    ] = "idle"
    manufacturer: str = "Unknown"
    model: str = "Unknown"
    codename: str = ""
    soc: str = "Unknown"
    abis: list[str] = Field(default_factory=list)
    cpu_cores: int = 0
    cpu_clusters: list[CpuCluster] = Field(default_factory=list)
    cpu_isa: list[str] = Field(default_factory=list)
    gpu_renderer: str = "Unknown"
    vulkan_version: str = "Unavailable"
    vulkan_extensions: list[str] = Field(default_factory=list)
    npu_info: str = "None detected"
    is_google_pixel: bool = False
    pixel_tpu_detected: bool = False
    total_ram_mb: float = 0.0
    avail_ram_mb: float = 0.0
    swap_total_mb: float = 0.0
    storage_free_mb: float = 0.0
    battery_level_pct: int | None = None
    battery_temp_c: float | None = None
    charging_state: str = "UNKNOWN"
    usb_powered: bool | None = None
    thermal_status: str = "UNKNOWN"
    thermal_zones: dict[str, float] = Field(default_factory=dict)
    power_rails: list[str] = Field(default_factory=list)
    is_emulator: bool = False
    captured_at: str = Field(default_factory=utc_now_iso)


class SoftwareSnapshot(BaseModel):
    """OS, kernel, security/attestation, harness, and engine software versions."""

    id: str = Field(default_factory=lambda: new_id("sw"))
    platform: Literal["android", "ios"] = "android"
    os_version: str = "Unknown"
    sdk_int: int = 0
    build_fingerprint: str = ""
    security_patch: str = ""
    kernel_version: str = ""
    selinux_mode: str = "Unknown"
    rooted: bool = False
    harness_mode: Literal["app", "native_cli"] = "app"
    harness_version: str = "0.1.0"
    engine_versions: dict[str, str] = Field(default_factory=dict)
    attestation_report: dict[str, Any] | None = None
    captured_at: str = Field(default_factory=utc_now_iso)


class ModelArtifact(BaseModel):
    """Registered local model artifact (catalog or custom)."""

    id: str
    label: str
    family: str = "general"
    format: Literal["gguf", "litertlm", "pte", "onnx"] = "gguf"
    engine: Literal["llama_cpp", "litert_lm", "onnx", "executorch"] = "llama_cpp"
    quant: str = ""
    params_b: float | None = None
    bytes: int = 0
    sha256: str = ""
    local_path: str = ""
    projector_name: str | None = None
    projector_sha256: str | None = None
    projector_bytes: int = 0
    tokenizer_name: str | None = None
    supports_mtp: bool = False
    supports_npu: bool = False
    supports_gpu: bool = True
    supports_lora: bool = True
    embedded_vision: bool = False
    embedded_audio: bool = False
    is_proprietary: bool = False
    proprietary_policy: str | None = None


class DatasetTurn(BaseModel):
    prompt: str
    images: list[str] = Field(default_factory=list)
    audio: list[str] = Field(default_factory=list)
    max_output_tokens: int | None = None


class DatasetItem(BaseModel):
    id: str
    category: str = "general"
    system_prompt: str | None = None
    prompt: str | None = None
    turns: list[DatasetTurn] = Field(default_factory=list)
    images: list[str] = Field(default_factory=list)
    audio: list[str] = Field(default_factory=list)
    max_output_tokens: int | None = None
    json_mode: bool | None = None
    target_prompt_tokens: int | None = None
    validators: list[str] = Field(default_factory=list)
    expected_answer: str | None = None
    expected_contains: str | None = None
    regex_pattern: str | None = None
    json_schema: dict[str, Any] | None = None
    reference_run_id: str | None = None

    def normalized_turns(self) -> list[DatasetTurn]:
        if self.turns:
            return self.turns
        return [
            DatasetTurn(
                prompt=self.prompt or "",
                images=list(self.images),
                audio=list(self.audio),
                max_output_tokens=self.max_output_tokens,
            )
        ]


class DatasetRecord(BaseModel):
    id: str
    name: str
    path: str
    sha256: str = ""
    item_count: int = 0
    categories: list[str] = Field(default_factory=list)
    validators: list[str] = Field(default_factory=list)
    items: list[DatasetItem] = Field(default_factory=list)


class HarnessConfig(BaseModel):
    """Selects Mode A (`app`) vs Mode B (`native_cli`) via explicit config flags."""

    mode: Literal["app", "native_cli"] = "app"
    flags: dict[str, Any] = Field(default_factory=dict)


class ExecutionPolicy(BaseModel):
    warmups: int = Field(default=0, ge=0, le=100)
    repeats: int = Field(default=1, ge=1, le=500)
    reset_mode: Literal[
        "keep_resident", "reset_kv_session", "cold_model_reload", "restart_process"
    ] = "reset_kv_session"
    timeout_sec: int = Field(default=180, ge=5, le=3600)
    max_retries: int = Field(default=1, ge=0, le=10)


class PerfettoConfig(BaseModel):
    preset: Literal["off", "standard", "power_rails", "native_alloc"] = "off"
    retention: Literal[
        "all", "representative_only", "first_and_anomalies", "anomalies_only"
    ] = "first_and_anomalies"
    custom_pbtx_path: str | None = None
    anomaly_ttft_ms: float = Field(default=5000.0, gt=0.0)
    anomaly_itl_p99_ms: float = Field(default=250.0, gt=0.0)


class RunConfig(BaseModel):
    """Complete run configuration mirroring & extending Pocket Chat's Profile."""

    name: str = "default"
    harness: HarnessConfig = Field(default_factory=HarnessConfig)
    engine: Literal["llama_cpp", "litert_lm", "onnx", "executorch"] = "llama_cpp"
    backend: Literal["cpu", "gpu", "vulkan", "opencl", "npu", "xnnpack", "metal"] = "cpu"
    context_window: int = Field(default=2048, ge=256, le=131072)
    max_output_tokens: int = Field(default=128, ge=1, le=32768)
    threads: int = Field(default=0, ge=0, le=128)
    batch_size: int = Field(default=0, ge=0, le=8192)
    kv_cache_type: Literal["f16", "q8_0", "q4_0"] = "f16"
    flash_attention: bool = True
    temperature: float = Field(default=0.0, ge=0.0, le=2.0)
    top_p: float = Field(default=0.95, gt=0.0, le=1.0)
    top_k: int = Field(default=64, ge=0, le=1000)
    seed: int | None = 42
    dry_multiplier: float = Field(default=0.0, ge=0.0, le=2.0)
    enable_thinking: bool = False
    json_mode: bool = False
    speculative_mode: Literal["off", "on", "mtp", "ngram", "draft"] = "off"
    draft_model: str | None = None
    draft_max: int = Field(default=5, ge=1, le=32)
    lora_id: str | None = None
    lora_scale: float = Field(default=1.0, ge=0.0, le=2.0)
    extra_loras: dict[str, float] = Field(default_factory=dict)
    system_prompt: str = "Answer clearly and concisely."
    sample_interval_ms: int = Field(default=250, ge=50, le=10000)
    execution: ExecutionPolicy = Field(default_factory=ExecutionPolicy)
    perfetto: PerfettoConfig = Field(default_factory=PerfettoConfig)


class ThermalPolicy(BaseModel):
    cooldown_between_runs: bool = True
    target_battery_temp_c: float = Field(default=34.0, ge=15.0, le=60.0)
    require_thermal_status: str = "NONE"
    max_cooldown_sec: int = Field(default=300, ge=0, le=3600)


class HygienePolicy(BaseModel):
    airplane_mode: bool = False
    screen_brightness: int | None = Field(default=None, ge=0, le=255)
    min_battery_pct: int = Field(default=20, ge=0, le=100)
    prefer_wireless_adb: bool = False


class MatrixRunSpec(BaseModel):
    model: str
    config: str
    dataset: str
    overrides: dict[str, Any] = Field(default_factory=dict)


class DeviceMatrixBlock(BaseModel):
    device: str
    runs: list[MatrixRunSpec]


class ExperimentMeta(BaseModel):
    name: str
    description: str = ""
    thermal_policy: ThermalPolicy = Field(default_factory=ThermalPolicy)
    hygiene: HygienePolicy = Field(default_factory=HygienePolicy)


class DatasetRef(BaseModel):
    path: str
    validators: list[str] = Field(default_factory=list)
    evaluators: list[dict[str, Any]] = Field(default_factory=list)


class ExperimentManifest(BaseModel):
    experiment: ExperimentMeta
    datasets: dict[str, DatasetRef]
    configs: dict[str, dict[str, Any]]
    matrix: list[DeviceMatrixBlock]


class PreflightIssue(BaseModel):
    severity: Literal["error", "warning", "info"]
    device: str
    cell_label: str
    code: str
    message: str


class PreflightResult(BaseModel):
    valid: bool
    total_cells: int
    issues: list[PreflightIssue] = Field(default_factory=list)


class HealthSample(BaseModel):
    """Point-in-time system health reading combining app & ADB sysfs telemetry."""

    t_ms: int
    app_rss_mb: float = 0.0
    peak_rss_mb: float | None = None
    app_pss_mb: float | None = None
    app_uss_mb: float | None = None
    vulkan_mem_mb: float | None = None
    device_used_ram_mb: float | None = None
    device_avail_ram_mb: float | None = None
    device_total_ram_mb: float | None = None
    cpu_percent: float | None = None
    cpu_cluster_mhz: dict[str, int] = Field(default_factory=dict)
    gpu_percent: float | None = None
    gpu_mhz: int | None = None
    tpu_percent: float | None = None
    is_google_pixel: bool = False
    pixel_tpu_detected: bool = False
    thermal_status: str | None = None
    battery_temp_c: float | None = None
    soc_temp_c: float | None = None
    power_w: float | None = None
    battery_ma: float | None = None
    battery_mv: float | None = None
    major_page_faults: int | None = None


class InferenceMetrics(BaseModel):
    backend: str | None = None
    load_ms: float | None = None
    decrypt_ms: float | None = None
    projector_init_ms: float | None = None
    lora_swap_ms: float | None = None
    tokenization_ms: float | None = None
    vision_encode_ms: float | None = None
    prefill_ms: float | None = None
    prefill_tps: float | None = None
    ttft_ms: float | None = None
    engine_ttft_ms: float | None = None
    decode_ms: float | None = None
    elapsed_ms: float = 0.0
    tokens_per_second: float | None = None
    itl_mean_ms: float | None = None
    itl_p50_ms: float | None = None
    itl_p95_ms: float | None = None
    itl_p99_ms: float | None = None
    input_tokens: int | None = None
    cached_prompt_tokens: int | None = None
    kv_hit_pct: float | None = None
    output_tokens: int | None = None
    thinking_tokens: int | None = None
    visible_output_tokens: int | None = None
    speculative_mode: str | None = None
    draft_tokens: int | None = None
    accepted_draft_tokens: int | None = None
    acceptance_rate_pct: float | None = None
    lora_id: str | None = None
    peak_rss_mb: float | None = None
    peak_pss_mb: float | None = None
    peak_temp_c: float | None = None
    thermal_status: str | None = None
    avg_power_w: float | None = None
    energy_mj_per_tok: float | None = None


class EvaluationScore(BaseModel):
    evaluator_type: Literal["validator_p0", "evaluator_p1"] = "validator_p0"
    metric_name: str
    passed: bool | None = None
    score: float | None = None
    detail: str = ""


class PerfettoTraceRecord(BaseModel):
    id: str = Field(default_factory=lambda: new_id("trc"))
    format: Literal["perfetto", "xctrace"] = "perfetto"
    preset: str = "standard"
    file_path: str
    compressed_bytes: int = 0
    duration_ms: float = 0.0
    phase_markers: list[dict[str, Any]] = Field(default_factory=list)
    extracted_sql_metrics: dict[str, Any] = Field(default_factory=dict)
    created_at: str = Field(default_factory=utc_now_iso)


class ItemExecution(BaseModel):
    id: str = Field(default_factory=lambda: new_id("itm"))
    run_id: str = ""
    dataset_item_id: str
    turn_index: int = 0
    iteration: int = 1
    is_warmup: bool = False
    status: Literal[
        "complete", "stopped", "timeout", "oom_killed", "native_crash", "error"
    ] = "complete"
    prompt_preview: str = ""
    output_text: str = ""
    error_message: str | None = None
    logcat_tail: str | None = None
    metrics: InferenceMetrics = Field(default_factory=InferenceMetrics)
    token_timestamps_ms: list[float] = Field(default_factory=list)
    health_samples: list[HealthSample] = Field(default_factory=list)
    evaluations: list[EvaluationScore] = Field(default_factory=list)
    trace: PerfettoTraceRecord | None = None
    started_at: str = Field(default_factory=utc_now_iso)


class MetricSummary(BaseModel):
    count: int
    mean: float
    std: float
    cv_pct: float
    min: float
    p50: float
    p90: float
    p95: float
    p99: float
    max: float


class RunRecord(BaseModel):
    id: str = Field(default_factory=lambda: new_id("run"))
    experiment_id: str
    cell_label: str
    status: Literal[
        "queued",
        "syncing",
        "cooling_down",
        "running",
        "complete",
        "partial",
        "oom_killed",
        "failed",
        "cancelled",
    ] = "queued"
    device_snapshot: DeviceSnapshot
    software_snapshot: SoftwareSnapshot
    model_artifact: ModelArtifact
    dataset_id: str
    dataset_name: str
    dataset_sha256: str = ""
    config: RunConfig
    actual_backend: str | None = None
    summary_stats: dict[str, MetricSummary] = Field(default_factory=dict)
    drift_warnings: list[str] = Field(default_factory=list)
    validation_pass_rate_pct: float | None = None
    started_at: str = Field(default_factory=utc_now_iso)
    finished_at: str | None = None
    items: list[ItemExecution] = Field(default_factory=list)


class ExperimentRecord(BaseModel):
    id: str = Field(default_factory=lambda: new_id("exp"))
    name: str
    description: str = ""
    status: Literal["queued", "running", "paused", "complete", "partial", "cancelled", "failed"] = (
        "queued"
    )
    matrix_yaml: str = ""
    created_at: str = Field(default_factory=utc_now_iso)
    finished_at: str | None = None
    run_ids: list[str] = Field(default_factory=list)


class ComparisonMetricDelta(BaseModel):
    metric: str
    baseline_mean: float | None = None
    candidate_mean: float | None = None
    delta_pct: float | None = None
    ratio: float | None = None
    p_value: float | None = None
    significant: bool = False
    direction: Literal["higher_better", "lower_better"] = "lower_better"
    verdict: Literal["improved", "regressed", "neutral"] = "neutral"


class ComparisonReport(BaseModel):
    baseline_run_id: str
    run_ids: list[str]
    provenance_diffs: list[dict[str, Any]]
    metric_table: dict[str, dict[str, MetricSummary | None]]
    deltas_vs_baseline: dict[str, list[ComparisonMetricDelta]]
    pareto_points: list[dict[str, Any]]
