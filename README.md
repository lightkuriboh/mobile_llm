# Pocket Chat

Pocket Chat runs local text and image conversations with Gemma 4 and Qwen on Android and iOS. Chat history, photos, model files and settings live on the device. Model acquisition is explicit. GGUF imports work offline.

See the [Android operations guide](docs/operations.md) and [iOS operations guide](docs/ios-operations.md) for setup, configuration, and troubleshooting.

Configure [Gemma 4 speculative decoding (MTP)](docs/operations.md#configure-gemma-4-speculative-decoding) or [import a GGUF LoRA adapter](docs/operations.md#import-and-use-a-lora-adapter) on Android or iOS.

## Run on Android

Use Flutter 3.47.4 or a compatible Dart 3.13 SDK, the Android SDK and an arm64 Android device or emulator running API 30 or later.

```sh
flutter pub get
flutter run --release -d <android-device-id>
```

Open **Models** and select **Import weights** or **Download weights** on the desired variant. For a vision GGUF, also install its matching **Image projector**. Qwen3.5 2B supports text and photos. The import-only Qwen3 0.6B supports text. The LiteRT instruction-tuned entries include their encoder in a single bundle. Select **New chat**, attach a photo and enter a question. After installation, conversations work in airplane mode. The first launch of a newly selected model can take time.

The Models screen edits per-model **Defaults**. The settings button in an open chat adjusts that chat’s prompt and sampling parameters. **History** reopens, renames and deletes conversations. Removing weights preserves transcripts. Interrupted attempts remain visible and can be retried.

Pocket Chat supports **English** and **Tiếng Việt**. The globe menu follows the device language by default and saves an explicit selection across launches. New chats use a localized default prompt that asks the model to reply in the language of your message. Existing chats keep their saved prompts and transcripts. You can also set an explicit reply language in the system prompt. Vietnamese sampling fields accept decimal commas.

## Build and test

```sh
flutter analyze
flutter test --coverage
python3 tool/check_coverage.py
flutter build apk --release --target-platform android-arm64
```

The APK is written to `build/app/outputs/flutter-apk/app-release.apk`. This development project uses the Flutter template’s local debug signing key for release-mode testing. Model files are acquired separately. The package lockfile pins the Dart packages. Native build hooks download their upstream binaries during the first build.

## Offline image qualification

The device probe uses the same inference adapter as the app. It checks the model SHA-256, asks about two images with swapped shapes, closes the model after each first answer, then replays the image and the completed turn before asking a follow-up. Use a dedicated emulator or test device. The probe build shares the app ID.

```sh
flutter build apk --release --target-platform android-arm64 -t tool/qualify_android.dart
adb install -r build/app/outputs/flutter-apk/app-release.apk
fixture_dir=/sdcard/Android/data/dev.localchat.mobile_llm_app/files
adb shell mkdir -p "$fixture_dir"
adb push /path/to/weights.gguf /path/to/matching-projector.gguf test/fixtures/1.png test/fixtures/2.png "$fixture_dir/"
adb shell cmd connectivity airplane-mode enable
adb shell am start -n dev.localchat.mobile_llm_app/.MainActivity
adb shell cat "$fixture_dir/results.jsonl"
```

Keep the catalog filenames for probe inputs and test one pair at a time. Fixture 1 has the blue square on the left and the red circle on the right. Fixture 2 reverses them. Check the answer content and the restored follow-ups. A completed stream alone does not establish vision accuracy. The report appends one JSON record per result. Restore the test device’s original connectivity setting afterward and rebuild with the default entry point to use the interactive app.

Add `--dart-define=PROBE_LANGUAGE=vi` to the probe build to ask the questions in Vietnamese. Add `--dart-define=PROBE_USE_INSTALLED_MODELS=true` to reuse the first compatible model in the app’s existing local model directory. The runner still reads the two fixture images from the external files directory.

See the [design](docs/design.md) for artifact identities, the [implementation plan](docs/implementation-plan.md) for the acceptance matrix, and the [verification report](docs/android-verification.md) for measured results.
