# Mobile LLM Profiler — Technical Architecture

**Stack:** Python 3.11+ Core Profiling Daemon (`FastAPI` + `uvicorn` + `SQLite WAL` + `Pydantic v2` + `mllm-prof` CLI) + **Tauri v2** Desktop Shell wrapping a **React + TypeScript + Vite** Web-UI.

---

## 1. Component Boundaries

| Component | Path | Responsibility |
| --- | --- | --- |
| **Core Profiling Daemon** | `profiler/daemon/` | Device discovery & fingerprinting, SHA-256 model/dataset sync, dual-harness execution (`app` & `native_cli`), Tier 1 + Perfetto Tier 2 collection, statistical aggregation, validators, SQLite persistence, report export, and localhost REST/WebSocket API. |
| **Headless CLI** | `mllm-prof` (`profiler/daemon/src/mllm_profiler/cli.py`) | Standalone automation & CI/CD entrypoint (`serve`, `devices`, `validate`, `run`, `compare`, `export`, `demo`) sharing the exact engine & database as the desktop UI. |
| **Desktop Web-UI + Tauri Shell** | `profiler/ui/` & `profiler/ui/src-tauri/` | Native desktop window auto-launching/connecting to `http://127.0.0.1:8765`, presenting Fleet, Models/Datasets, `Phone × Run-Config` Matrix Builder, Live Multi-Phone Monitor, Synchronized Report & Trace Explorer, and Comparison Lab. |
| **Mode A Android Harness** | `tool/profiler_harness.dart` | Headless/minimal-UI Flutter entrypoint built on Pocket Chat's real `EngineRuntime` (all 4 engines + `.pmllm` vault), `SystemHealthService`, `ArtifactStore`, and `ProprietaryVaultService`, controlled over `adb forward tcp:<local> tcp:18765`. |
| **Mode B Native CLI Harness** | `profiler/daemon/src/mllm_profiler/harness/native_cli_harness.py` | Pushes arm64 binaries (`llama-cli`, `llama-bench`, `litert-cli`, custom runners) to `/data/local/tmp/mllm_profiler/bin/`, executes over `adb shell`, and parses timing/throughput/token stats into the unified `ItemExecution` model. |

---

## 2. On-Device Harness Control Protocol (Mode A — `app`)

When running in `harness.mode: "app"`, the desktop daemon maps an isolated local port per phone via `adb -s <serial> forward tcp:<host_port> tcp:18765` and speaks JSON/HTTP to `tool/profiler_harness.dart`:

- `GET /health` → `{ "status": "ok", "harnessVersion": "1.0.0", "engines": ["llamaCpp", "liteRtLm", "onnx", "execuTorch"] }`
- `GET /device` → `{ "hardware": DeviceHardwareInfo, "attestation": AttestationReport, "memory": DeviceMemoryStats }`
- `GET /models` → Installed model IDs, paths, and SHA-256 digests
- `POST /run` → Executes a single prompt or multi-turn conversation with full `Profile` settings, capturing per-token timestamps (`token_timestamps_ms`), `RuntimeMetrics`, `HealthSample[]`, and `atrace` slices (`model_load`, `vision_encode`, `prefill`, `decode_loop`, `lora_swap`), returning normalized JSON.
- `POST /unload` → Explicitly releases the resident model & KV cache (`cold_model_reload` mode).

---

## 3. Perfetto Trace Capture & Out-of-the-Box Deep-Linking

1. **Capture:** Before a traced run/item, `PerfettoManager` pushes a generated `.pbtx` config (`standard`, `power_rails`, or `native_alloc`) to `/data/local/tmp/mllm_profiler/trace.pbtx` and starts `adb -s <serial> shell perfetto --txt -c ... -o /data/misc/perfetto-traces/mllm_<id>.perfetto-trace`.
2. **Pull & Compress:** After the item completes, the daemon stops Perfetto cleanly (`SIGINT`), pulls the trace, compresses it (`zstd` / `gzip` fallback), stores metadata in `perfetto_traces`, and optionally runs `trace_processor_shell` PerfettoSQL queries when installed.
3. **Zero-Upload Deep-Link to Perfetto UI:**
   - The daemon serves raw trace bytes at `GET /api/traces/{trace_id}/raw` with CORS enabled for localhost & `https://ui.perfetto.dev`.
   - Clicking **"Open in Perfetto UI"** in the desktop report fetches the local trace `ArrayBuffer` directly in the UI, opens `https://ui.perfetto.dev/#!/?visStart=...&visEnd=...`, performs the official Perfetto `PING` / `PONG` `window.postMessage` handshake, and posts `{ perfetto: { buffer, title, fileName } }` locally — **never uploading traces to any remote server**.

---

## 4. REST & WebSocket API Contract (Daemon `:8765`)

- `GET /api/health` — Daemon health, capabilities (`adb`, `trace_processor_shell`, `mock_mode`), version.
- `GET /api/devices` — Live fleet list (USB + Wireless ADB + optional Mock lab fleet) with HW/SW snapshots & vitals.
- `POST /api/devices/wireless` — Pair/connect Wireless ADB (`host:port` or one-click `adb tcpip` handoff).
- `POST /api/devices/mock` — Enable/disable built-in realistic 3-phone mock lab fleet (`Pixel 10 Pro`, `Galaxy S25`, `Budget 6GB`) for offline UI/workflow testing.
- `GET/POST /api/models` — Local model & native CLI binary catalog (auto-parses GGUF v3 headers & SHA-256).
- `GET/POST /api/datasets` — Dataset catalog, preview items, and JSONL import.
- `POST /api/experiments/validate` — Parse `experiment.yaml` / JSON matrix and run preflight compatibility checks (RAM/OOM risk, storage, backend/MTP support, `threads > cpuCores` warning).
- `POST /api/experiments/run` — Launch parallel multi-phone experiment execution; returns `experiment_id`.
- `POST /api/experiments/{id}/control` — `pause`, `resume`, `cancel` (global or per-device `serial`).
- `GET /api/experiments`, `GET /api/experiments/{id}` — Experiment history and run status.
- `GET /api/runs`, `GET /api/runs/{id}` — Full run report (provenance snapshots, summary stats, drift warnings, items, health samples, token ITL timestamps, Perfetto trace refs).
- `GET /api/runs/{id}/export?format=markdown|json|jsonl|csv|bundle` — Export formatted reports or `.mllmrun.zip`.
- `POST /api/compare` — Compare `run_ids[]` with automatic HW/SW/Config diff matrix, speedup ratios, p-values, and Pareto coordinates.
- `GET /api/traces/{trace_id}/raw` — Stream raw Perfetto trace bytes for deep-linking.
- `WS /ws/events` — Real-time event stream (`fleet_update`, `run_started`, `cell_progress`, `cooldown_tick`, `item_completed`, `run_completed`, `error`).

---

## 5. Planned Extension Points

- **iOS (`transport/ios_stub.py`):** Implements the same `DeviceTransport` ABC using `xcrun devicectl` / `pymobiledevice3` and maps Apple Instruments `xctrace` archives into `PerfettoTrace` (`format: "xctrace"`).
- **P1 Quality Evaluators (`validators.py`):** Implement `BaseEvaluator` for LLM-as-a-Judge, ROUGE-1/2/L, BLEU, BERTScore, Perplexity, and MCQ/VQA benchmarks, persisting rows directly into `evaluation_scores`.
- **Future Flutter Desktop Client:** Connects directly to `http://127.0.0.1:8765/api/*` and `ws://127.0.0.1:8765/ws/events`, sharing the daemon and SQLite store cleanly.
