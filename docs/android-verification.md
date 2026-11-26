# Android verification

On 26 November 2026 the exact E2B and E4B HauhauCS Q2_K_P GGUF files and matching F16 projectors passed the paired-image probe in airplane mode. The Android Studio Pixel 10 Pro XL emulator used API 37, arm64, an 8 GiB guest allocation and the CPU backend. Each pair was tested separately. The runner verified both file hashes before loading the model.

| Model | First image and restored follow-up | Swapped image and restored follow-up | Whole first response for images 1 and 2 |
| --- | --- | --- | --- |
| E2B Q2_K_P | Blue square on the left, red circle on the right | Red circle on the left, blue square on the right | 15.5 s and 8.6 s |
| E4B Q2_K_P | Blue square on the left, red circle on the right | Red circle on the left, blue square on the right | 15.4 s and 15.1 s |

The timer covers runtime setup and generation of the first answer to each image. Each follow-up reopened the runtime and replayed the saved image and exchange. The two image runs per model provide a functional check. Phone memory requirements, thermal behavior and latency percentiles still need physical-device measurements. Q8 variants and the upstream LiteRT models have catalog entries and remain outside this measured set.

The app and qualification runner both built in release mode. Flutter static analysis passed. Five automated tests covered model/projector pairing, database persistence, cancellation and duplicate sends, cold-start replay, and reset of chat settings to saved model defaults.
