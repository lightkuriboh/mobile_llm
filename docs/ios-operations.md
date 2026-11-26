# Pocket Chat on iOS

For Gemma 4 E2B-IT or E4B-IT on LiteRT-LM, follow the [speculative decoding (MTP) setup](operations.md#configure-gemma-4-speculative-decoding). For llama.cpp models, follow the [GGUF LoRA adapter setup](operations.md#import-and-use-a-lora-adapter) and select the adapter from the Files picker.

Pocket Chat uses the shared Flutter interface, SQLite history, model catalog and inference pipeline. The iOS runner adds the Files picker and excludes Application Support, including chat history, attachments and installed weights, from iCloud and computer backups. Catalog model imports verify the exact file size and SHA-256. Files from cloud providers may need to download in the Files app first. Use **On My iPhone** for an offline import.

## Build and run

Use macOS with Xcode, an installed iOS simulator runtime, and Flutter 3.47.4 or compatible. The app targets iOS 16.4 or later. Swift Package Manager supplies the pinned llama.cpp companion, and Dart's native build hook supplies LiteRT-LM. The first build needs network access to resolve and fetch these binaries.

```sh
flutter config --enable-swift-package-manager
flutter pub get
flutter build ios --simulator --debug
xcrun simctl list devices available
flutter run -d <simulator-id>
```

For a physical iPhone, open `ios/Runner.xcworkspace` in Xcode, select the Runner target and configure your signing team and bundle identifier. Enable Developer Mode on the iPhone, then select it in Xcode or use `flutter run --release -d <iphone-id>`. To check device compilation without configuring signing, run `flutter build ios --release --no-codesign`. The simulator uses CPU inference. Use a physical iPhone for Metal, memory pressure, thermal behavior and performance measurements.

## Install a model and verify offline

The shared [Qwen setup notes](operations.md#qwen-on-android-and-ios) describe the supported GGUF files and how they are verified.

1. Place the exact E2B Q2 weights and corresponding image projector listed in the Models tab in Files. Select the import button on each row. The download button can also fetch each pinned artifact, and staged downloads can be resumed or discarded.
2. Select **New chat**. Send a short text question, attach an image from Photos, and ask about its contents. Start with CPU, the default context window and E2B Q2. Model file size does not establish whether an iPhone has enough memory to run it.
3. Turn on Airplane Mode. Force-quit and reopen Pocket Chat, open the same chat from History, and ask a follow-up about the original image. Edit the chat settings and reopen it again to confirm persistence.
4. Use the globe menu to switch between English and Tiếng Việt. Repeat with an accented Vietnamese prompt. The app remembers the selection, and model settings can specify a reply language.

The Android guide covers the shared [coverage commands](operations.md) and troubleshooting. Direct speech, dictation and read-aloud are tracked separately in the [implementation plan](implementation-plan.md).

## Native regression test

After the simulator build prepares the Flutter Swift package, run the native import test on a booted simulator.

```sh
xcodebuild test -workspace ios/Runner.xcworkspace -scheme Runner \
  -destination 'platform=iOS Simulator,id=<simulator-id>' \
  -clonedSourcePackagesDirPath build/ios/SourcePackages
```

## Run the simulator image probe

The probe uses actual Gemma weights and two images with swapped shapes. Build the probe, then install it on a simulator. It uses the same bundle identifier as Pocket Chat, so reinstall the regular build when finished.

```sh
flutter build ios --simulator --debug -t tool/qualify_android.dart \
  --dart-define=PROBE_USE_INSTALLED_MODELS=true --dart-define=PROBE_LANGUAGE=vi
xcrun simctl install <simulator-id> build/ios/iphonesimulator/Runner.app
xcrun simctl get_app_container <simulator-id> dev.localchat.mobileLlmApp data
```

In the reported container, put the exact E2B Q2 catalog weights and projector in `Library/Application Support/models` and put `test/fixtures/1.png` and `test/fixtures/2.png` in `Library/Application Support/qualification`. Launch `dev.localchat.mobileLlmApp` with `xcrun simctl launch <simulator-id> dev.localchat.mobileLlmApp`. Read `results.jsonl` from the qualification directory for the image answers and the follow-ups after reopening the runtime. Omit the language define for English.

### Simulator results

On 26 November 2026, the iPhone 16 Pro simulator on iOS 18.4 launched the app and passed the native import regression test for a matching digest, a wrong digest and cancellation. The E2B Q2 CPU probe verified both model files and produced Vietnamese answers to both images and both restored follow-ups. The first image was described correctly. For the swapped image, the model reported the correct colors but called the circle a sphere and incorrectly associated the fixture with Japan's flag. The two first replies took 34.4 seconds and 15.6 seconds, including model loading. The unsigned iPhone release also built. Physical-device inference and LiteRT-LM model runs still need qualification.
