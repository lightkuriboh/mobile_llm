# Android verification

On 26 November 2026 the exact E2B and E4B HauhauCS Q2_K_P GGUF files and matching F16 projectors passed the paired-image probe in airplane mode. The Android Studio Pixel 10 Pro XL emulator used API 37, arm64, an 8 GiB guest allocation and the CPU backend. Each pair was tested separately. The runner verified both file hashes before loading the model.

| Model | First image and restored follow-up | Swapped image and restored follow-up | Whole first response for images 1 and 2 |
| --- | --- | --- | --- |
| E2B Q2_K_P | Blue square on the left, red circle on the right | Red circle on the left, blue square on the right | 15.5 s and 8.6 s |
| E4B Q2_K_P | Blue square on the left, red circle on the right | Red circle on the left, blue square on the right | 15.4 s and 15.1 s |

The timer covers runtime setup and generation of the first answer to each image. Each follow-up reopened the runtime and replayed the saved image and exchange. The two image runs per model provide a functional check. Phone memory requirements, thermal behavior and latency percentiles still need physical-device measurements. Q8 variants and the upstream LiteRT models have catalog entries and remain outside this measured set.

## Vietnamese inference

On the same emulator in airplane mode, the probe used the Vietnamese default system prompt and asked for the shape and color on the left, then on the right after reopening the runtime. Both models generated accented Vietnamese.

| Model | Fixture results | Whole first response for images 1 and 2 |
| --- | --- | --- |
| E2B Q2_K_P | Correct on the first image and both restored follow-ups. On the swapped image, it reported red and used “quả cầu (circle)” for the shape, then incorrectly called the fixture Japan’s flag. | 9.5 s and 10.0 s |
| E4B Q2_K_P | Correct shape and color on both first answers and both restored follow-ups. The 64-token cap cut off the summary of the first answer after it had identified the shape and color. | 28.4 s and 18.3 s |

## Interactive release app

The E2B Q2 weights and projector imported through Android’s document picker. The release app accepted a photo and identified the blue square in English offline. After a force-stop and relaunch, it reopened the conversation and identified the red circle from the saved photo without a new attachment.

Switching the app to Vietnamese kept the existing English transcript and persisted across a force-stop. In a new Vietnamese chat, sending the photo without text submitted “Hãy mô tả ảnh này.” and generated a Vietnamese description. The description named both shapes and included an inconsistent opening phrase that called both shapes circles.

The app and both variants of the qualification runner built in release mode. Flutter analysis passed. Seven automated tests covered model pairing, local persistence, cancellation, duplicate sends, cold-start replay, model defaults, and Vietnamese decimal input and accented chat titles.

## Qwen on Android and iOS

On 26 November 2026 the Android ARM64 emulator in airplane mode and the iPhone 16 Pro simulator on iOS 18.4 ran the local Qwen GGUF files through llama.cpp on CPU. The Qwen3.5 probe verified the older weights, corrected the tokenizer metadata in the app-owned copy, and verified the matching projector.

| Model | Android | iOS simulator |
| --- | --- | --- |
| Qwen3.5 2B Q4_K_M | Correct target shape and color on both first responses and both reopened follow-ups. The first response also mentioned the right-hand shape. | Correct shape and color on both first responses and both reopened follow-ups. |
| Qwen3 0.6B Q8_0 | Answered Hà Nội in Vietnamese. | Answered Hà Nội in Vietnamese. |

Qwen3.5 incorrectly answered Ho Chi Minh City to the capital question on both emulators. The image tests used simple synthetic fixtures. Physical-device and GPU results remain pending.

## ExecuTorch text probe

On 27 November 2026, the Qwen3 0.6B XNNPACK model and tokenizer matched the published checksums. The native app adapter generated “Thủ đô của Việt Nam là Hà Nội.” on the Android ARM64 emulator with airplane mode enabled and Wi-Fi off, and on the iPhone 16 Pro simulator on iOS 18.4. Both reported XNNPACK. The Android ARM64 release and ARM64 iOS simulator app also built. This was a single text turn. The statistics units, database migration, engine switching and grouped UI passed 35 Flutter tests with 92.09% line coverage. Physical device performance remains unmeasured.

## LoRA sideload smoke test

On 27 November 2026, the Android arm64 emulator imported a synthetic rank-one GGUF adapter via the system document picker. The Vietnamese UI showed its metadata name and allowed it to be selected in Chat settings. Qwen3 0.6B completed a CPU reply with airplane mode on and Wi-Fi off. The adapter tensors were zero-valued. Trained-adapter behavior and performance remain unmeasured.

## Multimodal Testing Hub upgrade (1 December 2026)

Verified on `Pixel_10a` AVD (API 37, `arm64-v8a` translated on `x86_64`, 5.7 GiB guest RAM) with the arm64 release APK (`156.2 MB`, `llamadart 0.23.1`, `litertlm_dart 0.20.0+3`, `flutter_edge_ai_onnx 0.10.1`, `flutter_edge_ai_speech 0.7.0`, `executorch_flutter`):

### Before vs. After (`Qwen3 0.6B · Q8_0`, warm Turn 2, CPU)

| Metric | Baseline (`llamadart 0.20.8`) | Upgraded (`llamadart 0.23.1` + KV reuse + `enableThinking: false`) | Delta |
| --- | --- | --- | --- |
| Decode speed | 3.41 tok/s | 17.83 tok/s | **5.23× faster** |
| App TTFT | 2333.41 ms | 1128.63 ms | **−51.6%** |
| Engine TTFT | 2312.92 ms | 1075.77 ms | **−53.5%** |
| Prefill time | — | 1065.03 ms | Newly reported |
| Cached KV tokens | — | 47 / 75 (62.7%) | Warm prefix reuse |
| Peak RSS | — | 1943.89 MB | Live `/proc/self/status` |

### Verified feature journeys

- **Schema v3 → v4 live upgrade**: Upgrading in-place (`adb install -r`) preserved existing chats and inference runs without data loss.
- **LoRA hot-swapping (`llama.cpp`)**: Imported `qwen3_06b_test_lora.gguf` and swapped via the Chat quick-swap chip with ~51 ms overhead (no base weight reload), generating at 14.88 tok/s with `LoRA:f0b95787` persisted in statistics.
- **Custom sideload + external drafter speculative A/B**: Imported `smollm2-360m-instruct-q8_0.gguf` (368.5 MiB) via **Add custom model** and `SmolLM2-135M-Instruct-Q2_K_L.gguf` (84.1 MiB) via **Draft / MTP models**. Benchmark Lab ran deterministic A/B parity (`temp=0, seed=42`): Baseline OFF = 14.52 tok/s vs. External Draft = 3.17 tok/s with native acceptance telemetry (`Acc 21.9%`), and N-gram speculative A/B on `SmolLM2 135M` = 12.88 tok/s → 11.37 tok/s.
- **Proprietary `.pmllm` vault (attestation + obfuscation + zero-disk FD)**: Packed `SmolLM2-135M-Instruct-Q4_K_L.gguf` (100.57 MiB) with `tool/pack_proprietary_model.py` (chunked AES-256-GCM + byte-rotate/XOR obfuscation, zero plaintext headers). Live Android Keystore attestation reported `SOFTWARE`, 3-cert chain, APK signing SHA-256; `strictHardware` policy correctly blocked import on the emulator, while `standardDevice` re-wrapped the DEK into Android Keystore in `noBackupFilesDir/vault/` and streamed inference via `memfd_create` + `setModelFromFileDescriptor` at 22.8 tok/s (5.8 s cold total).
- **Speech & Localization**: Android offline TTS (`com.google.android.tts`) initialized cleanly and spoke replies; **Speech** tab and **Tiếng Việt** localization rendered cleanly with zero logcat exceptions.
- **Automated quality gates**: `flutter analyze` (0 issues), `flutter test --coverage` (65/65 passed), `python3 tool/check_coverage.py` (90.82%, ≥ 90% required).

### Pass 2 live benchmarks (1 December 2026, `156.5 MB` arm64 release APK)

- **Live thermal & hardware diagnostics**: Reported `Cores: 4`, `Vulkan: 1.4.0`, `Thermal: NONE (25.0°C)`.
- **Structured JSON adherence (`Qwen3 0.6B · Q8_0`, `responseFormat: json_object`)**: Passed `JSON: VALID` cold (`7.42 tok/s`, `15.4 s`) and warm (`7.84 tok/s`, `11.6 s`).
- **KV cache precision A/B (`Qwen3 0.6B · Q8_0`)**: `F16` = `9.11 tok/s` (`TTFT 1421 ms`, `KV 31`), `Q8_0` = `8.55 tok/s` (exact output parity), `Q4_0` = `8.84 tok/s`.
- **Core-aware CPU thread scaling sweep (`SmolLM2 135M (Proprietary Vault)`, optimized `ROR3_LUT` + `Os.ftruncate` + heap zeroization)**: `1 thread` = `7.28 tok/s` (`16.7 s`, `644 MB`), `2 threads` = `11.32 tok/s` (`10.5 s`, `651 MB`), `4 threads` = `10.70 tok/s` (`9.6 s`, `651 MB`), `Auto` = `11.63 tok/s` (`8.7 s`, `TTFT 3135 ms`, `661 MB`) with 0 logcat errors.
- **Pass 2 automated gates**: `flutter analyze` (0 issues), `flutter test --coverage` (65/65 passed), `python3 tool/check_coverage.py` (91.15%, ≥ 90% required).

### Pass 3 live verification (2 December 2026, `156.3 MB` arm64 release APK on `Pixel_10a`, API 36)

- **Schema v4 → v5 live upgrade**: In-place `adb install -r` preserved all prior chats, custom models (`smollm2-360m`), and proprietary vault entries (`SmolLM2 135M`) with 0 exceptions.
- **Background Foreground Service & Download Queue**:
  - Verified `Qwen2.5 0.5B · ONNX INT4` resolved via `OnnxHuggingFaceResolver` and streamed inside `ModelDownloadService` (`isForeground=true`, `foregroundId=4107`, `types=dataSync`, `channel=pocket_model_downloads`, `PARTIAL_WAKE_LOCK 'PocketChat:ModelDownload'`, `isFrozen=false`) while app was sent to Home (`KEYCODE_HOME`) and screen turned off (`KEYCODE_POWER`).
  - Verified multi-item **Download queue (2)** (`Gemma 4 E2B · Q2_K_P · Weights` + queued `#2` `Image projector`) with live Models tab badge (`2`), non-blocking UI, and clean service teardown on cancel.
- **Gemma 4 Q4_K_P catalog**: Confirmed `Gemma 4 E2B · Q4_K_P` (`3.21 GiB`) and `Gemma 4 E4B · Q4_K_P` (`5.00 GiB`) appear under `HauhauCS Aggressive · llama.cpp`.
- **Copiable Formatted & Raw Chat Text**: Verified selectable `FormattedMessageText` and one-tap **Copy** + **Copy raw** actions on both user input bubbles and assistant output bubbles with `"Copied to clipboard."` feedback.
- **Persistent In-Memory Model Manager**: Preloaded `SmolLM2 135M (Proprietary Vault)` from the RAM manager sheet (`App RAM: 363 MB → 615 MB`, `Device RAM left: 1.82 GB → 1.67 GB / 3.82 GB`), confirmed model stayed resident across **New conversation** (`CPU · 19.4 tok/s · TTFT 1707 ms · 648 MB · 25.0°C` with zero reload), and verified **Unload** reset state cleanly to `No model in RAM`.
- **System Health Overtime Visualization (History)**: Opened **System health** directly from the **History** tab on the newly completed chat and verified live overtime curves and summary cards (`App RAM: 644 MB peak / 637 MB avg`, `Device RAM left: 1.59 GB min / 3.82 GB total`, `CPU: 99.3% peak / 81.0% avg`, `Thermal: 25.0°C NONE`, `Pixel TPU` detected on `Pixel_10a` with honest `N/A` SELinux note).
- **Pass 3 automated gates**: `flutter analyze --no-fatal-infos` (0 errors/warnings), `flutter test --coverage` (78/78 passed), `python3 tool/check_coverage.py` (91.15%, ≥ 90% required).
