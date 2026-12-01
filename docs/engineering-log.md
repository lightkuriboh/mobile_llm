# Pocket Chat — Technical Engineering Log

This document records the architectural changes, performance optimizations, security protocols, defects resolved, and empirical device benchmarks across development passes evolving Pocket Chat into a high-performance multimodal mobile LLM testing hub.

---

## Pass 1 — Core Testing Hub Architecture, 4-Engine Upgrade, Speech, and Proprietary `.pmllm` Vault (2026-12-01)

### 1. Baseline Profiling & Bottlenecks Identified

Measured on Android `Pixel_10a` AVD (API 37, `arm64-v8a` via `libndk_translation` on `x86_64`, `Qwen3-0.6B-heretic-abliterated-uncensored.Q8_0.gguf`, CPU backend, Turn 2 warm follow-up):

- **Baseline (`llamadart 0.20.8` via `flutter_edge_ai_llama 0.2.0`)**:
  - Total elapsed: `3840.6 ms`, App TTFT: `2333.41 ms`, Engine TTFT: `2312.92 ms`, Prefill: unreported (`—`), Decode: **`3.41 tok/s`** (72 in / 13 out).
- **Root-cause bottlenecks discovered in codebase audit**:
  1. **Stale `flutter_edge_ai_llama 0.2.0` wrapper** pinned `llamadart ^0.20.1`, blocking upgrade to `llamadart 0.23.1` (persistent CPU threadpool, native speculative decoding + acceptance counters, `setModelFromFileDescriptor`, DRY sampler, KV cache quantization).
  2. **Default `streamBatchTokenThreshold: 8`** buffered 8 tokens before surfacing first visible text, adding artificial App TTFT latency.
  3. **`LocalRuntime.answer()` warm session teardown**: closed `_chat` in `finally` on every turn and re-prefilled the entire conversation history and all prior images on every follow-up turn; `maxNumImages: 1` broke multi-image history.
  4. **`llamadart 0.23.1` default `enableThinking: true`** (caught during live emulator run): Qwen3 emitted ~210 hidden `<think>` tokens before visible output, inflating App TTFT from `1.1 s` to `16.5 s` and breaking warm KV cache prefix reuse across turns.
  5. **UI & Asset issues**: full `ListView` rebuild on every streamed token delta; `instantiateCodec` lacked explicit 1024 px downscale; `inspectGguf` 1 MiB header limit rejected full-vocabulary LLM GGUFs (`SmolLM2`, `Qwen3`, `Gemma 4`); `TextEditingController.dispose()` inside dialog exit animation; dropdown overflow on long policy labels; `StateError` when opening chats referencing deleted custom models.

### 2. SDK & Native Engine Architecture

| Engine | Package / Native Stack | Key Capabilities Added |
| --- | --- | --- |
| **llama.cpp** | Direct `llamadart 0.23.1` + `llamadart_llama_cpp_flutter 0.23.1` (`lib/inference/llama_cpp_runtime.dart`) | Persistent CPU threadpool, warm KV prefix reuse (`reusePromptPrefix: true`), `streamBatchTokenThreshold: 1`, speculative decoding (`off` / `ngram` / `draft` / `mtp`) with native acceptance counters (`BackendPerfContextData`), instant LoRA hot-swap with scale (`0.0–2.0`), multimodal vision + direct audio (`loadMultimodalProjectorSource`), KV cache precision (`f16`/`q8_0`/`q4_0`), Flash Attention, DRY penalty, `enableThinking` toggle, and zero-disk FD loading (`setModelFromFileDescriptor`). |
| **LiteRT-LM** | `flutter_edge_ai_litertlm 1.22.1` / `litertlm_dart 0.20.0+3` (`lib/inference/runtime.dart`) | Fixed warm session reuse (only recreates chat when model/prompt/LoRA/MTP/modality key changes), `maxNumImages: 4`, bundled Gemma 4 MTP speculative decoding, `.tflite` LoRA hot-swapping, direct audio (`Message.audioBytes`), CPU/GPU/NPU backend selection, and `/proc/self/fd/<fd>` proprietary loading. |
| **ONNX GenAI** | `flutter_edge_ai_onnx 0.10.1` (`onnxruntime-android 1.32.0` + `onnxruntime-genai 0.20.0-a`) | Added 4th inference backend (`InferenceEngine.onnx`) with catalog entries `Qwen2.5 0.5B · ONNX INT4` and `Phi-4 Mini · ONNX INT4` acquired via Hugging Face (`installOnnxFromHuggingFace`). |
| **ExecuTorch** | `executorch_flutter` (`lib/inference/executorch_runtime.dart`) | Added multi-family prompt templates (`qwen3Prompt`, `llama3Prompt`, `gemmaPrompt`), app-measured TTFT & token throughput, and proprietary ephemeral loading. |

### 3. Data & Persistence (`lib/data/`)

- **Schema v4 (`lib/data/chat_store.dart`)**: Idempotent `_addColumnIfMissing` migration preserving v1/v2/v3 databases; added `turns.audio`, `attempts.error_detail`, `inference_runs` telemetry columns (`cached_prompt_tokens`, `speculative_mode`, `draft_tokens`, `accepted_draft_tokens`, `lora_id`, `peak_rss_mb`), and `custom_models` table for sideloaded open and proprietary models.
- **Custom & Drafter Sideloading (`lib/data/artifacts.dart`)**:
  - `inspectGguf` (32 MiB bounded header reader) auto-detects architecture, model name, LoRA adapter type, and multimodal vision/audio projectors (`clip.has_vision_encoder` / `clip.has_audio_encoder`).
  - Added `importCustomModel` (`.gguf`, `.litertlm`, `.pte`), `importCustomProjector`, `importDrafter`/`drafters`/`removeDrafter`, and LiteRT `.tflite` LoRA adapter management.

### 4. Offline Speech Pipeline (`lib/speech/speech_service.dart`, `SpeechBridge.kt`)

- **Talk to it**:
  - Offline dictation via Android `SpeechRecognizer` (`EXTRA_PREFER_OFFLINE`) or installable LiteRT Moonshine Tiny INT8 STT (`flutter_edge_ai_speech 0.7.0`).
  - Direct 16 kHz mono 16-bit PCM WAV recording (`AudioRecord` with real-time RMS level metering) and `.wav` file attachment for direct multimodal audio inference.
- **Talk back**:
  - `SentenceSpeechBuffer` strips markdown formatting and segments streaming token deltas at sentence boundaries for low-latency offline playback via Android `TextToSpeech` or LiteRT Matcha-TTS (`AudioTrack` PCM playback), with automatic barge-in when recording or sending.

### 5. Proprietary Sideload Model Vault (`ProprietaryVault.kt`, `proprietary_vault.dart`, `tool/pack_proprietary_model.py`)

Strictly scoped to proprietary `.pmllm` sideloaded models; catalog and open custom models bypass the vault entirely.

- **Binary Container Format (`.pmllm` v1)**:
  - Magic `PMLLM01\0` (8 bytes) | `manifestLen` (u32 BE) | `sigLen` (u32 BE) | UTF-8 JSON manifest | DER ECDSA P-256 signature | obfuscated encrypted payload chunks (`chunkLen` u32 + `iv` 12 B + `AES-256-GCM(obfuscate(chunk))` with AAD = `modelId || chunkIndex`).
  - **Layered anti-extraction obfuscation**: Per-chunk bit rotation (`rot = (chunkIndex * 3 + 1) % 7 + 1`) + SHA-256-derived stream XOR mask applied prior to AES-256-GCM encryption. Zero plaintext GGUF (`47 47 55 46`) or FlatBuffer headers exist on disk.
  - **Key binding on import**: Provisioning PBKDF2-HMAC-SHA256 KEK unwraps the 256-bit DEK once during import; `ProprietaryVault.kt` re-wraps the DEK with a device-bound Android Keystore AES-256-GCM key (`setUnlockedDeviceRequired` / hardware-backed when available) and writes the vault copy into `noBackupFilesDir/vault/` (excluded from Android Auto Backup & ADB backup).
  - **Hardware Attestation (`attest`)**: Generates a fresh EC P-256 key in Android Keystore with challenge nonce, parses ASN.1 DER extension OID `1.3.6.1.4.1.11129.2.1.17` (`attestationSecurityLevel`, `verifiedBootState`, `deviceLocked`), inspects APK signing cert SHA-256, `FLAG_DEBUGGABLE`, emulator heuristics, and root binaries. Policies: `strictHardware`, `standardDevice`, `auditOnly`.
  - **Zero-plaintext-on-disk execution (`openEphemeral`)**: Re-checks live attestation, decrypts & de-obfuscates directly into `Os.memfd_create` (≤ 256 MiB) or an immediately-unlinked anonymous temp FD (> 256 MiB), returns the numeric FD + `/proc/self/fd/<fd>`, and closes the FD immediately after `llama.cpp` `setModelFromFileDescriptor` duplicates/mmaps it.

### 6. UI, Benchmark Lab & Verification Results

- Added [benchmark_lab.dart](file:///home/kuribohkute/Workspace/personal_project/mobile_llm/lib/ui/benchmark_lab.dart) (deterministic `temp=0, seed=42` **Text throughput**, **Speculative / MTP A/B**, and **LoRA hot-swap A/B** suites, hardware/Vulkan/RAM/attestation diagnostics, JSON export), quick control bar (`Spec`, `LoRA`, `Voice replies`), telemetry pills, CSV/JSON export in [inference_stats.dart](file:///home/kuribohkute/Workspace/personal_project/mobile_llm/lib/ui/inference_stats.dart), and full EN/VI localization.
- **Pass 1 Verification Matrix**:
  - `flutter analyze`: **0 issues**
  - `flutter test --coverage`: **65/65 passed**
  - `python3 tool/check_coverage.py`: **3412/3757 (90.82%)** (≥ 90% required)
  - `flutter build apk --release --target-platform android-arm64`: **156.2 MB** clean build
  - **Live Emulator Results (`Pixel_10a`, API 37, 5.7 GiB RAM)**:
    - `Qwen3 0.6B · Q8_0` warm Turn 2: **17.83 tok/s** (5.23× vs 3.41 tok/s baseline), App TTFT **1128.63 ms** (−51.6%), KV hit **47/75**, Peak RSS **1943.89 MB**.
    - LoRA hot-swap (`qwen3_06b_test_lora.gguf`): **~51 ms** swap overhead (no weight reload), **14.88 tok/s**, `LoRA:f0b95787` logged.
    - Custom GGUF + External Drafter A/B (`SmolLM2-360M-Q8_0` + `SmolLM2-135M-Q2_K_L`): Baseline **14.52 tok/s** vs Draft **3.17 tok/s** (`Acc 21.9%`, 100% deterministic token parity).
    - N-gram Speculative A/B (`SmolLM2-135M`): Baseline **12.88 tok/s** vs N-gram **11.37 tok/s**.
    - Proprietary `.pmllm` Vault: `strictHardware` rejected emulator (`SOFTWARE` Keystore); `standardDevice` imported `SmolLM2-135M-Proprietary.pmllm` (100.57 MiB) and ran `memfd` zero-disk inference at **22.8 tok/s**.
    - Live v3 → v4 DB upgrade, offline Android TTS, Speech tab, and Vietnamese (`Tiếng Việt`) UI verified with **0 logcat exceptions**.

---

## Pass 2 — Concurrency/Memory Tuning, Multi-LoRA Stacking, Structured JSON, Thermal Telemetry & Expanded Benchmark Lab (2026-12-01)

### 1. Performance & Security Hardening

- **Optimized Proprietary `.pmllm` Vault (`ProprietaryVault.kt`, `tool/pack_proprietary_model.py`)**:
  - Replaced per-chunk `Cipher.getInstance` / `MessageDigest.getInstance` / `ByteArray` allocations with reused instances and pre-allocated buffers.
  - Replaced per-byte modulo (`i % maskLen`) and bit-shift math with a 256-entry `ROR3_LUT` lookup table and bitmask (`i and 31`) across 100M+ byte payloads.
  - Pre-sized anonymous `memfd` / unlinked descriptors via `Os.ftruncate` / `raf.setLength(plainBytes)` to eliminate repeated page-table growth.
  - Added immediate heap zeroization (`obfPlain.fill(0)`) right after each decrypted chunk is streamed to `memfd` so plaintext weights never linger in ART heap (4 consecutive `.pmllm` opens held peak RSS flat at **644–661 MB**).
  - Added optional manifest license expiration (`expiresAtMs` / `--expires-days` CLI flag) enforced on every `openEphemeral` alongside ECDSA P-256 signature verification and APK signing-cert pinning.
- **Live Android Thermal & Hardware Telemetry (`ProprietaryVault.kt`, `proprietary_vault.dart`, `metrics.dart`, `engine_runtime.dart`)**:
  - Added `PowerManager.currentThermalStatus` (`NONE`..`SHUTDOWN`), `BatteryManager.EXTRA_TEMPERATURE` (°C), and `Runtime.availableProcessors()` (`cpuCores`) to diagnostics, `RuntimeMetrics`, JSON/CSV exports, Chat telemetry pills, and every Benchmark Lab row.
- **`LlamaCppRuntime` Performance Optimizations (`lib/inference/llama_cpp_runtime.dart`)**:
  - Added bounded 256-entry LRU `_tokenCountCache` to avoid redundant FFI `tokenize()` round-trips over unchanged multi-turn history.
  - Enabled unified KV cache (`kvUnified: true`) and exposed configurable `threads` and `batchSize` (`microBatchSize` capped at `min(batchSize, 256)`).
  - **Live defect caught & fixed — ggml spin-barrier oversubscription**: Sweeping `6` threads on a 4-vCPU Android emulator saturated 372% CPU in spinlock contention and stalled. Clamped `numberOfThreads` / `numberOfThreadsBatch` to `Platform.numberOfProcessors` in `LlamaCppRuntime`, made Benchmark Lab's thread sweep dynamically core-aware (`t <= cpuCores`), and added a mid-run **Stop** button.

### 2. Functionality Upgrades

- **Multi-LoRA Stacking (`chat_store.dart`, `llama_cpp_runtime.dart`, `settings.dart`)**:
  - Extended `Profile` with `Map<String, double> extraLoras` and `activeLoras`; `LlamaCppRuntime._syncLoras` applies multiple adapters simultaneously with independent scales without reloading base weights, and surfaces stacked adapter counts (`<primaryId>+N`) in telemetry.
- **Grammar-Constrained Structured JSON Output (`llama_cpp_runtime.dart`, `settings.dart`, `main.dart`)**:
  - Added `Profile.jsonMode` wired to `llamadart`'s `responseFormat: {'type': 'json_object'}` plus a one-tap **`JSON`** toggle chip in the Chat quick-control strip.
- **Expanded Benchmark Lab (`lib/ui/benchmark_lab.dart`)**:
  - Added 3 new reproducible (`temp=0, seed=42`) suites: **KV cache precision A/B (`F16` / `Q8_0` / `Q4_0`)**, core-aware **CPU thread scaling sweep**, and **Structured JSON adherence** (validates output with `jsonDecode` → `JSON: VALID` / `INVALID`), plus one-tap **Copy Markdown table** export alongside JSON.
- **Hands-Free Voice Conversation Mode (`speech_service.dart`, `models.dart`, `main.dart`)**:
  - Added **Hands-free voice (auto-send)** toggle in **Models → Speech**: final offline STT transcripts automatically submit and stream LLM replies into sentence-chunked offline TTS with barge-in.

### 3. Pass 2 Empirical Benchmarks (`Pixel_10a`, API 37, 4 Cores, 5.7 GiB RAM, Thermal `NONE / 25.0°C`)

- **Structured JSON Adherence (`Qwen3 0.6B · Q8_0`, `responseFormat: json_object`)**:
  - Cold: `Total 15378 ms`, `TTFT 9027 ms`, `7.42 tok/s`, `RSS 1944 MB`, **`JSON: VALID`**.
  - Warm: `Total 11552 ms`, `TTFT 5491 ms`, `7.84 tok/s`, `RSS 1948 MB`, **`JSON: VALID`**.
- **KV Cache Precision A/B (`Qwen3 0.6B · Q8_0`, 64 tokens)**:
  - `KV F16`: `9.11 tok/s`, `TTFT 1421 ms` (`KV 31` warm), `Total 8608 ms`, `RSS 1948 MB`.
  - `KV Q8_0`: `8.55 tok/s`, `TTFT 4875 ms`, `Total 12582 ms`, `RSS 1948 MB` (exact output parity at 50% KV RAM).
  - `KV Q4_0`: `8.84 tok/s`, `TTFT 4901 ms`, `Total 12323 ms`, `RSS 1948 MB` (phrasing divergence observable in preview).
- **Core-Aware CPU Thread Scaling Sweep (`SmolLM2 135M (Proprietary Vault)`, 4 consecutive `.pmllm` `memfd` decrypts)**:

| Config | Total (ms) | TTFT (ms) | Decode (tok/s) | Peak RSS (MB) | Thermal |
| --- | ---: | ---: | ---: | ---: | --- |
| `CPU 1 thread` | 16745 | 7857 | 7.28 | 644 | NONE (25.0°C) |
| `CPU 2 threads` | 10549 | 4798 | 11.32 | 651 | NONE (25.0°C) |
| `CPU 4 threads` | 9583 | 3475 | 10.70 | 651 | NONE (25.0°C) |
| `CPU Auto` | **8708** | **3135** | **11.63** | 661 | NONE (25.0°C) |

- **Pass 2 Quality Gates**: `flutter analyze` (**0 issues**), `flutter test --coverage` (**65/65 passed**), `python3 tool/check_coverage.py` (**3634/3987 = 91.15%**, ≥ 90% required), `flutter build apk --release --target-platform android-arm64` (**156.5 MB**), live emulator logcat (**0 exceptions**).

---

## Pass 3 — Background Downloads, Queue, Q4/ONNX Fixes, Copy UX, Persistent RAM Manager & System Health Charts (2 December 2026)

### 1. Android Foreground Background Download Service & Non-Blocking Download Queue
- **Root cause**: Dart-side `HttpClient` downloads ran inside the Activity isolate without an Android Foreground Service, WakeLock, or WifiLock, causing the OS to pause/kill transfers on screen-off or app switch. Meanwhile `ArtifactStore.isBusy` locked every other model card and navigation tab during downloads.
- **Native service (`android/app/src/main/kotlin/dev/localchat/mobile_llm_app/ModelDownloadService.kt`)**:
  - Declared `<service android:name=".ModelDownloadService" android:foregroundServiceType="dataSync" android:exported="false" />` with `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_DATA_SYNC`, `POST_NOTIFICATIONS`, and `WAKE_LOCK`.
  - Maintains a native FIFO `ConcurrentLinkedQueue<DownloadJob>` on a dedicated worker thread, holding a partial `PowerManager.PARTIAL_WAKE_LOCK` (`PocketChat:ModelDownload`) + `WifiManager.WIFI_MODE_FULL_LOW_LATENCY` lock only while transfers are active.
  - Supports multi-redirect HTTP `Range` resume (handling Hugging Face CDN `302` redirects explicitly), native SHA-256 verification, atomic rename, multi-file ONNX directory manifests, and a low-priority silent progress notification with a Cancel action (`pocket_model_downloads` channel).
  - Bridges `enqueueDownload`, `cancelDownload`, `cancelAllDownloads`, `downloadStatus`, and `downloadEvent` callbacks through `MainActivity.kt` (`pocket/files`).
- **Dart queue & UI (`lib/data/artifacts.dart`, `lib/ui/models.dart`, `lib/main.dart`)**:
  - Separated `isImporting` (blocking SAF picker/copy) from `isDownloading` (`_queue.isNotEmpty`), introducing `DownloadTask`, `enqueueDownload`, `enqueueOnnxDownload`, `cancelDownload`, `cancelAllDownloads`, and `syncNativeDownloads` (with full Dart `HttpClient` fallback on host/non-Android).
  - Added the **Download queue** banner card in `ModelsView` (active progress bar, background notice, `#2..#N` queued rows with individual remove buttons, **Cancel all**) and a live queue count `Badge` on the **Models** navigation tab. Other models, Chat, History, and Settings are never greyed out while downloading.

### 2. Gemma 4 E2B & E4B Q4_K_P Options + ONNX Download Fix
- **Catalog (`lib/data/catalog.dart`)**:
  - Added `e2bQ4` (`Gemma 4 E2B · Q4_K_P`, `3,450,277,824 B`, SHA-256 `aa866c1e...c21d`) and `e4bQ4` (`Gemma 4 E4B · Q4_K_P`, `5,369,246,688 B`, SHA-256 `05146429...2486`) from `HauhauCS Aggressive`, sharing `e2bVision` and `e4bVision`.
- **ONNX download root cause & fix (`lib/data/catalog.dart`, `lib/data/artifacts.dart`, `lib/inference/runtime.dart`)**:
  - Previous `installOnnxFromHuggingFace()` failed because `FlutterEdgeAi.installModel(...).fromHuggingFace(repo)` ran before `FlutterEdgeAi.initialize(...)` registered `OnnxEngine`, and `qwen25Onnx` referenced `onnx-community/Qwen2.5-0.5B-Instruct-ONNX-GQA` (which lacks `genai_config.json`).
  - Updated `qwen25Onnx` to `xiaoyao9184/Qwen2.5-0.5B-Instruct-onnx-genai` (`877,989,556 B`) and `phi4MiniOnnx` size to `4,930,563,630 B`.
  - Resolved ONNX file trees directly via `OnnxHuggingFaceResolver().resolve(repo)` (injectable seam for offline unit tests), ordering `genai_config.json` **last** through the unified background queue so partial ONNX installs never appear ready, and passing `files.file(model.weights).path` (`<dir>/genai_config.json`) to `LocalRuntime._loadNativeModel()`.

### 3. Copiable Formatted & Raw Chat Text (Input & Output)
- **Markdown renderer & plain-text extractor (`lib/ui/formatted_message.dart`)**:
  - `FormattedMessageText` renders headings, bullets, fenced/inline code, bold/italic/strikethrough, and `<think>` blocks using `SelectableText.rich` for direct drag-selection on BOTH user input bubbles and assistant output bubbles.
  - `formattedPlainText(raw)` strips Markdown syntax and `<think>` tags to match rendered display text.
- **Chat UX (`lib/main.dart`)**: Added compact **Copy** (formatted plain text) and **Copy raw** (verbatim raw text) actions on BOTH user input bubbles and assistant replies, with localized SnackBar confirmations.

### 4. Persistent In-Memory Model Manager
- **Runtime lifecycle (`lib/inference/runtime.dart`, `llama_cpp_runtime.dart`, `executorch_runtime.dart`, `engine_runtime.dart`)**:
  - Added `ResidentModelStatus` (`loading` / `loaded` / `generating`), `ResidentModelInfo`, and `ResidentModelRuntime` (`residentModel` `ValueListenable`, `preload(model, profile)`, `unload()`).
  - Models remain hot in RAM across **New conversation** resets (ready for instant replies and zero-reload LoRA hot-swapping); Chat status now shows `"Generating…"` rather than `"Opening model…"` whenever the target model is already resident.
- **Management UI (`lib/ui/memory_manager.dart`, `lib/ui/models.dart`, `lib/main.dart`)**:
  - Added live **In RAM** status chip in the Chat quick control bar opening `showMemoryManagerSheet`, pinned `ResidentModelCard` in **Models** (showing active model, engine/backend/KV/context/LoRA chips, live App RAM vs. Device RAM left, **Unload**, **Switch in RAM**), plus per-card **Load into RAM / Unload** buttons on all installed models.

### 5. Low-Overhead System Health Telemetry & History-Viewable Overtime Charts
- **Native sampler (`android/app/src/main/kotlin/dev/localchat/mobile_llm_app/SystemHealthMonitor.kt`, `pocket/health`)**:
  - Captures on-demand point snapshots (`appRssMb`, `peakRssMb`, `deviceUsedRamMb`, `deviceAvailRamMb`, `deviceTotalRamMb`, `cpuPercent` via `/proc/stat` or SELinux-safe core-normalized `/proc/self/stat`, read-only GPU sysfs/devfreq probes, Google Pixel Tensor EdgeTPU detection & sysfs probe, `thermalStatus`, `batteryTempC`). Never fabricates restricted counters (`null` → `N/A`).
- **Recorder & Schema v5 (`lib/inference/system_health.dart`, `lib/data/chat_store.dart`, `lib/application/conversation.dart`)**:
  - `SystemHealthService` records at 500 ms intervals **only** during active inference with zero UI redraws during generation; `ChatStore` schema v5 idempotently adds `inference_runs.health_samples TEXT` and exposes `chatHealthHistory(chatId)`.
- **Overtime Visualizer (`lib/ui/system_health_view.dart`, `lib/main.dart`, `lib/ui/inference_stats.dart`)**:
  - Custom Material 3 `CustomPainter` multi-series charts for **RAM usage over time (MB)** (App RAM + Device RAM left) and **CPU / GPU / TPU load over time (%)** (including Google Pixel TPU series when applicable), turn-selector chips, summary KPI cards, and JSON export — accessible from every **History** chat row, the active **Chat** AppBar/telemetry pill, and **Inference statistics**.
- **Pass 3 Quality Gates**: `flutter analyze --no-fatal-infos` (**0 errors/warnings**), `flutter test --coverage` (**78/78 passed**), `python3 tool/check_coverage.py` (**4963/5445 = 91.15%**, ≥ 90% required), arm64 release APK (**156.3 MB**), live `Pixel_10a` emulator E2E (**0 app exceptions**).
