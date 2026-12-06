# Product Requirements Document: Mobile LLM Profiler (Desktop)

**Working Title:** Pocket Profiler *(Desktop Multi-Device Mobile LLM Profiling Workbench)*  
**Status:** v1.0 · Decisions Aligned  
**Date:** 2026-12-06  
**Subproject Scope:** Independent subproject under `profiler/` with its own documentation (`profiler/docs/`), cleanly separated from Pocket Chat's mobile app docs (`../docs/`).  
**Inspiration:** Built upon the telemetry and benchmarking primitives proven in Pocket Chat (`mobile_llm_app`): [`metrics.dart`](../../lib/inference/metrics.dart), [`system_health.dart`](../../lib/inference/system_health.dart), [`SystemHealthMonitor.kt`](../../android/app/src/main/kotlin/dev/localchat/mobile_llm_app/SystemHealthMonitor.kt), [`benchmark_lab.dart`](../../lib/ui/benchmark_lab.dart), [`inference_stats.dart`](../../lib/ui/inference_stats.dart), and [`qualify_android.dart`](../../tool/qualify_android.dart).

---

## 1. Executive Summary & Vision

**Mobile LLM Profiler** is a cross-platform desktop workbench for systematically benchmarking, profiling, and diagnosing on-device LLM and Multimodal LLM (MLLM) inference across one or many attached smartphones simultaneously.

Pocket Chat already records structured inference statistics (App/Engine TTFT, prefill latency, decode tok/s, KV prefix reuse, speculative/MTP acceptance rate, peak RSS, thermal posture) and lightweight 500 ms system health timelines (RAM, CPU/GPU/Pixel TPU, battery temperature). Running benchmarks interactively on a phone screen, however, constrains dataset scale, hides kernel/SoC bottlenecks behind Android SELinux app sandboxing, and makes multi-device matrix testing manual and error-prone.

This desktop tool transforms those primitives into a **lab-grade profiling workbench**:

- **Zero-perturbation measurement:** Orchestration, dataset dispatching, chart rendering, trace processing, and statistical aggregation live on the desktop; attached phones execute only a minimal harness.
- **Full-stack observability:** Combines Pocket Chat's lightweight health telemetry with ADB-privileged OS/SoC counters and automated **Perfetto** system tracing (CPU scheduling, DVFS frequencies, GPU/TPU/NPU load, Vulkan/DMA-BUF memory, ODPM power rails), correlated directly against token-level latency with out-of-the-box Perfetto UI deep-linking.
- **Dual-harness benchmarking via config flags:** Run the exact same datasets and matrices against either Pocket Chat's **app-integrated 4-engine harness** (`llama.cpp`, `LiteRT-LM`, `ONNX GenAI`, `ExecuTorch`, `.pmllm` vault) OR **standalone native CLI runners** (`llama-bench`, LiteRT-LM C++ CLI, etc.) to directly measure production app overhead vs. raw C++ engine speed.
- **Multi-device `Phone × Run-Config` matrices:** Attach multiple phones via USB or wireless ADB, configure Cartesian or sparse per-phone run matrices, automatically sync models by SHA-256, and execute across phones concurrently with thermal cooldowns and OOM recovery.
- **Immutable provenance reports:** Permanently bind every run's statistical report to the phone's full hardware, accelerator, OS, driver, engine, model digest, dataset hash, and effective runtime configuration.

---

## 2. Locked Product & Architectural Decisions

| Area | Locked Decision | Notes & Future Path |
| --- | --- | --- |
| **Desktop Architecture** | **Web-UI (Tauri / Electron) + Python or Rust Core Daemon** | Core daemon exposes a versioned local HTTP/WebSocket API + CLI so the Web-UI works both in a native desktop shell and remotely in a browser. **Future:** A **Flutter Desktop** UI client can attach to the same daemon API / run bundles in later desktop versions, reusing Pocket Chat's Dart contracts. |
| **On-Device Harness (MVP)** | **Both App-Integrated (`app`) AND Native CLI (`native_cli`)**, selectable via config flags | Every run config / matrix cell specifies `harness.mode` and harness-specific flags, enabling side-by-side App vs. Raw Native profiling from Day 1. |
| **Target Mobile OS** | **Android-first (MVP)**; **iOS explicitly planned** | Transport, fingerprinting, harness control, and trace ingestion sit behind OS-agnostic interfaces so iOS (`xcrun devicectl` / `idevice` + iOS Pocket Chat harness + Apple Instruments `xctrace`) integrates cleanly in a dedicated future phase. |
| **Perfetto Integration** | **Out-of-the-box Deep-Link (`ui.perfetto.dev` / local RPC) + Automated PerfettoSQL extraction** | Clicking any turn or latency spike opens the local `.perfetto-trace` directly in Perfetto UI pre-zoomed to that exact time window (via local postMessage / localhost RPC — traces never leave the machine). In-app iframe embedding remains an optional future enhancement. |
| **Evaluation & Quality** | **P0: Performance + Lightweight Validators**; **P1: LLM-as-a-Judge, ROUGE, BLEU, Accuracy Benchmarks** | MVP ships deterministic checks (`valid_json`, `json_schema`, `regex`, `exact_match`, `token_parity`). P1 adds pluggable quality evaluators (LLM-as-a-Judge, ROUGE/BLEU/BERTScore, Perplexity, MMLU/GSM8K/VQA accuracy) for speed-vs-quality Pareto analysis. |
| **Repo & Docs Layout** | **Subfolder `profiler/` inside `mobile_llm` with independent `profiler/docs/`** | Keeps desktop profiler specs, schemas, daemon, and UI decoupled from Pocket Chat's Flutter build and root `docs/`. |

---

## 3. Problem Statement & Target Users

### Key Pain Points Solved

1. **Manual on-device benchmark friction:** Running [`benchmark_lab.dart`](../../lib/ui/benchmark_lab.dart) manually per phone restricts testing to small hardcoded prompts and clipboard exports.
2. **Sandboxed telemetry blind spots:** Android app UIDs face SELinux blocks on `/proc/stat`, per-cluster CPU DVFS clocks, GPU/NPU sysfs nodes, PSS/Vulkan memory breakdown, and hardware power rails.
3. **Disconnected Perfetto tracing:** Capturing `.pbtx` traces manually via `adb shell perfetto` lacks automatic alignment between kernel/SoC trace events and LLM phases (`model_load`, `vision_encode`, `prefill`, `decode_token`, `lora_swap`).
4. **Missing environment provenance & thermal drift:** Comparing numbers across days, builds, or phones breaks down without capturing exact OS/driver/engine/model versions, starting temperatures, charging states, and enforcing thermal cooldowns.
5. **No multi-phone experiment orchestration:** Qualifying models across a diverse fleet (e.g., Pixel Tensor, Snapdragon flagship, Dimensity mid-range, 6 GB budget RAM tier) requires per-phone tailored configs and automated model staging.

### Target Personas

- **On-Device ML / Runtime Engineer:** Tunes inference backends (`llama.cpp`, `LiteRT-LM`, `ONNX GenAI`, `ExecuTorch`), CPU/Vulkan/NPU delegates, threads, KV cache precision, Flash Attention, and speculative decoding using Perfetto drill-downs and App-vs-Native diffs.
- **Model Quantization & Compression Engineer:** Sweeps quantizations (`Q2_K_P`, `Q4_K_P`, `Q8_K_P`, INT4 `.litertlm`, `.pte`), LoRAs, and draft models across datasets to map throughput, RAM, energy, and (in P1) quality Pareto frontiers.
- **Mobile Performance / QA Engineer:** Runs repeatable multi-phone qualification matrices and CI regression checks across OS, driver, and SDK updates, automatically catching OOM kills, latency regressions, and thermal degradation.

---

## 4. System Architecture Overview

The architecture cleanly decouples the **Desktop UI** from the **Core Profiling Daemon**, and decouples the **Daemon** from OS-specific **Device Transports** and **On-Device Harnesses**:

```mermaid
flowchart LR
    subgraph Clients["Desktop & Automation Clients"]
        WEBUI["Web-UI Shell (Tauri / Electron / Browser) - MVP"]
        CLI["Headless CLI (mllm-prof) - P0/P1"]
        FLUTTER_D["Future: Flutter Desktop Client"]
    end

    subgraph Daemon["Core Profiling Daemon (Python / Rust)"]
        API["Local REST + WebSocket API + Perfetto Local RPC"]
        ORCH["Matrix Scheduler & Thermal Governor"]
        SYNC["SHA-256 Artifact & Dataset Sync"]
        COLL["Telemetry & Perfetto Trace Collector"]
        PROC["PerfettoSQL Trace Processor & Stats Engine"]
        EVAL["Validator (P0) & Quality Evaluator Plugin API (P1)"]
        DB["Local Store (SQLite + Parquet + zstd Trace Blobs)"]
    end

    subgraph Transport["OS-Agnostic Device Transport Layer"]
        ADB["Android: ADB Multiplexer (USB + Wireless TCP/mDNS) - MVP"]
        IOS["iOS: devicectl / idevice + xctrace - Planned"]
    end

    subgraph PhoneA["Attached Phone 1 (Android)"]
        APP_A["Mode A: Pocket Chat Profiler Harness (adb forward)"]
        NAT_A["Mode B: Standalone Native CLI Runners (/data/local/tmp)"]
        SYS_A["SystemHealth + ADB Sysfs / dumpsys Collector"]
        PERF_A["Perfetto traced + atrace Phase Markers"]
    end

    subgraph PhoneN["Attached Phone N (Android / Future iOS)"]
        RUN_N["Active Harness (Flag-Selected)"]
        TEL_N["Telemetry + System Trace"]
    end

    WEBUI --> API
    CLI --> ORCH
    FLUTTER_D -.-> API
    API --> ORCH
    API --> DB
    ORCH --> SYNC
    ORCH --> COLL
    COLL --> PROC
    PROC --> DB
    ORCH --> EVAL
    EVAL --> DB
    ORCH --> Transport
    SYNC --> Transport
    COLL --> Transport
    Transport --> PhoneA
    Transport --> PhoneN
```

### Why This Stack & How Flutter Desktop Fits Later

- **MVP (Web-UI via Tauri/Electron + Python or Rust Core Daemon):**
  - Rapid iteration on dense multi-track interactive charts, filterable tables, matrix grids, and out-of-the-box `ui.perfetto.dev` deep-link bridging (via local HTTP / `postMessage`).
  - Core daemon (Python or Rust) natively drives `adb`, Perfetto `trace_processor_shell`, SQLite/Parquet analytics, statistical tests, and P1 Python ML evaluation ecosystems (`rouge-score`, `sacrebleu`, `litellm`/judge clients).
  - Running the daemon independently also unlocks **remote lab access** (plug phones into a Linux lab workstation, view the Web-UI from a laptop).
- **Future Flutter Desktop Path:**
  - Because all orchestration, persistence, and device I/O live behind the daemon's versioned HTTP/WebSocket API and open SQLite/YAML schemas, a future **Flutter Desktop** client can be built directly on top of the same daemon (or embedded alongside Pocket Chat's desktop build) without duplicating any profiling, ADB, or Perfetto logic.

---

## 5. Functional Requirements

> Priority labels: **P0** = MVP, **P1** = Fast-follow next release, **P2** = Long-term / Cross-OS lab expansion.

### 5.1 Multi-Device Fleet Management & Asset Synchronization

- **FR-1.1 Auto-Discovery & Hot-Plug (P0):** Continuously detect attached Android phones over USB ADB, Wireless ADB (`adb pair` / `adb connect` / mDNS), and local AVDs/emulators. Support custom device aliases and tags (e.g., `pixel-10-pro`, `tier:flagship`, `soc:tensor`, `ram:16gb`).
- **FR-1.2 Live Fleet Vitals Bar (P0):** Show every connected phone's transport (`USB`/`Wi-Fi`), state (`Idle`, `Syncing`, `Warming Up`, `Running [k/N]`, `Cooling Down 36.8°C → 34.0°C`, `Error`, `Offline`), battery % & charging state, battery/skin temperature (°C), Android thermal status, free RAM, and free storage — polled lightly without perturbing active runs.
- **FR-1.3 Wireless ADB Handoff (P0/P1):** Guided one-click transition from USB to Wireless ADB (`adb tcpip`) so engineers can unplug USB charging cables during battery/power-rail and thermal soak runs.
- **FR-1.4 Content-Addressed Model & Dataset Sync (P0):** Maintain a desktop artifact registry (GGUF weights, multimodal `mmproj` projectors, `.litertlm` bundles, `.pte` + tokenizers, ONNX directories, LoRA adapters, draft models, `.pmllm` proprietary vaults, and dataset image/audio files) indexed by SHA-256.
  - Diff against target device manifest and push only missing/changed files.
  - Stagger concurrent `adb push` streams across USB hubs to avoid bus saturation while running inference 100% concurrently.
  - Perform storage preflight checks with optional LRU eviction of unreferenced cached models on device.

### 5.2 Device Hardware, Software & Runtime Fingerprinting

Automatically probe and attach an immutable **Environment Provenance Snapshot** to every run:

| Category | Captured Fields | Collection Mechanism (Android MVP) |
| --- | --- | --- |
| **Device Identity** | Manufacturer, brand, marketing model, codename (`ro.product.device`), serial/ADB ID, friendly alias, emulator flag, display resolution/refresh rate | `adb shell getprop`, harness device probe |
| **SoC & CPU Hardware** | SoC vendor & model (`Build.SOC_MODEL`, `ro.hardware`), total cores, **CPU cluster topology** (e.g., `1×Prime + 3×Big + 4×Little`), per-cluster min/max MHz, CPU governor, **ARM ISA extensions** (`dotprod`/`asimddp`, `i8mm`, `fp16`, `bf16`, `sve`/`sve2`), cache sizes (if exposed) | `/proc/cpuinfo`, `/sys/devices/system/cpu/cpu*/cpufreq/`, `getprop` |
| **GPU Hardware & Drivers** | GPU vendor & renderer (Adreno / Mali / Immortalis / PowerVR), Vulkan API version & hardware level, key Vulkan extensions (`shaderFloat16`, `16bitStorage`, `cooperativeMatrix`, subgroup size), OpenGL ES / OpenCL version, GPU driver version, GPU min/max MHz | `dumpsys SurfaceFlinger`, Vulkan capability probe, `devfreq` |
| **NPU / TPU / DSP** | Detected accelerator (Google Tensor EdgeTPU, Qualcomm Hexagon HTP/QNN, MediaTek APU, Exynos NPU), device nodes (`/dev/edgetpu`, QNN/SNPE libs), NNAPI / LiteRT delegate availability & runtime version | `/dev/*`, `/sys/class/devfreq`, harness delegate probe |
| **Memory & Storage** | Total physical RAM, available RAM at run start, ZRAM/swap configuration, storage free space, optional sequential storage read benchmark (characterizes `mmap` cold-load speed) | `/proc/meminfo`, `ActivityManager`, `df`, `/sys/block/zram0` |
| **Battery & Thermal Sensors** | Battery capacity (mAh), initial charge %, charging/USB power state, starting battery & skin/SoC temps (°C), enumerated `/sys/class/thermal/thermal_zone*` types, available Perfetto ODPM power rails | `dumpsys battery`, `PowerManager`, `/sys/class/thermal` |
| **OS & Security Posture** | Android version, `SDK_INT`, build ID & fingerprint, security patch level, Linux kernel (`uname -a`), SELinux mode, root/bootloader/verified-boot state, Android Keystore Attestation posture (`STRONGBOX`/`TEE`/`SOFTWARE`, carrying over Pocket Chat's `AttestationReport` for `.pmllm`) | `getprop`, `uname`, `ProprietaryVault.attest` |
| **Harness & Engine Versions** | Harness mode (`app` or `native_cli`), app/binary version & git commit SHA, build flavor (`release`/`profile`), Flutter/Dart SDK (for `app`), `llama.cpp` commit & `llamadart` version, `LiteRT-LM` & delegate versions, `ONNX Runtime` + `ORT-GenAI` version, `ExecuTorch` version, native CLI binary SHA-256 | Harness metadata endpoint / `--version` probe |
| **Model Artifact Provenance** | Model ID, family, format, quantization, parameter count (parsed from GGUF/manifest), exact byte size & SHA-256 for weights, projector, tokenizer, drafter, LoRAs, and `.pmllm` policy | Desktop registry + on-device verification |

### 5.3 Dual On-Device Harness Architecture (Config-Flag Driven, P0)

Both harness modes implement a single normalized `HarnessAdapter` contract on the desktop daemon, selectable per Run Config or per Matrix Cell via explicit config flags:

| Capability | `harness.mode: app` (Pocket Chat Harness) | `harness.mode: native_cli` (Standalone Native Runners) |
| --- | --- | --- |
| **Underlying Runtime** | Headless/minimal-UI Pocket Chat APK (extending [`qualify_android.dart`](../../tool/qualify_android.dart)) controlled over `adb forward` WebSocket/HTTP. | Prebuilt arm64 native binaries pushed to `/data/local/tmp/` (e.g., `llama-bench`, `llama-cli`, `litert_lm_main`, `executorch_runner`, `onnx_genai_cli`) driven over ADB shell. |
| **Supported Engines** | All 4 Pocket Chat engines (`llama.cpp`, `LiteRT-LM`, `ONNX GenAI`, `ExecuTorch`) + `.pmllm` proprietary vault. | Any engine with an arm64 CLI adapter (MVP ships `llama.cpp` `llama-cli`/`llama-bench` + pluggable adapter interface for LiteRT-LM / ExecuTorch / ONNX CLIs). |
| **Config Flags** | `package_id`, `build_flavor` (`release`/`profile`), `entrypoint`, `vault_policy` (`strictHardware`/`standardDevice`/`auditOnly`), `stream_batch_threshold`, `keep_resident_between_items` | `runner` (`llama-cli`/`llama-bench`/`litert-cli`/`custom`), `binary_path` (local desktop path auto-pushed & cached by SHA-256), `ld_library_path`, `env` (e.g., `GGML_VK_VISIBLE_DEVICES`), `extra_args[]`, `output_parser` |
| **App-vs-Native Diff** | Captures **end-to-end production latency** (Dart/FFI + tokenizer + projector + UI-free streaming). | Captures **pure C++/accelerator ceiling** — comparing `app` vs. `native_cli` on the same `(Phone, Model, Dataset)` directly isolates wrapper overhead. |

### 5.4 Dataset & Workload Management

- **FR-4.1 Dataset Import & Unified Schema (P0):** Import datasets from **JSONL**, **CSV**, and **Parquet** (plus directory import for multimodal suites). Each dataset record supports:
  - `id`, `tags`/`category`, optional `system_prompt`
  - Single-turn prompt OR ordered **multi-turn conversation array** (for warm KV-cache prefix reuse benchmarks)
  - Optional multimodal attachments (`images[]`, `audio[]`, normalized per Pocket Chat's specs: 1024 px long edge / 16 kHz mono 16-bit PCM WAV)
  - Optional per-item overrides (`max_output_tokens`, `json_mode`, `json_schema`)
  - Optional validation references (`expected_answer`, `regex`, `json_schema`, `reference_run_id`) and P1 evaluation ground truth (`reference_summary`, `choices`, `correct_choice`, `judge_rubric`)
- **FR-4.2 Built-In Starter & Synthetic Suites (P0):** Ship turnkey suites inspired by [`benchmark_lab.dart`](../../lib/ui/benchmark_lab.dart):
  - *Cold vs. Warm KV Reuse* (multi-turn)
  - *Prompt × Generation Length Matrix* (synthetic token sweeps: e.g., `128 / 512 / 1024 / 2048 / 4096` prompt tokens × `64 / 128 / 256` output tokens)
  - *Speculative / MTP A/B*, *LoRA & Multi-LoRA Stack A/B*, *KV Cache Precision (`f16`/`q8_0`/`q4_0`)*, *Core-Aware CPU Thread Sweep*, *Structured JSON Adherence*
  - *Offline Multimodal Vision Qualification* (swapped-shape image fixtures) and *Sustained Thermal Soak* (continuous 10–30 min loop measuring steady-state throttled tok/s).
- **FR-4.3 Content-Hashed Snapshots (P0):** Every dataset + media directory is hashed (SHA-256) at run start so results always trace back to the exact immutable input set.

### 5.5 `Phone × Run-Config` Experiment Matrix & Execution Governance

- **FR-5.1 Reusable Run Config Presets (P0):** Versioned configuration objects covering:
  - **Harness Selection:** `harness.mode` (`app` | `native_cli`) and harness flags.
  - **Inference Parameters** (superset of Pocket Chat's `Profile`): `engine`, `backend` (`cpu`/`gpu`/`vulkan`/`opencl`/`npu`/`xnnpack`), `context_window`, `max_output_tokens`, `threads`, `batch_size`, `ubatch_size`, `kv_cache_type`, `flash_attention`, `mmap`/`mlock`, `temperature`, `top_p`, `top_k`, `seed`, `dry_multiplier`, `enable_thinking`, `json_mode`, `speculative_mode` (`off`/`mtp`/`ngram`/`draft`) + `draft_model` + `draft_max`, `loras` (stacked scales), `system_prompt`.
  - **Observability:** Tier 1 sampling interval (100–500 ms), Perfetto capture preset & retention rule.
  - **Execution Policy:** Warmup count, measured repeats (`N`), reset boundary (`keep_resident`, `reset_kv_session`, `cold_model_reload`, `restart_process`), per-item timeout, max crash retries.
- **FR-5.2 Visual & Declarative Matrix Builder (P0):**
  - Interactive `Phone × (Model / Run-Config / Dataset)` grid supporting both **Cartesian expansion** and **sparse per-phone cell assignment/overrides**.
  - Bidirectional sync between GUI matrix builder and declarative **YAML / JSON Experiment Manifest**.
- **FR-5.3 Preflight Compatibility Checks (P0):** Validate every matrix cell prior to launch:
  - Estimated model + KV RAM vs. phone total/available RAM (warn/skip OOM cells).
  - Required storage vs. phone free space.
  - Backend/accelerator support (`NPU`/`MTP`, Vulkan version, ABI), `threads > cpuCores` spinlock contention warning, battery floor check.
- **FR-5.4 Parallel Fleet Scheduler & Fault Tolerance (P0):**
  - Execute across all attached phones concurrently while serializing cells within each individual phone (zero intra-device contention).
  - Global and per-phone **Pause, Resume, Skip, Cancel, Reorder**, and **Retry Failed/OOM Cells**.
  - Incremental per-item SQLite writes (zero data loss on disconnect/crash).
  - Automatic detection of Android LMKD `OOM_KILLED`, `NATIVE_CRASH`, `ANR`, and `TIMEOUT` via process monitoring + `dumpsys activity exit-info` + `logcat` capture, followed by clean harness restart and continuation to the next queued cell.
- **FR-5.5 Thermal Guardrails & Device Hygiene (P0):**
  - Optional **Thermal Cooldown Gate** between configs/runs (wait until battery/skin temp ≤ threshold e.g. `34.0°C` and `thermalStatus == NONE`, or explicitly disable for thermal soak tests).
  - Optional Airplane Mode toggle (with guaranteed restore on exit/abort), keep-awake + fixed low screen brightness, and background-CPU noise warning.

#### Example Declarative Experiment Manifest (`experiment.yaml`)

```yaml
experiment:
  name: "gemma4_e4b_fleet_matrix_v1"
  thermal_policy:
    cooldown_between_runs: true
    target_battery_temp_c: 34.0
    require_thermal_status: "NONE"
    max_cooldown_sec: 300
  hygiene:
    airplane_mode: true
    screen_brightness: 10
    min_battery_pct: 25
    prefer_wireless_adb: false

datasets:
  core_prompts:
    path: "./datasets/core_50_multiturn.jsonl"
    validators: ["valid_json_when_requested", "token_parity_vs_baseline"]
    # P1 next step:
    # evaluators: [{ type: "llm_judge", rubric: "helpfulness_v1" }, { type: "rouge_l" }]

configs:
  llama_app_vulkan_q8kv:
    harness:
      mode: "app"
      flags:
        package_id: "dev.localchat.mobile_llm_app"
        build_flavor: "release"
        stream_batch_threshold: 1
    engine: "llama_cpp"
    backend: "vulkan"
    context_window: 4096
    max_output_tokens: 256
    threads: 4
    kv_cache_type: "q8_0"
    flash_attention: true
    temperature: 0.0
    seed: 42
    execution: { warmups: 1, repeats: 3, reset_mode: "reset_kv_session" }
    perfetto: { preset: "standard", retention: "representative_and_anomalies" }

  llama_native_vulkan_q8kv:
    extends: "llama_app_vulkan_q8kv"
    harness:
      mode: "native_cli"
      flags:
        runner: "llama-cli"
        binary_path: "./bin/android-arm64/llama-cli"
        extra_args: ["--no-display-prompt", "--flash-attn"]

  litert_app_npu_mtp:
    harness: { mode: "app", flags: { package_id: "dev.localchat.mobile_llm_app" } }
    engine: "litert_lm"
    backend: "npu"
    speculative_mode: "mtp"
    context_window: 4096
    max_output_tokens: 256
    temperature: 0.0
    seed: 42
    perfetto: { preset: "power_rails", retention: "first_and_anomalies" }

matrix:
  # Sparse phone-x-run-config assignments tailored to each phone's SoC & RAM
  - device: "pixel-10-pro"
    runs:
      - { model: "gemma4_e4b_q4", config: "llama_app_vulkan_q8kv", dataset: "core_prompts" }
      - { model: "gemma4_e4b_q4", config: "llama_native_vulkan_q8kv", dataset: "core_prompts" }
      - { model: "gemma4_e4b_litert", config: "litert_app_npu_mtp", dataset: "core_prompts" }

  - device: "galaxy-s25"
    runs:
      - { model: "gemma4_e4b_q4", config: "llama_app_vulkan_q8kv", dataset: "core_prompts" }
      - { model: "gemma4_e4b_q4", config: "llama_native_vulkan_q8kv", dataset: "core_prompts" }

  - device: "budget-6gb"
    runs:
      - { model: "qwen3_06b_q8", config: "llama_app_vulkan_q8kv", dataset: "core_prompts", overrides: { backend: "cpu", context_window: 2048 } }
```

### 5.6 Detailed Inference Metrics Specification

Superset of Pocket Chat's [`RuntimeMetrics` & `InferenceRun`](../../lib/inference/metrics.dart):

| Group | Metrics Recorded |
| --- | --- |
| **Lifecycle Timings** | Model load (ms), `.pmllm` decrypt + attestation (ms), Projector/encoder init (ms), LoRA hot-swap (ms), Session reset (ms) |
| **Prefill & First Token** | Tokenization (ms), Vision/Audio encode (ms), Prefill duration (ms), **Prefill throughput (prompt tok/s)**, **Engine TTFT (ms)**, **App TTFT (ms)** (delta isolates harness/FFI overhead) |
| **Decode & Per-Token Latency** | Total elapsed (ms), Decode duration (ms), **Decode throughput (tok/s)**, **Per-token timestamps** → **ITL / TPOT** (`mean`, `std`, `min`, `P50`, `P90`, `P95`, `P99`, `max`), rolling 1s instantaneous tok/s curve |
| **Token & Context Accounting** | `input_tokens`, `cached_prompt_tokens`, **KV cache hit %**, `output_tokens`, `thinking_tokens` vs. `visible_output_tokens`, multimodal tokens, peak context utilization % |
| **Speculative / MTP & LoRA** | `speculative_mode`, `draft_tokens`, `accepted_draft_tokens`, `acceptance_rate_pct`, mean tokens/step, speedup ratio vs. baseline, active LoRA IDs & scales |
| **Requested vs. Effective** | `preferred_backend` → `actual_backend`, requested → effective `context_window` & `threads` (detects silent delegate fallbacks) |
| **Outputs & Validation** | Raw & formatted assistant text, finish reason (`stop`/`max_tokens`/`error`/`oom`), P0 validation result (`PASS`/`FAIL`/parity %), P1 quality scores (ROUGE/judge/accuracy) |

### 5.7 System Health Telemetry & Perfetto Trace Integration

#### Tier 1: Continuous Lightweight Telemetry (Default On, 100–500 ms)
Extends Pocket Chat's [`SystemHealthMonitor.kt`](../../android/app/src/main/kotlin/dev/localchat/mobile_llm_app/SystemHealthMonitor.kt) with ADB-privileged sampling (no root required):

- **Memory:** App RSS (`VmRSS`), Peak HWM (`VmHWM`), **PSS / USS / Native Heap / Graphics-Vulkan / Swap** (`dumpsys meminfo`), Device Available & Total RAM, Major/Minor Page Faults (`mmap` thrashing), PSI pressure stalls.
- **Compute & Clocks:** Total & **per-CPU-cluster utilization (%)**, **per-cluster CPU frequencies (MHz)** (directly surfaces DVFS thermal throttling), GPU utilization (%) & clock (MHz), Google Pixel Tensor EdgeTPU / Qualcomm HTP / NPU utilization & clock (reported honestly as `N/A` if vendor-restricted).
- **Thermal & Power:** Android thermal status (`NONE`..`SHUTDOWN`), battery temp (°C), SoC/CPU/GPU/skin thermal zone temps (°C), battery current (`mA`), voltage (`mV`), instantaneous wattage (`W`), **Energy per Token (`mJ/tok`)**, and **Tokens per Watt (`tok/s/W`)**.

#### Tier 2: Perfetto System Tracing & Out-of-the-Box Deep-Linking (P0/P1)

- **FR-7.1 Built-In Perfetto Presets (P0):** Selectable per config (plus custom `.pbtx` upload):
  - `off`: Tier 1 telemetry only.
  - `standard`: `linux.ftrace` (`sched_switch`, `sched_waking`, `cpu_frequency`, `cpu_idle`, `rss_stat`, `mm_event`), `linux.process_stats`, `linux.sys_stats` (`meminfo`, `devfreq`), `android.gpu.memory`, and harness `atrace` markers.
  - `power_rails`: Adds `android.power` (hardware ODPM power rails for CPU/GPU/TPU/DDR milliwatt breakdown on Pixel & supported devices) + thermal ftrace.
  - `native_alloc` *(diagnostic)*: Optional `heapprofd` native heap profiler (tagged as high-overhead, excluded from pure speed rankings).
- **FR-7.2 Synchronized Inference Phase Markers (P0):** Both `app` harness and instrumented native runs emit `atrace` / Perfetto `TrackEvent` slices (`model_load`, `pmllm_decrypt`, `lora_swap`, `vision_encode`, `prefill`, `decode_loop`, `token_emit`) so Perfetto timelines map 1:1 to inference stages.
- **FR-7.3 Trace Retention Policies (P0):** Configurable per run (`all`, `representative_only`, `first_and_anomalies`, `anomalies_only`) with `zstd` compression and disk budget pruning so large sweeps don't exhaust desktop storage.
- **FR-7.4 Out-of-the-Box Perfetto UI Deep-Link (P0):**
  - Desktop daemon serves local trace blobs over localhost (via `ui.perfetto.dev` `postMessage` bridge and/or Perfetto's local HTTP RPC protocol on `127.0.0.1:9001`) — **zero trace data is ever uploaded to external servers**.
  - Clicking **"Open in Perfetto UI"** on any run, turn, or ITL latency spike opens Perfetto UI in the browser/window **pre-zoomed to the exact timestamp window** (`visStart`/`visEnd`) of that event.
- **FR-7.5 Automated PerfettoSQL KPI Extraction (P1):** Run bundled `trace_processor_shell` queries automatically post-pull to extract structured metrics directly into desktop reports:
  - Per-phase CPU scheduling efficiency & spin-barrier oversubscription detection.
  - Prime / Big / Little CPU core residency % during prefill vs. decode.
  - Hardware ODPM power rail breakdown (`mW` and `mJ/tok` per subsystem: CPU, GPU, TPU, DDR).
  - Exact thermal clock-throttling onset timestamp & % of peak frequency retained.
  - Major page-fault stall duration during model load & decode.

### 5.8 Validators (P0) & Quality Evaluation Pipeline (P1 Next Step)

| Phase | Evaluators | Purpose |
| --- | --- | --- |
| **P0 (MVP) — Lightweight Deterministic Validators** | `valid_json`, `json_schema`, `regex_match`, `exact_match`, `substring_check`, **`token_parity_vs_baseline`** (diff output tokens against a reference run at `temp=0, seed=42` to verify KV quant / speculative decoding / App-vs-Native equivalence) | Fast, offline, zero-cost correctness guardrails bundled into every performance sweep. |
| **P1 (Next Step) — Pluggable Quality & Accuracy Suite** | **LLM-as-a-Judge** (configurable local or API judge model + structured rubric scoring), **ROUGE (ROUGE-1/2/L)**, **BLEU / chrF**, **BERTScore**, **Perplexity**, **Standard Accuracy Benchmarks** (MCQ/QA: MMLU, GSM8K, HellaSwag, TruthfulQA, Multimodal VQA accuracy), and custom Python scorer plugins | Unlocks true **Speed vs. Quality**, **RAM vs. Quality**, and **Energy vs. Quality** Pareto frontiers across quantizations (`Q2` vs `Q4` vs `Q8`) and models. |

### 5.9 Reporting, Analytics, Visualization & Export

- **FR-9.1 Per-Run Statistical Report (P0):**
  - Full Provenance Header (Device HW, Accelerators, OS/Driver/Engine SW versions, Harness mode & flags, Model SHA-256, Dataset hash, Effective Config, Environment badges & Drift Warnings).
  - Statistical Summary Table across all inference, memory, thermal, and power metrics: **Count, Mean, Std, CV%, Min, P50 (Median), P90, P95, P99, Max**.
  - Synchronized Multi-Track Time-Series Charts (shared crosshair/zoom): Instantaneous Decode tok/s & ITL scatter, App RSS/PSS/Device Free RAM, CPU (total + per-cluster) / GPU / NPU-TPU load & clocks, Thermal zones, Power draw, and Perfetto phase bars with deep-link buttons.
  - Per-Item / Per-Turn Drill-Down Table with output inspection, validator badges, and error/logcat viewer.
- **FR-9.2 Cross-Run & Cross-Device Comparison Lab (P0):**
  - Compare `2..N` runs across phones, models, engines, configs, **App vs. Native CLI**, or SDK revisions.
  - Automatic **Provenance & Config Diff Matrix** highlighting exactly what differed between runs.
  - Side-by-side ratios (`1.85×`), percentage deltas, and statistical significance tests (Welch's t-test / Mann-Whitney U when `N ≥ 5`) + visual regression highlights.
  - **Pareto Frontier Charts (P1):** Interactive scatter plots (*Decode tok/s vs. Peak RSS*, *Tok/s vs. mJ/tok*, *TTFT vs. Prompt Length*, and in P1 *Quality Score vs. Tok/s*).
- **FR-9.3 Export & Sharing (P0/P1):**
  - **P0:** GitHub-flavored **Markdown** (PR & engineering-log ready), **JSON / JSONL**, **CSV**, **Parquet**, and self-contained reproducible **Run Bundles (`.mllmrun.zip`)** containing Experiment YAML + Provenance + Metrics + Health Samples + compressed `.perfetto-trace` files.
  - **P1:** Self-contained interactive **HTML Report** (single shareable file with embedded charts).
- **FR-9.4 Headless CLI & CI/CD Gate (P0/P1):**
  - `mllm-prof devices` — list fleet & HW/SW fingerprints.
  - `mllm-prof run experiment.yaml --out ./results/` — execute full multi-phone matrix headlessly.
  - `mllm-prof compare baseline/ candidate/ --fail-on-regression ttft:+10%,tps:-5%` — CI regression gate.

---

## 6. Data Model & Provenance Schema

Immutable snapshot entities ensure historical benchmarks remain trustworthy even after phone OS updates, engine upgrades, or dataset edits:

```mermaid
erDiagram
    EXPERIMENT ||--o{ RUN : contains
    DEVICE_SNAPSHOT ||--o{ RUN : executed_on
    SOFTWARE_SNAPSHOT ||--o{ RUN : ran_with
    MODEL_ARTIFACT ||--o{ RUN : evaluated
    RUN_CONFIG ||--o{ RUN : configured_by
    DATASET_SNAPSHOT ||--o{ RUN : fed_by
    RUN ||--o{ ITEM_EXECUTION : records
    ITEM_EXECUTION ||--o{ HEALTH_SAMPLE : samples
    ITEM_EXECUTION ||--o{ TOKEN_TIMESTAMP : logs
    ITEM_EXECUTION ||--o| PERFETTO_TRACE : links
    ITEM_EXECUTION ||--o{ EVALUATION_SCORE : scored_by

    EXPERIMENT {
        string id PK
        string name
        string matrix_yaml
        datetime created_at
    }
    DEVICE_SNAPSHOT {
        string id PK
        string platform
        string serial
        string alias
        string model
        string soc
        json cpu_topology
        json gpu_npu_caps
        float total_ram_mb
    }
    SOFTWARE_SNAPSHOT {
        string id PK
        string os_version
        int sdk_int
        string build_fingerprint
        string kernel_version
        string harness_mode
        json engine_versions
        json attestation_report
    }
    MODEL_ARTIFACT {
        string sha256 PK
        string model_id
        string format
        string quant
        int bytes
        json companion_shas
    }
    RUN {
        string id PK
        string status
        datetime started_at
        string actual_backend
        json summary_stats
        json drift_warnings
    }
    ITEM_EXECUTION {
        string id PK
        int iteration
        bool is_warmup
        string status
        float ttft_ms
        float prefill_ms
        float decode_tps
        float peak_rss_mb
        float energy_mj_per_tok
    }
    PERFETTO_TRACE {
        string id PK
        string format
        string file_path
        int compressed_bytes
        json extracted_sql_metrics
    }
    EVALUATION_SCORE {
        string id PK
        string evaluator_type
        string metric_name
        float score
        bool passed
        json detail
    }
```

---

## 7. Desktop UX & Key Views

Engineering-focused desktop layout (Web-UI inside Tauri/Electron shell, with persistent left nav rail and bottom live-fleet bar):

1. **Fleet & Devices:** Attached phones grid/table, live vitals, deep Hardware/Software/Accelerator Inspector drawer, Wireless ADB pairing wizard, and on-device Model Cache Manager.
2. **Models & Datasets:** Local model catalog (auto-parsed GGUF/LiteRT/ONNX/PTE headers + SHA-256), Native CLI binary registry, and dataset browser (prompts, multimodal previews, validators).
3. **Matrix Builder:** Visual `Phone × Run-Config` assignment matrix with Cartesian generator, per-cell overrides (including `harness.mode` flag toggle), thermal/hygiene sidebar, preflight validation badges (Green / Amber / Red OOM), and synced YAML editor.
4. **Live Monitor:** Concurrent per-phone swimlanes with active item progress, live sparklines (tok/s, RAM, Temp), thermal cooldown timers, pause/skip/cancel controls, and real-time logcat error drawer.
5. **Run Report & Trace Explorer:** Provenance header, KPI cards, percentile table, synchronized multi-track charts (ITL + Health + Clocks + Power + Perfetto phases), per-item output/validation drill-down, and one-click **"Open in Perfetto UI"** deep-link.
6. **Compare & Regression Lab:** Multi-run comparison table with automatic HW/SW/Config diff highlighting, App-vs-Native overhead view, statistical significance badges, Pareto scatter plots, and Markdown/HTML/CSV/Bundle export.

---

## 8. Cross-OS Roadmap: iOS Support Plan

While MVP is **Android-first** (ADB + Perfetto), the daemon and schema are explicitly designed so **iOS** adds cleanly without breaking existing experiment specs or report schemas:

| Layer | Android (MVP) | iOS (Planned Phase 3) |
| --- | --- | --- |
| **Device Transport** | `AdbTransport` (USB + Wireless TCP/mDNS) | `IosTransport` (`xcrun devicectl` on macOS + `libimobiledevice` / `pymobiledevice3` for cross-platform discovery & port forwarding) |
| **HW/SW Fingerprinting** | `getprop`, `/proc/cpuinfo`, Vulkan probe, `devfreq`, `dumpsys` | Apple SoC (A-series / M-series), GPU family & Metal feature set, Apple Neural Engine (ANE) generation, RAM, iOS version & build, `NSProcessInfo.thermalState` |
| **On-Device Harness** | Pocket Chat Android APK (`app`) + arm64 native CLI (`native_cli`) | Pocket Chat iOS harness (`app`, sharing Flutter `EngineRuntime` + Metal/CoreML backends) + macOS/iOS XCTest-driven runner |
| **System Health & Deep Tracing** | `SystemHealthMonitor` + ADB sysfs + **Perfetto** (`.perfetto-trace`) | iOS Mach `task_info` footprint + Metal/Thermal state + **Apple Instruments (`xctrace`)** / `sysdiagnose` mapped into the same `TraceArtifact` (`format: "xctrace"`) & unified KPI schema |

---

## 9. Non-Functional Requirements

- **Zero-Perturbation Guarantee:** On-device harness renders no live charts/lists during inference. Tier 1 telemetry overhead must stay **< 1.5% CPU** and **< 2% decode tok/s delta** vs. unmonitored execution. High-overhead diagnostics (`heapprofd`) are explicitly tagged and visually separated from speed comparisons.
- **Cross-Platform Desktop:** Linux (`x64`/`arm64`), macOS (`arm64`/`x64`), and Windows (`x64`) with auto-detected or bundled `adb` and Perfetto `trace_processor_shell`.
- **Concurrency & Scale:** Orchestrate **up to 16 attached phones** concurrently; query **100,000+ item executions** locally in SQLite/Parquet with sub-second UI response.
- **Fault Tolerance:** Per-item incremental persistence; automatic recovery from phone OOM/ANR/crash or transient USB disconnect without aborting sibling phones.
- **Offline-First & Privacy:** 100% local data storage; Perfetto deep-links stream traces strictly locally to the browser without uploading prompts, outputs, proprietary `.pmllm` models, or traces to any remote server.

---

## 10. Phased Delivery Roadmap

### Phase 1 — MVP (Android-First Multi-Device Workbench)
- Core profiling daemon (Python or Rust) + Web-UI desktop shell (Tauri/Electron) + CLI `mllm-prof`.
- Android USB & Wireless ADB fleet management + comprehensive HW/SW/Accelerator fingerprinting.
- **Dual on-device harness (`app` + `native_cli`) via config flags** (Pocket Chat 4-engine harness + `llama-cli`/`llama-bench` native adapter).
- Content-addressed (SHA-256) model & dataset sync + `Phone × Run-Config` Matrix Builder (UI + YAML) with parallel multi-phone scheduling, thermal cooldown gate, and OOM recovery.
- Tier 1 telemetry (in-app + ADB sysfs clocks/PSS/power) + Tier 2 Perfetto capture (`standard` & `power_rails` presets, `atrace` phase markers, **out-of-the-box Perfetto UI deep-linking**).
- P0 lightweight deterministic validators (`valid_json`, `json_schema`, `regex`, `exact_match`, `token_parity_vs_baseline`).
- Per-run statistical reports, synchronized time-series charts, cross-run comparison (including App-vs-Native diff), and Markdown/JSON/CSV/Parquet/Run-Bundle export.

### Phase 2 — Quality Evaluation Suite & Deep Trace Analytics (P1)
- **Quality & Accuracy Evaluator Plugins:** LLM-as-a-Judge (local/API judge + rubrics), ROUGE (1/2/L), BLEU, BERTScore, Perplexity, and standard accuracy benchmarks (MMLU, GSM8K, VQA) + **Speed/RAM/Energy vs. Quality Pareto plots**.
- Automated **PerfettoSQL** extraction via embedded `trace_processor_shell` (ODPM power rail `mJ/tok` breakdown, Prime/Big/Little core residency, spin-barrier contention detection, page-fault stalls).
- Additional native CLI adapters (`LiteRT-LM` C++ CLI, `ExecuTorch`, `ONNX GenAI`), multimodal audio/vision dataset pipelines, CI regression gate (`mllm-prof compare --fail-on-regression`), and self-contained interactive HTML reports.

### Phase 3 — iOS Support, Lab Hardware & Future Flutter Desktop (P2)
- **iOS physical device support** (`devicectl` / `idevice`, iOS Pocket Chat harness, Metal/ANE fingerprinting, `xctrace` Instruments trace ingestion).
- Optional **Flutter Desktop UI** client attaching to the core daemon API (converging with Pocket Chat's desktop roadmap).
- External power-measurement hardware integration (Monsoon Power Monitor / programmable VBUS USB hubs) and optional team-wide benchmark leaderboard archive.

---

## 11. Risks, Hardware Constraints & Mitigations

| Risk / Constraint | Mitigation |
| --- | --- |
| **USB charging skews battery temp & power draw** | Support Wireless ADB handoff (unplug USB during tests), tag every run with `charging_state` & `usb_powered`, and prefer Perfetto ODPM component power rails where supported (Pixel Tensor). |
| **OEM / SELinux counter restrictions** | Use ADB shell privileges for `/proc/stat`, `cpufreq`, `dumpsys meminfo`, and Perfetto `traced`; display `N/A` honestly when vendor kernels omit GPU/NPU sysfs nodes. |
| **Perfetto capture overhead distorts throughput** | Default to Tier 1 telemetry or `representative_and_anomalies` Perfetto retention; tag Perfetto preset in every run and warn when comparing runs with mismatched trace overhead. |
| **USB hub bandwidth saturation on multi-phone model push** | Cap concurrent `adb push` streams (e.g., max 2 parallel transfers) during sync while keeping actual offline inference 100% parallel across all devices. |
| **Silent Android OOM kills (`LMKD`)** | Track harness PID/heartbeat over ADB; inspect `dumpsys activity exit-info` and `logcat` on unexpected drop to accurately tag `OOM_KILLED` vs. `NATIVE_CRASH`, then auto-restart and resume the phone's queue. |
| **Native CLI output format drift across engine versions** | Version each `native_cli` adapter parser alongside captured binary `--version` and SHA-256, and run a 1-prompt smoke check during preflight. |
