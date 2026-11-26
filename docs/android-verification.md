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
