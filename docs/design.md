# Local multimodal chat app design

**Proposed for implementation · 25 November 2026**  
Android ships first. A user imports Gemma 4 E2B or E4B, attaches a photo, asks a question, and can reopen the conversation and ask about the same photo in airplane mode. This interaction is the acceptance test for the architecture. The [implementation plan](implementation-plan.md) starts with it on a physical phone.

## Runtime decision

Use one Flutter app and the maintained `flutter_gemma` package family. Google’s Flutter guide still uses that name. Its publisher has discontinued the old package and moved development to `flutter_edge_ai`. Register the engine that matches the installed model files. [Google’s Flutter guide](https://developers.google.com/edge/litert-lm/flutter) · [Publisher’s migration notice](https://pub.dev/packages/flutter_gemma)

| Model the user selects | Flutter integration | Role in the product |
| --- | --- | --- |
| Local HauhauCS Gemma 4 E2B or E4B GGUF and matching F16 projector | `flutter_edge_ai` + `flutter_edge_ai_llama` (llama.cpp through llamadart) | Primary Android release path. Start with Q2 for each size. Identify Q8 as a separate install and qualify it on higher-memory hardware. |
| Gemma 4 E2B-IT or E4B-IT in a compatible `.litertlm` bundle | Same Flutter API + `flutter_edge_ai_litertlm` | Reference path for Android and candidate for iOS and web. Identify these as distinct instruction-tuned models in the picker. |
| Another small model, initially the local Qwen3 0.6B GGUF | Existing GGUF engine and a new catalog entry if its template passes | P2 test of extensibility. A text-only entry should need zero changes to the chat UI or database schema. |

The first two rows have different weights and packaging. The app must preserve the user’s selected model identity. LiteRT-LM consumes compiled bundles. Choosing its C++ API still requires compatible model assets. For native GGUF, the Flutter connector already exposes a projector resolver and modality probes. Start there. A direct llama.cpp/libmtmd binding is justified if a reproducible Flutter binding gap prevents an exact pair from passing. A direct LiteRT-LM binding is justified for a required feature on the bundle path. Either change fits behind the same Dart contract. [LiteRT-LM engine](https://pub.dev/packages/flutter_edge_ai_litertlm) · [GGUF connector and projector contract](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/advanced_usage.md) · [Google’s C++ API](https://developers.google.com/edge/litert-lm/cpp)

## Model files on this workstation

The source directory is `~/workspace/ai_models/gguf/uncensored/`. Both Gemma folders contain HauhauCS **Aggressive** fine-tunes. All four weight files have GGUF v3 headers, architecture `gemma4`, an embedded chat template, and a declared 131,072-token context. Each folder’s projector declares both `gemma4v` vision and `gemma4a` audio encoders. These are facts about the files. Mobile memory limits, image quality, and audio input still need device measurements. [E2B model card](https://huggingface.co/HauhauCS/Gemma-4-E2B-Uncensored-HauhauCS-Aggressive) · [E4B model card](https://huggingface.co/HauhauCS/Gemma-4-E4B-Uncensored-HauhauCS-Aggressive)

| Local variant | Weights | Matching projector | Total on disk |
| --- | ---: | ---: | ---: |
| E2B Q2_K_P | 2.80 GiB | 0.92 GiB | 3.72 GiB |
| E2B Q8_K_P | 4.69 GiB | 0.92 GiB | 5.61 GiB |
| E4B Q2_K_P | 4.13 GiB | 0.92 GiB | 5.05 GiB |
| E4B Q8_K_P | 7.57 GiB | 0.92 GiB | 8.50 GiB |

Figures use measured byte lengths and include one copy of each file in the pair. The two quants of a given size can share its projector. A phone also needs room for an external source copy if present, engine caches, the database, and attachments. Runtime RAM must account for the decoder, encoder, KV cache (the attention state from previous tokens), temporary buffers and Flutter. Disk size alone cannot determine eligibility.

### Local fixture fingerprints

Use these SHA-256 values to recognize the supplied artifacts even when a picker renames them. They identify the workstation copies used for this design. Catalog downloads also need a trusted upstream revision and digest.

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| E2B Q2_K_P | 3,009,448,896 | `c9213a33b16d513482790bb7092243f783a450e35f7deca584a41e0470afdb97` |
| E2B Q8_K_P | 5,036,057,536 | `dfee358c38cc41419dd538d9afe2e22245738c752a2e6b5adb9a6654cf30d67b` |
| E2B mmproj F16 | 985,570,240 | `628b7e999f89beef70b32396ae84f59c096e867747d7901f0134064ff672e290` |
| E4B Q2_K_P | 4,431,882,208 | `1292d4767733de9e182a9bfd274d371103f0695cc0ca1f5f6678e5a855942d42` |
| E4B Q8_K_P | 8,133,226,464 | `a4c4177f9fd7e3f56522675afb742f079a53f9226195b7db5e9888c872f053da` |
| E4B mmproj F16 | 990,288,832 | `debad39ab9c1152ab67695a674fb35e8375b2320c57bfd5075835d3ccb16c7db` |

## Release scope and user experience

| Priority | Target | User experience |
| --- | --- | --- |
| P0 | Android arm64 phone | Import, verify, activate and remove models. Stream text replies, stop or retry, and send a photo with a question. Browse, rename, resume and delete local chats. Set a model’s prompt and generation defaults. |
| P1 | Android and iOS speech | Record a short utterance and receive an answer. Offer editable dictation and optional spoken replies when suitable local speech components are available. |
| P1 | Native iOS and mobile PWA | Reuse Android’s core workflows on qualified devices. The PWA installs to the home screen and can reopen offline. Publish the browser/model combinations that can run inference. |
| P2 | macOS, Windows, Linux and additional small models | Reuse the UI, storage and inference contracts. Add desktop file selection, packaging and model profiles, with a compatibility record for each supported combination. |

**First launch.** Open Models when there is no usable install. The import screen shows the model name, quant, required companion, bytes to copy and available space. On Android the user can transfer the files to Downloads over USB and select them through the system document picker. A workstation path is a development fixture. A phone receives streams from content URIs. Read imports in chunks into app-owned storage. [Android Storage Access Framework](https://developer.android.com/training/data-storage/shared/documents-files)

**Chat.** New chat opens with the active model’s name and profile. The composer offers text, a photo picker, an attachment preview with Remove, and Send. P0 accepts one image per user turn. An image-only send uses an explicit default question, “Describe this image,” shown in the transcript. Show loading, processing image, generating and stopped states. Model management and history stay reachable when a model fails to open. Use accessible names for attachment actions, let screen readers announce completion, and keep Stop reachable with the keyboard open. [Android photo picker](https://developer.android.com/training/data-storage/shared/photo-picker)

**History and switching.** Order chats by last activity. Each chat keeps its model revision and effective settings. Selecting another model starts a new chat by default. Reopening an old one restores its original model or offers to reinstall that revision. The transcript and attachment thumbnails remain readable after model removal. Deleting a chat removes its messages, attempts and unreferenced media.

## Shared Flutter architecture

Start with a single Flutter project. Keep domain types and orchestration in plain Dart. Put Flutter views in feature folders and integrate packages at the edge of the app. Extract a Dart package when a second consumer actually needs one. The OS runners contain build settings, permissions and small platform integrations. A single composition root chooses providers and storage drivers.

```mermaid
flowchart TD
    UI["Chat, History, Models and Settings screens"] --> UC["Dart chat and installation controllers"]
    UC --> RT["Inference runtime contract"]
    UC --> DB["Chat and catalog repositories"]
    UC --> FS["Artifact and attachment store"]
    UC --> IO["Media and speech interfaces"]
    RT --> EA["Shared Flutter Edge AI adapter"]
    EA --> GG["llama.cpp + matching GGUF projector"]
    EA --> LT["LiteRT-LM bundle"]
    DB --> SQL["Drift over native SQLite or SQLite WASM"]
    FS --> OBJ["Private files or origin storage"]
    IO --> DEV["Native or browser implementations"]
```

| Proposed location | Responsibility |
| --- | --- |
| `lib/domain/` | Immutable model and artifact IDs, ordered message parts, roles, capabilities, parameter definitions, generation events and typed failures. |
| `lib/application/` | Chat, history, installation and profile controllers. Own turn ordering, cancellation, context selection and transaction boundaries. Dependencies enter through constructors. |
| `lib/features/{chat,history,models,settings}/` | Adaptive layouts and view state. Subscribe to the same controllers at every screen size. |
| `lib/inference/` | One Edge AI lifecycle and streaming adapter. GGUF registration/pairing and LiteRT bundle registration are the engine-specific pieces. |
| `lib/data/` | Drift tables, migrations, queries, catalog definitions, content-addressed file ownership and recovery. Share SQL and repository code. |
| `lib/platform/` and `lib/app/` | Native and web implementations for file access, capture, playback, free space and memory signals. Wire dependencies here through conditional imports. |

### Runtime contract and model catalog

The following is the **app-owned interface sketch**. It defines the boundary a replacement engine must satisfy. Implementation can wrap existing plugin handles directly.

```dart
abstract interface class InferenceRuntime {
  Future<RuntimeSupport> probe(ModelInstall install, DeviceProfile device);
  Future<LoadedModel> load(ModelInstall install, LoadOptions options);
}

abstract interface class LoadedModel {
  Future<ChatSession> open(SessionOptions options, List<Turn> retainedHistory);
  Future<void> close();
}

abstract interface class ChatSession {
  Stream<GenerationEvent> generate(UserTurn input, GenerationOptions options);
  Future<void> stop();
  Future<void> close();
}
```

`Turn` holds a role and an ordered list of `TextPart`, `ImagePart` or `AudioPart`. Binary parts contain an app-owned asset ID and MIME type. The adapter resolves native paths or browser handles only when it opens the input. `GenerationEvent` carries text deltas, optional usage, or a terminal reason (completed, output limit, cancelled or failed). Count only visible assistant output in the transcript. Translate upstream cumulative text to deltas when necessary. Resolve exactly one terminal outcome per attempt, including when the plugin throws or closes its stream unexpectedly.

Each catalog revision carries a stable model ID, publisher/fine-tune, variant/quant, engine and format, required artifacts by role and digest, prompt template source, profile defaults, and candidate capabilities by platform. Keep optional distribution URL, upstream commit and license information with the artifact. The install record carries the chosen local handles. A device qualification record adds OS/ABI, engine version, backend, window, measured limits and validated modalities. Compute available controls from the intersection of manifest, engine, device probe and qualification. For GGUF, supply the matching local projector through `projectorResolver`, request image support when loading and enable it in the session. For LiteRT, open the correct bundle with its encoder support. [GGUF integration guide](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/advanced_usage.md) · [LiteRT engine configuration](https://pub.dev/packages/flutter_edge_ai_litertlm)

## Sending and restoring a multimodal turn

1. The media service reads the selected image, checks decoded dimensions and MIME type, applies EXIF rotation, strips location metadata, and downscales to a tested encoder limit. Begin testing with JPEG/PNG and a 1,024-pixel long edge. Bound decoded pixels before full allocation. Store the normalized image once and derive a small thumbnail. A decode failure leaves the draft editable.
2. The controller validates the selected revision and its image capability. Finalize the file in private storage, then commit the user turn, its ordered parts and a pending assistant attempt together. A unique submission ID makes double taps and retries safe. A failed file write leaves no committed dangling reference.
3. Build the effective context from the system instruction, complete recent turns and the current input. Reserve output tokens, template overhead and media slots. Use the runtime tokenizer when available and a conservative per-image allowance otherwise. Remove oldest complete user/assistant pairs first. An oversized current turn stays editable with a concrete smaller-input suggestion. Keep the complete on-disk transcript and indicate when older turns are outside the model window.
4. Reuse the warm session only if model, profile, media capabilities and retained prefix match. Send the new turn once. On cold start, context trimming or setting changes, rebuild with retained role-tagged history including the image bytes. Use the engine’s history/prefill API so restoring a previous assistant message never generates a second answer. A missing retained attachment gives the user a repair or new-chat choice.
5. Stream deltas into the view. Checkpoint the visible partial answer at a bounded interval, initially 500 ms, and commit terminal status immediately. Stop signals the underlying engine and preserves the partial text with a Stopped label. A cancelled or interrupted attempt stays visible and is excluded from future context by default. Retrying the same user turn creates a new attempt. Only the selected completed answer enters history.
6. Serialize load, generate, stop and unload through one runtime coordinator. Identify every callback by its attempt ID. On chat/model switch, stop and await quiescence before releasing handles. After an OS kill, mark pending attempts interrupted and reopen from the database. Invalidate the live session after errors or cancellation so engine-specific partial-history behavior cannot alter the next prompt.

## Local data and model installation

Use Drift over SQLite with foreign keys and versioned migrations. Native clients open the database on a background isolate. Web uses Drift’s SQLite WASM worker. Store large media and weights separately and use stable IDs in rows. Only the database opener and object store differ by platform. [Drift platform support](https://drift.simonbinder.eu/platforms/) · [Drift web setup](https://drift.simonbinder.eu/platforms/web/)

| Record | Essential fields and relationships |
| --- | --- |
| Model revision and install | Immutable model/variant revision, engine, template/profile version. An optional install joins to artifact IDs by role. Removing an install preserves revision metadata referenced by chats. |
| Artifact and installation job | Digest, byte size, private storage key and verification state. Job ID, expected artifacts, stage and progress. A unique digest allows two quants to use one projector. |
| Model profile | Model revision, factory defaults, nullable user overrides and revision. Distinguish inherited, explicitly empty and custom system instructions. |
| Chat | ID, title, model revision, profile snapshot, created and last-activity timestamps. Index last activity for the history screen. |
| User turn and part | Chat ID, monotonic sequence, unique submission ID and selected assistant attempt. Input parts use an ordinal plus text or asset ID. Enforce unique turn and part ordering in their respective parents. |
| Generation attempt | Parent user turn, attempt ID, state, visible output, effective settings, runtime/backend identity, timestamps and optional usage/error. Construct the assistant turn for display and replay from the selected attempt. This keeps a single stored copy of each answer. |
| Media asset | Asset ID, digest, MIME, normalized byte length, dimensions or duration, storage key and thumbnail key. Foreign keys identify references before collection. |

**Install lifecycle.** Pick files or explicitly download a catalog revision. Preflight disk space, including temporary copies made by a picker or plugin. Stream into a staging area while hashing. Check length, digest, GGUF role/architecture or LiteRT bundle metadata, and companion compatibility. Promote verified objects and commit all references as one ready install. Coordinate app and plugin installation so exactly one component owns each final object and its deletion. Measure whether the locked plugin copies an imported file. If it does, use its managed weight handle and budget transient space. Show bytes and allow cancellation during large transfers.

**Recovery and removal.** On restart, reconcile persisted jobs, verified files and engine registrations. Resume a catalog download only when revision, range and validator still match. For an interrupted picker import, offer reselect and restart. Verify a replacement before activating it. Lock deletion against an active load or install, release the session, and garbage-collect only unreferenced objects. Preserve user-owned source files. A missing or wrong projector disables photo input and identifies the expected companion. Text-only use requires a successful text probe.

**Privacy.** Chat, models and media processing stay local. Network use is limited to an explicit model download or initial PWA asset installation/update. Exclude prompts, chats, assets, weights and database journals from cloud backup. Configure Android backup rules and iOS backup exclusion for sensitive files. Use private app storage and OS data protection. Ordinary SQLite is readable to a party with access to unlocked app storage. Keep diagnostics local and limited to model IDs, timings, byte counts and error codes. [Android backup controls](https://developer.android.com/identity/data/autobackup)

## Prompts and generation parameters

Resolve settings field by field. A new chat starts with model defaults, then applies saved per-model overrides. Copy the result into the chat. A chat override takes effect on its next generation and is recorded with that attempt. Editing a model’s default affects future chats. Provide “Use model defaults” for a deliberate reset and show the resolved values before sending. Preserve a deliberately blank prompt. Pass the system role once through the runtime’s template mechanism. An engine that cannot express a system instruction must expose that limit.

| Setting | Application rule |
| --- | --- |
| System prompt | Edit the model default or override it in a chat. An initial prompt for the local profiles could be “Answer clearly. When I attach an image, describe what you can see and say when a detail is unclear.” Rebuild the session when this changes. |
| Temperature, top-p, top-k, seed | Validate against the adapter’s supported range. Use the local model cards’ 1.0, 0.95 and 64 as initial sampling suggestions. Keep seed optional. Use bundle defaults for LiteRT when available. |
| Context window and max output | Start the spike at 2,048 total tokens and a 256-token reply budget. Report the window actually accepted. Adjust the supported choices by measured device tier. |
| Backend and modality | Begin with one loaded model and a CPU baseline where supported. Offer a tested accelerator profile and show the actual backend. Turn on vision for image chats. Load audio only on qualified P1 routes. |

The adapter declares whether a change applies at generation, session-open or model-load time. The LiteRT plugin documents a sampler retained from the first generation of a loaded engine. Reload and restore context when that behavior applies. Confirm the effective value before the UI reports a successful change. For settings the backend cannot honor, show the reason at the control. [LiteRT sampling and context behavior](https://pub.dev/packages/flutter_edge_ai_litertlm)

## Porting decisions

**iOS.** Reuse the same screens, native SQLite schema and inference adapter. Adapt document/photo picking, app support paths, file protection, microphone permission and audio interruptions. Determine the deployment floor from the actual engine set. Test on physical iPhones, including memory pressure when opening the projector. Validate SwiftPM/native-library coexistence when shipping both providers in one target. [GGUF platform packaging](https://pub.dev/packages/flutter_edge_ai_llama) · [LiteRT platform setup](https://pub.dev/packages/flutter_edge_ai_litertlm)

**Mobile PWA.** Treat installable UI, durable storage and local inference as three distinct deliverables. Ship a manifest, icons and a versioned offline service worker. Cache the shell, workers and required JS/WASM assets on the app origin. Keep model installs apart from the versioned shell cache, check origin quota and request persistence, and handle eviction on startup. Use asset references throughout shared code. Where the engine supports it, stream weights into origin-private storage. Check secure context, required isolation headers, worker startup and WebGPU adapter limits before offering Download. Verify an actual model allocation and generation after install. [Flutter web FAQ](https://docs.flutter.dev/platform-integration/web/faq) · [Storage quotas and eviction](https://developer.mozilla.org/en-US/docs/Web/API/Storage_API/Storage_quotas_and_eviction_criteria)

The documented GGUF web connector buffers model data and recommends models below approximately 2 GB. The smallest local Gemma weight already exceeds that. The initial PWA inference candidate is the publisher’s **Gemma 4 E2B-IT WebGPU LiteRT export**, with its streaming install path. Show its identity before installation. The web engine reserves image slots for the whole conversation. Enforce that budget across restored and new images and offer a fresh chat when it fills. Qualify text, image turns, image follow-ups and offline cold reload in a named mobile browser. If the browser cannot run it, keep history and management available and explain the device limit. [GGUF web limits](https://pub.dev/packages/flutter_edge_ai_llama) · [LiteRT web engine and model selection](https://pub.dev/packages/flutter_edge_ai_litertlm)

**Speech.** P1 means push-to-talk input and opt-in spoken replies. Prefer direct audio input for a qualified model/projector pair, with an audio attachment and text answer. In dictation mode a local recognizer produces editable text before Send. Use dictation as the fallback when direct audio is unavailable, and label the chosen mode. Keep recording, normalization to the engine’s PCM requirements, and playback behind platform interfaces. Request microphone access on use, bound the clip length, stop on interruption, and delete unsent clips on discard. Use only an installed offline TTS voice for read-aloud. Device/browser qualification covers each capability independently.

**Desktop and new models.** macOS, Windows and Linux reuse the native storage implementation and the Flutter layouts with a persistent history sidebar on wide screens. Package the correct native library for each OS/ABI and qualify CPU before enabling accelerators. For another compatible GGUF, add one manifest, model-specific defaults and a fixture. For a new format, implement the runtime boundary and pass the same contract tests. Native C++ access, if needed, should expose a narrow C ABI with owned handles and explicit buffer lifetimes, leaving storage and chat orchestration in Dart.
