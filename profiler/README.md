# Mobile LLM Profiler (Desktop)

**Mobile LLM Profiler** (*Pocket Profiler*) is a desktop multi-device benchmarking and profiling workbench for on-device LLMs and Multimodal LLMs. It lives inside `mobile_llm/profiler/` with its own independent documentation (`profiler/docs/`), cleanly separated from Pocket Chat's root [`../docs/`](../docs/).

- **Stack:** Python 3.11+ Core Profiling Daemon (`FastAPI` + `SQLite WAL` + `mllm-prof` CLI) + **Tauri v2** Desktop Shell (`React` + `TypeScript` + `Vite`). A future **Flutter Desktop** client can attach to the same local daemon API.
- **Harnesses:** Supports **both** Mode A (`harness.mode: app`, Pocket Chat 4-engine instrumented APK via `tool/profiler_harness.dart`) and Mode B (`harness.mode: native_cli`, standalone arm64 CLI binaries like `llama-cli` / `llama-bench`) via config flags.
- **Platforms:** Android-first (USB & Wireless ADB + Perfetto tracing with zero-upload `ui.perfetto.dev` deep-linking); **iOS support** (`devicectl` + Apple Instruments `xctrace`) is planned for Phase 3.
- **Evaluation:** P0 ships deterministic validators (`valid_json`, `json_schema`, `regex`, `exact_match`, `token_parity`); **P1 next step** adds LLM-as-a-Judge, ROUGE, BLEU, BERTScore, and standard accuracy benchmarks.

## Documentation

- [Product Requirements Document (PRD)](docs/prd.md)
- [Technical Architecture & API Contract](docs/architecture.md)
- [Experiment Manifest JSON Schema](schemas/experiment.schema.json)

## Quick Start

### 1. Python Core Daemon & CLI (`mllm-prof`)

```sh
cd profiler/daemon
uv venv && uv pip install -e ".[dev]"

# Run the automated test suite
.venv/bin/pytest -v

# Start the local daemon (add --mock to explore with the 3-phone lab fleet without USB phones)
.venv/bin/mllm-prof serve --mock

# Or run a multi-phone matrix headlessly from CLI
.venv/bin/mllm-prof devices --mock
.venv/bin/mllm-prof validate ../examples/sample_experiment.yaml --mock
.venv/bin/mllm-prof run ../examples/sample_experiment.yaml --mock --out ./out_reports
```

### 2. Web-UI & Tauri v2 Desktop App

```sh
cd profiler/ui
npm install

# Browser dev mode (proxies /api and /ws to Python daemon on :8765)
npm run dev

# Production Web-UI build
npm run build

# Native Tauri v2 desktop window (auto-spawns Python daemon on launch)
# Linux prerequisite: sudo apt install libwebkit2gtk-4.1-dev libgtk-3-dev libayatana-appindicator3-dev librsvg2-dev
npm run tauri dev
```

### 3. On-Device Mode A Harness (Pocket Chat Android APK)

```sh
# From repository root (mobile_llm/)
flutter build apk --release --target-platform android-arm64 -t tool/profiler_harness.dart
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

## Subproject Layout

```text
profiler/
├── README.md
├── docs/
│   ├── prd.md                     # Product Requirements Document (v1.0)
│   └── architecture.md            # Technical architecture, API & Perfetto deep-link spec
├── schemas/
│   └── experiment.schema.json     # Declarative experiment YAML JSON Schema
├── datasets/                      # Built-in JSONL benchmark & validation suites
├── examples/
│   └── sample_experiment.yaml     # Multi-phone Phone x Run-Config matrix example
├── daemon/                        # Python FastAPI daemon, SQLite store, ADB/Perfetto, CLI & pytest
└── ui/                            # React + TypeScript + Vite Web-UI + src-tauri/ Rust shell
```
