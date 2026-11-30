# Pocket Chat Android operations guide

Use this guide to set up a checkout, build and run the ARM64 Android app, install a compatible model, and verify an offline conversation. Pocket Chat stores its messages and images locally. Model files are downloaded or imported separately.

## Toolchain and device setup

| Component | Project requirement |
| --- | --- |
| Flutter | Flutter 3.47.4 was used for the verified build. The project requires Dart 3.13.5 or a compatible newer Dart 3.13 release. |
| Java | Use JDK 17 with the Android build. Flutter can use Android Studio’s bundled JDK if it is compatible with the Gradle wrapper. |
| Android SDK | Install Platform Tools, Command-line Tools, Android SDK Platform 36, and NDK 28.2.13676358 for the verified Flutter version. The app derives compile SDK, target SDK and NDK from Flutter. |
| Device | Use an `arm64-v8a` phone or ARM64 emulator with Android 11 or later (API 30). The functional probe used an 8 GiB ARM64 emulator. A model’s disk size alone cannot establish its peak RAM use. |

From the repository root, check the toolchain and resolve dependencies.

```sh
flutter --version
flutter doctor -v
flutter doctor --android-licenses
flutter pub get
flutter gen-l10n
flutter devices
adb devices -l
```

Flutter populates `android/local.properties` with local SDK paths. The first build may need network access for Dart packages, Gradle dependencies, Flutter engine artifacts and pinned llama.cpp and LiteRT-LM native libraries. Keep `pubspec.lock` when reproducing a build. The generated classes in `lib/l10n/` are rebuilt from the tracked English and Vietnamese ARB files.

For a physical device, enable USB debugging and authorize the workstation. For emulation, start an existing ARM64 virtual device in Android Studio Device Manager. Verify the selected device with:

```sh
adb -s <device-serial> shell getprop ro.product.cpu.abi
adb -s <device-serial> shell getprop ro.build.version.sdk
adb -s <device-serial> shell df -h /data
```

## Build and run

Replace the example device ID with the ID from `flutter devices`. For hot reload, use the first command. For inference checks and representative timings, use release mode.

```sh
flutter run -d <device-id>
flutter run --release -d <device-id>
```

Build and install a standalone APK:

```sh
flutter build apk --release --target-platform android-arm64
adb -s <device-serial> install -r build/app/outputs/flutter-apk/app-release.apk
adb -s <device-serial> shell am start -n dev.localchat.mobile_llm_app/.MainActivity
```

The current release build uses the local debug signing key. Production distribution requires an appropriate signing configuration. Use the same signing key for updates that preserve app data. Replacing an installed app with an APK signed by another key requires migrating or clearing the old installation. Uninstalling or clearing app storage deletes its chats, attachments, language preference and installed models.

## Models and runtime settings

1. Open **Models** and choose the variant. For a local GGUF, import **Weights** and, for a vision model, its matching **Image projector** from Android’s document picker. **Download weights** and **Download image projector** fetch the pinned catalog artifacts. The catalog verifies byte size and SHA-256. The two Gemma GGUF quantizations within each model size share a projector. The LiteRT entries use one bundle each.
2. Allow space for the app-owned copy and any source files still in Downloads. E2B Q2 with its projector uses 3.72 GiB. E4B Q2 with its projector uses 5.05 GiB. Use `adb shell df -h /data` to check space before copying multi-gigabyte files. For USB transfer, stage files with `adb -s <device-serial> push /path/to/file.gguf /sdcard/Download/`.
3. Select **New chat**, send a text question, then attach a photo. If you send an image without text, the app submits a localized request to describe it. Remove source copies from Downloads only after confirming the model is installed and opens.
4. Edit the system prompt, sampling, context window, output limit, seed, or compute backend with **Defaults** for future chats or the sliders icon for the current chat. Existing chats keep their saved settings. Start with CPU, 2,048 context tokens and 256 output tokens. A larger window or an unqualified GPU backend can increase resource use or fail to open.
5. Choose **English**, **Tiếng Việt**, or **Device language** with the globe menu. To request a specific answer language, set it in the system prompt or ask in the message. Vietnamese decimal fields accept commas.

The model catalog lives in [catalog.dart](../lib/data/catalog.dart). Provider setup lives in [runtime.dart](../lib/inference/runtime.dart). Model binaries belong outside Git. Removing a model in the app reclaims its installed artifacts when no other installed variant uses them. The transcript and its attachments stay in History.

### Qwen on Android and iOS

- **Qwen3.5 2B · Q4_K_M** uses llama.cpp. Import the HauhauCS GGUF weights and its F16 projector for photo chat, or download both pinned artifacts from Models. The earlier local GGUF and the current published revision have separate approved checksums. Pocket Chat verifies the earlier file before correcting its GGUF tokenizer type in the app-owned copy. The source file stays intact. [Pinned publisher revision](https://huggingface.co/HauhauCS/Qwen3.5-2B-Uncensored-HauhauCS-Aggressive/tree/2bcf35c1ebf62c837c12c1aa90b578ff4717e831)
- **Qwen3 0.6B · Q8_0** accepts the fingerprinted local Heretic GGUF via Import. It supports text chat. The Models row offers import from an existing file.

The native probe accepts `--dart-define=PROBE_MODEL=qwen35_2b_q4,qwen3_06b_q8` to run both models and `--dart-define=PROBE_LANGUAGE=vi` for Vietnamese. Stage both weight files and the Qwen3.5 projector alongside the image fixtures using the platform-specific probe paths.

Cancelling a download keeps its staged bytes. **Models** shows the downloaded size and offers **Resume download** and **Discard download** for each staged file. Cancelling during verification keeps the staged bytes for the next verification attempt.

## Verify offline inference

Use airplane mode on a test device after the files are installed. Send a question about the image. Force-stop the app, relaunch, and ask a question about the same image without attaching it again.

```sh
adb -s <device-serial> shell am force-stop dev.localchat.mobile_llm_app
adb -s <device-serial> shell am start -n dev.localchat.mobile_llm_app/.MainActivity
```

Restore the device’s previous network setting when finished. Follow the [paired-image qualification procedure](../README.md#offline-image-qualification) for a repeatable E2B/E4B probe and see [observed results](android-verification.md). The probe temporarily replaces the interactive app because it shares the application ID. Build the default entry point again to return to the interactive app.

## Run tests and check coverage

```sh
flutter analyze
flutter test --coverage
python3 tool/check_coverage.py
```

Use Python 3.9 or newer for the coverage checker. Flutter writes the raw report to `coverage/lcov.info`. The coverage checker reports line coverage per handwritten Dart file under `lib/` and fails below 90% or if any handwritten file is missing from the report. The checker excludes generated localization Dart files. Host tests use temporary SQLite databases, mock native plugins and model engines, and serve transfer fixtures on loopback. The device probe verifies native vision inference separately.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `adb devices` shows `unauthorized` | Unlock the phone and accept its USB debugging prompt. Specify a serial when multiple devices are connected. |
| SDK or NDK missing | Recheck `flutter doctor -v`, install the listed components in SDK Manager and confirm Flutter is using the intended SDK. |
| Build dependency download fails | Check access to the host named in the build error and retry after connectivity is restored. Preserve pinned dependencies and checksums. |
| `INSTALL_FAILED_NO_MATCHING_ABIS` | Use an ARM64 Android device or ARM64 emulator image. |
| `INSTALL_FAILED_UPDATE_INCOMPATIBLE` | Check the signing key of the installed app before changing or removing the installation. |
| File verification fails or image attachment is disabled | Match the exact catalog weights and corresponding E2B or E4B projector. Check the source is complete, then retry the import. |
| Model fails to open or the process exits | Try CPU, a smaller context window and E2B Q2. Check storage and capture relevant output from `adb logcat -d -s flutter AndroidRuntime`. Only share logs after reviewing them for sensitive data. |
| Old chats open but Send is disabled | Reinstall the former model variant from **Models** to continue that conversation. |

## Switch engines and review inference statistics

Open the engine menu beside the current model in Chat. It lists installed, ready model variants with their engines. Choosing a variant opens a new chat. Use the sliders in that chat to set the model's supported parameters.

| Engine | Files and acquisition |
| --- | --- |
| llama.cpp | Direct `llamadart 0.23.1` runtime with persistent CPU threadpool, warm KV prefix reuse, multi-LoRA scale (`0.0–2.0`), speculative decoding (`off` / `ngram` / `draft` / `mtp`), KV cache quantization (`f16`/`q8_0`/`q4_0`), Flash Attention, DRY penalty, and `enableThinking` toggle. Import catalog or custom sideload GGUF files + companion `mmproj` projectors. |
| LiteRT-LM | Import or download `.litertlm` bundles. Supports warm session reuse, bundled MTP speculative decoding, native `.tflite` LoRA hot-swapping, direct multimodal vision + audio, and CPU/GPU/NPU backend selection. |
| ONNX GenAI | Download ONNX Runtime GenAI INT4 models from Hugging Face (`Qwen2.5 0.5B · ONNX INT4`, `Phi-4 Mini · ONNX INT4`) via Models. |
| ExecuTorch | Install `.pte` weights and tokenizer JSON from Models. Supports Qwen 3, Llama 3, and Gemma prompt templates on CPU XNNPACK. |

## Benchmark Lab, Speech, and Proprietary `.pmllm` Vault

- **Benchmark Lab** (speedometer icon in the AppBar): Runs reproducible (`temp=0, seed=42`) **Text throughput (Cold vs. Warm KV)**, **Speculative / MTP A/B**, and **LoRA hot-swap A/B** suites alongside live device, Vulkan, memory, and Android Keystore attestation diagnostics, with one-tap JSON export.
- **Speech (Talk to it & Talk back)**: Use the microphone button to dictate offline (Android `SpeechRecognizer` or LiteRT Moonshine Tiny STT installed from **Models → Speech**) or record/attach 16 kHz mono WAV direct audio for Gemma 4 audio models. Enable **Voice replies (TTS)** for sentence-chunked streaming offline speech (Android `TextToSpeech` or LiteRT Matcha-TTS) with automatic barge-in.
- **Proprietary sideload vault (`.pmllm`, proprietary models only)**: Open catalog and standard custom sideloads remain completely open. To protect proprietary sideload weights against file extraction, package them on your workstation with:

```sh
python3 tool/pack_proprietary_model.py pack \
  --input /path/to/model.gguf \
  --output /path/to/model.pmllm \
  --id prop_model_id \
  --label "My Proprietary Model" \
  --policy strictHardware
```

Import the `.pmllm` file via **Models → Import proprietary (.pmllm)**. On Android, `ProprietaryVault.kt` verifies the ECDSA P-256 manifest, checks Android Keystore hardware attestation against the policy (`strictHardware`, `standardDevice`, or `auditOnly`), re-wraps the per-model DEK under Android Keystore AES-256-GCM inside `noBackupFilesDir/vault/`, and decrypts/de-obfuscates weights ephemerally into an anonymous `memfd_create` / unlinked file descriptor (`setModelFromFileDescriptor`) so plaintext weights are never persisted to disk.

The **Inference statistics** button opens the local attempt log and views grouped by model, engine and actual compute backend. Completed attempts feed the aggregate views. Each metric uses its own count of available samples. Standard deviation is the population standard deviation. Median, P90 and P95 use linear interpolation. Deleting a chat deletes its attempt statistics with it.

- Total time and time to first visible text use an app stopwatch. They include runtime setup or model loading when needed.
- Engine TTFT, token counts and tokens per second come from the runtime when reported. Engines may define decode throughput differently.
- LiteRT-LM prefill duration comes from the latest native prefill token count and rate. A dash means a metric is unavailable. ExecuTorch's current streaming Dart API does not expose token counts or native timing, so its rows report app timing and XNNPACK as the actual backend.

CMake is required for the ExecuTorch native build hook. On Android, install a CMake version from SDK Manager. On macOS, install CMake on `PATH`. The first build downloads pinned native libraries. Model binaries remain outside Git.

## Configure Gemma 4 speculative decoding

1. In **Models**, import or download **Gemma 4 E2B-IT · LiteRT** or **Gemma 4 E4B-IT · LiteRT**. The drafter is included in each bundle.
2. For new chats, open **Defaults** on that model card, turn on **Speculative decoding (MTP)**, and tap **Save**.
3. For an existing chat using that model, open **Chat settings**, turn on the same switch, and tap **Save**. The next message reloads the LiteRT model with your setting.

MTP is off by default. The switch is available for these two LiteRT catalog entries. [Google Gemma 4 MTP guide](https://developers.google.com/edge/litert-lm/models/gemma-4)

Compare runs on the same device using the same model, prompt, context, output limit and actual compute backend. Warm up both modes, then record several runs per mode. Open **Inference statistics**, select **By model** or **By compute backend**, and filter by **MTP requested on** or **MTP requested off**. Compare decode tokens per second separately from total latency. The filter records the app's request. Native draft acceptance counters are unavailable in this integration.

For a native text smoke test, select `e2bLite` or `e4bLite` with `--dart-define=PROBE_MODEL=e2bLite` and add `--dart-define=PROBE_TEXT_ONLY=true`. Build once with `--dart-define=PROBE_MTP=false` and once with `--dart-define=PROBE_MTP=true`. Use `--dart-define=PROBE_BACKEND=gpu` on hardware that supports it. The probe reports the requested mode, actual backend, engine TTFT, decode rate and token counts when available.

## Import and use a LoRA adapter

Pocket Chat supports one active GGUF LoRA adapter per chat using llama.cpp on Android and iOS. You can keep multiple adapters installed per model card and switch between them. The app copies adapters locally and can use them offline.

1. Get a standard little-endian GGUF v3 LoRA adapter trained for the exact base checkpoint on your model card. Gemma 4 E2B and E4B need their own adapters. The same applies to Qwen variants and different fine-tunes. If your adapter is in PEFT format, use the upstream converter with the matching base model configuration. [llama.cpp LoRA converter](https://github.com/ggml-org/llama.cpp/blob/master/convert_lora_to_gguf.py)
2. Open **Models**, find the llama.cpp model card and choose **LoRA adapters → Import adapter**. Pick the `.gguf` file from your device. Each file can be up to 512 MiB. The app checks the adapter type and model architecture. llama.cpp checks the tensor names and shapes when it loads the adapter.
3. Select the adapter under **Defaults** for new chats, or **Chat settings** for the current chat. Tap **Save** and send a message to apply it. Choose **No adapter** to return to base-model inference.
4. Use **LoRA adapters** on that model card to remove an adapter. If an existing chat or default profile still selects it, reimport the same file or select a different adapter.

The adapter selection is available on llama.cpp model cards. Use the LiteRT Gemma 4 entries for the app’s MTP feature. [Flutter Edge AI llama.cpp connector](https://flutteredge.ai/docs/llama)
