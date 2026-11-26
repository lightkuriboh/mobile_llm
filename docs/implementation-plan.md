# Flutter local chat implementation plan

**Proposed for implementation · 25 November 2026**  
The first deliverable is a release-mode Android build that correctly answers a question about an image using the supplied E2B GGUF and projector. Repeat with E4B before investing in the rest of the app. Both are Android P0 targets. Use the local file fingerprints, runtime contract and storage rules in the [design document](design.md).

**Current sequence.** Qualify Qwen3 and Qwen3.5 on the native apps, then evaluate ExecuTorch as the next inference engine. The mobile PWA follows that work.

## Milestones

| Milestone | Depends on | Evidence that closes it |
| --- | --- | --- |
| A · Android model feasibility | Physical arm64 phone, exact model pairs | Offline E2B and E4B image results, known device tiers, binding decision and locked dependency set |
| B · Shared chat and persistence | Runtime contract from A | Streaming, Stop and cold-start recovery through one shared controller |
| C · Model management | File layout and import findings from A | End-user import and catalog install, verification, switching and removal with crash recovery |
| D · Android product integration | B and C | Release build passes persistent image follow-ups, profile changes and device acceptance |
| E · P1 mobile platforms and speech | D | iOS, mobile PWA and speech each pass their own physical-device tests |
| F · P2 desktop and model expansion | B–D and a passing adapter contract | Three packaged desktop builds and a second model family using the same chat flow |

For one Flutter engineer with test phones available, budget **3–5 engineer-days for A**, then revisit the estimate with actual load, memory and binding results. A preliminary allowance is 3–5 days for B, 3–5 for C and 4–7 for D, or **13–22 engineer-days for Android P0** if the existing bindings pass. A new native binding, unavailable test hardware or an unqualified fine-tune needs a new estimate. P1 and P2 can be scheduled independently after Android acceptance.

## A  Prove the exact model and engine combinations

1. **Set up one narrow Flutter integration screen.** Add compatible releases of Flutter Edge AI core and the GGUF connector. Start from the maintainer’s required native build hooks. Build an arm64 release APK, commit the package lockfile and record the Flutter, Dart, plugin, llamadart, native runtime, ABI and OS versions in the test report. Begin with an 8 GiB Android phone for E2B and a 12 GiB or larger phone for E4B if available. These are test candidates. Derive advertised requirements from results. [GGUF provider setup](https://pub.dev/packages/flutter_edge_ai_llama)
2. **Transfer the exact pairs.** Copy the E2B Q2_K_P weights and E2B F16 projector to the first phone over USB. Repeat with E4B Q2_K_P and E4B F16 on the higher-memory phone. Stream from Android’s document picker, then verify lengths and SHA-256 against the six-entry table in the design. Measure peak disk use during import. Run in airplane mode after import. Keep Q8 as a second pass on hardware with headroom.
3. **Prove that pixels reach the model.** Prepare two locally generated images of a blue square and a red circle. Swap which shape is leftmost between the two images. Strip metadata and give the files neutral names. In fresh chats ask the same question, “Which shape is on the left, and what color is it?” Require the answer to change with the pixels. In each chat ask “What was on the right?” without reattaching. Repeat after closing the runtime and restoring history. Store the fixture identity, answer, model digest, projector digest and backend with each result.
4. **Isolate the failure stage.** Check text load/generation first, then projector load, image preprocessing, image prefill, follow-up and cancellation. Try a mismatched projector as a negative case. If the Flutter call fails on a valid pair, test the same inputs with a pinned upstream llama.cpp/libmtmd build on the same phone. If upstream passes, isolate or fix the adapter gap. If upstream fails, investigate model/encoder support or memory before building a custom binding. [llama.cpp multimodal support](https://github.com/ggml-org/llama.cpp/blob/master/docs/multimodal.md)
5. **Exercise the requested LiteRT path.** Load a revision-pinned E2B-IT LiteRT bundle through the publisher’s successor to `flutter_gemma` and run the same fixtures. Include E4B-IT when qualifying that bundle. Give upstream bundles their own IDs. Build a release APK containing both providers and alternate GGUF → LiteRT → GGUF with unload between runs. Configure the GGUF dependency to bring in llama.cpp only, so the LiteRT library has one owner. If packaging fails, isolate the providers in diagnostic builds, fix the linkage, or ship the qualified GGUF path first with the bundle path explicitly deferred. [Flutter package migration](https://pub.dev/packages/flutter_gemma) · [GGUF build hooks](https://pub.dev/packages/flutter_edge_ai_llama) · [E2B LiteRT bundle](https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm) · [E4B LiteRT bundle](https://huggingface.co/litert-community/gemma-4-E4B-it-litert-lm)
6. **Choose the Android support envelope.** Measure release builds with a 2,048-token requested window, a 256-token output cap, and one normalized image per user turn. Start on CPU, then measure an available accelerator. Record cold load, warm time to first visible token, decode speed, peak process memory, startup disk and behavior under repeated turns. Verify actual backend and accepted context. Check the combined providers’ SDK floor from their locked builds. The LiteRT package currently documents Android API 30 and arm64 native support. [LiteRT platform requirements](https://pub.dev/packages/flutter_edge_ai_litertlm)

**Exit decision.** Each Q2 pair must pass the two-image swap and cold-restored follow-up on at least one named physical Android configuration. Publish sizes, runtime versions and limitations per tier. If only E2B works, integration can proceed using it, but E4B remains an open P0 item. A passing upstream IT bundle diagnoses the LiteRT integration and leaves the exact fine-tune test open.

## B  Build the shared chat and local history

1. Implement the ordered message parts, model identity, effective profile, generation events and runtime interfaces from the design. Back the first screen with a fake adapter that emits deterministic chunks, errors and late events after Stop. Replace it through dependency injection with the real adapter from A.
2. Define Drift schema version 1 for revisions, installs, chats, turns, ordered parts, attempts, profiles and assets. Add foreign keys, unique submission IDs and indexes on chat activity and turn order. Store weights and attachment bytes outside SQLite. Keep a schema snapshot and exercise upgrades against a populated fixture as soon as version 2 exists.
3. Implement one send/stop/retry/restore controller. Commit the user turn and attempt before inference, checkpoint partial output, serialize writes, and make terminal transitions idempotent. Restore completed turns through the runtime’s role-aware history input. Include retained image bytes. On an invalid session or trimmed prefix, rebuild once. An input that still cannot fit produces an editable error.
4. Build History and Chat with one observable state model. Include empty state, model identity, stopped/interrupted labels, retry, rename and delete. Test force-stop immediately after Send, during a stream, and after completion. A restart must preserve committed content and mark an unfinished attempt interrupted.

**Exit test.** Close a three-turn chat after stopping its last reply. Reopen it, retry the last turn once, and inspect the context passed to the fake. It must contain one copy of each retained user turn, the selected completed answers and the original system prompt. The prior partial remains visible to the reader.

## C  Install and manage models

1. Seed a small bundled catalog with the local Gemma identities, measured file sizes, hashes, role requirements and per-model defaults. Add revision-pinned LiteRT entries as separate choices on supported platforms. Large model binaries stay outside the app bundle and source control.
2. Build a Models screen with Import, Download for catalog entries, progress, cancel, select, retry and remove. Use Android’s document picker for weights/companions. Display actual disk use, including shared projector bytes. Validate architecture, digest and role on import. Give a missing companion a concrete recovery action. Support text-only activation when the weight file passes its independent text check.
3. Implement one installation journal shared by local imports and downloads. Stage and hash incrementally, promote verified objects, commit the install, then register/activate the engine with reconciliation on startup. Use a lock per install revision. Reuse a previously verified object by digest. Check for an existing ready revision before copying again.
4. Test wrong size/hash, swapped E2B/E4B projectors, insufficient space partway through, revoked picker access, interrupted downloads, repeated imports and process kills around promotion. Test two quants installed against a shared projector. Removing the active model during a reply must first stop generation and release its handles.

**Exit test.** Import both sizes, start a chat with each, and switch between them. Uninstall a quant, then the last quant that uses its projector. Disk usage must fall by the unreferenced file sizes. Both transcripts and their thumbnails must still open. Reinstalling the matching revision must allow a follow-up.

## D  Complete Android multimodal chat

1. Wire photo picker, preview, normalized image storage and thumbnails into the real Send path. Exercise EXIF rotation, large photos, truncated data and picker cancellation. Use a bounded decoder off the UI path. Show unsupported formats and the model’s tested image limits before inference.
2. Implement the model profile editor and per-chat overrides. Expose system prompt, output limit, context, temperature, top-p, top-k, seed and backend only as supported. Show field ranges and whether applying a change reloads the engine. Verify parameter propagation using the fake adapter and real backend diagnostics. Test a distinctive system instruction across restart and a small output limit using reported token counts when available.
3. Finish startup recovery, memory-pressure handling and long-chat trimming. Exercise background/foreground transitions, low storage, repeated Stop, switching models during a stream, and retries after encoder failures. Configure private storage and cloud-backup exclusions. A user can always read saved history and remove a problematic model.
4. Produce a release APK and run the acceptance matrix below. Record the build revision and commands, device/SoC, OS, physical RAM, model/projector digests, backend, context, image dimensions and actual results. Commit only compact synthetic fixtures and reports. Keep model binaries and personal chats outside CI.

### Android acceptance matrix

| Area | Procedure | Release evidence |
| --- | --- | --- |
| Exact models and grounded images | Run both Q2 pairs offline using the swapped fixtures from A. Reopen each chat after a process kill. | Correct left/right answers for both layouts and follow-ups on each supported model tier. Q8 appears as qualified only for combinations that pass. |
| History and prompt isolation | Interleave two chats using distinct system prompts. Change a model default. Stop, force-close, reopen, retry and browse with the model removed. | Correct prompt and attachment IDs per chat, no duplicate sends, durable partials and readable history after uninstall. |
| Real generation settings | Change context, output cap and sampler between attempts. Inspect resolved settings and perform a real reload where required. | Effective parameters and reload behavior match the saved snapshot. Unsupported controls explain the limit. |
| Runtime and memory | Run 3 cold loads and 10 warm turns per supported profile, including 10 consecutive image turns. Measure text and image inputs separately. | No process kills or stuck handles. Report peak process PSS via Android memory diagnostics, cold load, p50/p90 first-token latency and decode tokens/s where the engine exposes counts. |
| Latency and stop | Start with a 128-token text prompt and repeat with one 1,024-pixel image. Time from Send to first visible delta. Stop a long generation and follow with a new turn. | Aim for warm p90 ≤10 s for text and ≤20 s for an image. Aim to acknowledge Stop in the UI within 250 ms and reach engine idle within 2 s. Revise these targets using measurements from A. |
| Offline operation and installs | Force-stop, enable airplane mode and launch again. Use an already imported model for a photo chat. Kill an import midway and delete an install sharing a projector. | All inference and required assets resolve locally. Installer shows repair/retry, preserves existing ready installs and accurately reclaims space. |
| Accessibility and lifecycle | Use TalkBack, larger fonts, rotation and background/foreground during a reply. Deny media access. | Send and Stop remain reachable, an answer is announced once, a denied picker leaves the draft intact, and recovery produces one terminal status. |
| English and Vietnamese | Switch UI languages, force-stop and relaunch, submit an accented Vietnamese prompt and ask about a prior image. Edit sampling with a decimal comma. | The language choice persists. Both languages render correctly. Prompts and transcripts survive the change. Qualified models answer the paired-image fixture correctly in both languages. |

Run Dart unit tests for profile precedence, context assembly, lifecycle races and content ownership. Run repository tests against real SQLite in a temporary directory and Flutter widget tests with the fake runtime. Put formatting, analysis, tests and an Android release build in CI. Real-device model validation is a separate job for release candidates and changes to the runtime, model assets or media pipeline.

## E  Deliver iOS, speech and mobile PWA

| Track | Work after Android P0 | Acceptance |
| --- | --- | --- |
| Native iOS | Enable the iOS runner, pin SwiftPM/native artifacts and the effective deployment floor. Configure document and photo access, Application Support storage, backup exclusion and audio permissions. Verify memory requirements and applicable entitlements on a physical iPhone. | Install a named qualifying model, complete the two-image test, background/restore, force-quit, reopen offline, change a profile and remove the model. Record device, OS and runtime. |
| Direct speech input | Add user-initiated recording, permission recovery, duration/format validation, playback preview and on-device conversion to the encoder’s sample requirements. Start with a 15-second maximum. Send an `AudioPart` to an audio-qualified Gemma profile. | With airplane mode enabled, send two different spoken numbers using the same typed question. The model identifies each number. Test silence, denial, cancellation, interruptions, and a cold-restored follow-up. |
| Dictation and read-aloud | Add independent speech-to-text and text-to-speech interfaces. Probe an installed on-device recognizer/voice and language. Show editable dictation before Send. Stop playback on user request or recording start. | Record and correct a sentence, send it, then hear and interrupt its reply offline. Devices without a local recognizer or voice explain which feature is unavailable. |
| Installed mobile PWA | Package Flutter shell, manifest, icons, versioned service worker, local runtime assets, Drift WASM/worker and an origin-backed object store. Preflight WebGPU, quota, context and headers. Test the supported E2B WebGPU LiteRT export with streaming storage. | On physical Android Chrome and iOS Safari/home-screen mode, record outcomes separately. At least one named mobile-browser profile must pass true offline text, image, follow-up and relaunch after initial install. Test storage eviction, a denied persistence request, a shell update and an unsupported device. |

Run the same chat and storage fixtures in the web worker and native clients. Maintain distinct capability flags for direct audio, dictation and local TTS. A platform can ship a qualified chat experience while a voice capability remains pending. [Drift web deployment](https://drift.simonbinder.eu/platforms/web/) · [LiteRT web model and runtime setup](https://pub.dev/packages/flutter_edge_ai_litertlm)

## F  Extend to desktop and another small model

1. Package macOS, Windows and Linux with the shared native SQLite and object store. Add file selection and keyboard interaction. Qualify one named OS/architecture per platform through cold install, offline restore, image send, cancellation and uninstall. Report packaging, accelerator and CPU behavior separately.
2. Add the local `Qwen3-0.6B-heretic-abliterated-uncensored.Q8_0.gguf` as a text-only catalog revision and Qwen3.5 2B GGUF with its matching projector for text and images. Inspect the tokenizer/template, limits and effective system-role support. Run deterministic adapter tests and a real two-turn conversation with a saved prompt. Verify that photo and direct-audio controls disappear for that model and return for Gemma without losing prior attachments.
3. Evaluate ExecuTorch with a pinned, device-appropriate `.pte` export and compare it with the corresponding native baseline. Require the same contract suite for streamed output, stop, release, context restoration, unsupported modalities and prompt/settings propagation. Keep the registration change in composition and the implementation under inference. A new model using an existing engine should require only a catalog/profile entry and qualification fixtures.

## Decisions to record during implementation

| Question | Decision point | Evidence |
| --- | --- | --- |
| Which Android devices can run each variant? | End of A | Exact-pair accuracy, cold load, peak memory, thermal behavior and measured latency for Q2 and any advertised Q8 profile |
| Can both engine providers ship in one binary? | End of A, then again on iOS | Release linkage and alternating model loads with no duplicate native library or stranded allocations |
| How much history and media can a device retain in context? | A sets initial limits, D confirms | Image-aware token reservations, a long-chat replay fixture and observed prefill limits |
| Which PWA and voice modes are supportable? | E | Named browser/device/OS, durable offline reload, matching model export, local audio availability and correct answers |

The practical start is **A1–A3 on E2B Q2_K_P**, followed immediately by E4B Q2_K_P. Those results settle the largest release uncertainty and give the remaining milestones a real device and artifact baseline.

### Engine expansion after ExecuTorch

For native MLC LLM, pin MLC/TVM revisions and generate the model-specific iOS and Android libraries with `mlc_llm package`. Start with one small text export and verify each generated binding on device. Store the MLC shard manifest and tokenizer as a verified model package. The same package must work via both download and sideload before the engine appears in the picker. Report the MLC engine's token and timing counters where available. [MLC native packaging](https://llm.mlc.ai/docs/compilation/package_libraries_and_weights.html)
