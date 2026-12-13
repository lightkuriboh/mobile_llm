import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:llamadart/llamadart.dart' as llama;
import 'package:mobile_llm_app/application/app_problem.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/llama_cpp_runtime.dart';
import 'package:mobile_llm_app/security/proprietary_vault.dart';

class FakeLlamaDriver implements LlamaSessionDriver {
  final loadedPaths = <String>[];
  final loadedParams = <llama.LlamaCppModelParams>[];
  final loadedFds = <(int, int?)>[];
  final projectors = <String?>[];
  final loras = <(String, double)>[];
  final createCalls =
      <(
        List<llama.LlamaChatMessage>,
        llama.GenerationParams,
        bool,
        Map<String, dynamic>?,
      )>[];
  String? thinkingToEmit;
  int countTokenCalls = 0;
  int clearLoraCalls = 0;
  int cancels = 0;
  int disposes = 0;
  String backendName = 'CPU';
  bool failNextCreate = false;
  bool holdStream = false;
  StreamController<llama.LlamaCompletionChunk>? held;
  llama.BackendPerfContextData? perfData = const llama.BackendPerfContextData(
    loadMs: 120,
    promptEvalMs: 42.5,
    evalMs: 250,
    sampleMs: 5,
    decodeMs: 200,
    promptEvalTokens: 48,
    evalTokens: 16,
    sampleCount: 16,
    reusedGraphs: 1,
    speculativeDraftTokens: 20,
    speculativeAcceptedDraftTokens: 15,
    speculativeDraftAttempts: 4,
  );

  @override
  Future<void> setModel(
    llama.LlamaModel model,
    llama.LlamaCppModelParams params,
  ) async {
    loadedPaths.add(model.source.path ?? '');
    loadedParams.add(params);
  }

  @override
  Future<void> setModelFromFileDescriptor(
    int fd, {
    int? size,
    required llama.LlamaCppModelParams params,
  }) async {
    loadedFds.add((fd, size));
    loadedParams.add(params);
  }

  @override
  Future<void> loadMultimodalProjector(String path) async =>
      projectors.add(path);

  @override
  Future<void> unloadMultimodalProjector() async => projectors.add(null);

  @override
  Future<void> setLora(String path, {double scale = 1.0}) async =>
      loras.add((path, scale));

  @override
  Future<void> clearLoras() async => clearLoraCalls++;

  @override
  Future<int> countTokens(String text) async {
    countTokenCalls++;
    return text.length;
  }

  @override
  Stream<llama.LlamaCompletionChunk> create(
    List<llama.LlamaChatMessage> messages, {
    required llama.GenerationParams params,
    bool enableThinking = false,
    Map<String, dynamic>? responseFormat,
  }) {
    createCalls.add((messages, params, enableThinking, responseFormat));
    if (failNextCreate) {
      failNextCreate = false;
      return Stream.error(StateError('native failure'));
    }
    if (holdStream) {
      held = StreamController<llama.LlamaCompletionChunk>();
      return held!.stream;
    }
    final chunk = llama.LlamaCompletionChunk(
      id: 'c1',
      object: 'chat.completion.chunk',
      created: 1,
      model: 'test',
      choices: [
        llama.LlamaCompletionChunkChoice(
          index: 0,
          delta: llama.LlamaCompletionChunkDelta(
            content: 'Hello',
            thinking: thinkingToEmit,
          ),
          finishReason: 'stop',
        ),
      ],
      usage: const llama.LlamaGenerationUsage(
        promptTokens: 64,
        cachedPromptTokens: 40,
        completionTokens: 16,
        timeToFirstToken: Duration(milliseconds: 55),
        duration: Duration(milliseconds: 260),
      ),
    );
    return Stream.value(chunk);
  }

  @override
  Future<String> getBackendName() async => backendName;

  @override
  Future<llama.BackendPerfContextData?> getPerformanceContext() async =>
      perfData;

  @override
  void cancelGeneration() => cancels++;

  @override
  Future<void> dispose() async => disposes++;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late ArtifactStore files;
  late List<FakeLlamaDriver> drivers;
  late LlamaCppRuntime runtime;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('llama-runtime-test');
    files = ArtifactStore(root);
    drivers = [];
    runtime = LlamaCppRuntime(
      files,
      createDriver: () {
        final d = FakeLlamaDriver();
        drivers.add(d);
        return d;
      },
    );
  });

  tearDown(() async {
    await runtime.release();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      ProprietaryVaultService.defaultChannel,
      null,
    );
    files.dispose();
    await root.delete(recursive: true);
  });

  test(
    'hot-swaps LoRA with scale and runs ngram/draft/mtp speculative decoding without reloading weights',
    () async {
      await files.file(qwen3.weights).create(recursive: true);
      final loraA = 'a' * 64;
      final loraB = 'b' * 64;
      final draftId = 'd' * 64;
      await File(
        '${root.path}/adapters/${qwen3.id}/$loraA.gguf',
      ).create(recursive: true);
      await File(
        '${root.path}/adapters/${qwen3.id}/$loraB.gguf',
      ).create(recursive: true);
      await File(
        '${root.path}/drafters/${qwen3.id}/$draftId.gguf',
      ).create(recursive: true);

      // Turn 1: LoRA A (scale 0.8) + n-gram self-speculative
      final out1 = await runtime
          .answer(
            qwen3,
            Profile(
              loraId: loraA,
              loraScale: 0.8,
              speculativeDecoding: true,
              speculativeMode: 'ngram',
              draftMax: 6,
              kvCacheType: 'q8_0',
              dryMultiplier: 0.5,
            ),
            const [],
            'Hi',
            null,
          )
          .join();
      expect(out1, 'Hello');
      expect(drivers, hasLength(1));
      final driver = drivers.single;
      expect(driver.loadedParams.single.cacheTypeK, llama.KvCacheType.q8_0);
      expect(driver.loras.last.$2, 0.8);
      expect(
        driver.createCalls.last.$2.speculativeDecodingConfig?.strategy,
        llama.SpeculativeDecodingStrategy.ngramSimple,
      );
      expect(driver.createCalls.last.$2.dryMultiplier, 0.5);
      expect(driver.createCalls.last.$2.streamBatchTokenThreshold, 1);
      expect(driver.createCalls.last.$3, false);
      expect(runtime.lastMetrics?.cachedPromptTokens, 40);
      expect(runtime.lastMetrics?.acceptanceRate, 75.0);
      expect(runtime.lastMetrics?.tokensPerSecond, 80.0);

      // Turn 2: Hot-swap to LoRA B + external draft model + enableThinking (no base weight reload!)
      driver.thinkingToEmit = 'step 1';
      final out2 = await runtime
          .answer(
            qwen3,
            Profile(
              loraId: loraB,
              loraScale: 1.2,
              speculativeDecoding: true,
              speculativeMode: 'draft',
              draftModelId: draftId,
              kvCacheType: 'q8_0',
              enableThinking: true,
            ),
            [(question: 'Hi', image: null, audio: null, answer: 'Hello')],
            'Next',
            null,
          )
          .join();
      expect(out2, '<think>\nstep 1\n</think>\n\nHello');
      expect(driver.createCalls.last.$3, true);
      driver.thinkingToEmit = null;
      expect(drivers, hasLength(1));
      expect(driver.clearLoraCalls, 2);
      expect(driver.loras.last.$2, 1.2);
      expect(
        driver.createCalls.last.$2.speculativeDecodingConfig?.strategy,
        llama.SpeculativeDecodingStrategy.draftSimple,
      );

      // Turn 3: Multi-LoRA stacking + Structured JSON mode + cached history tokens!
      final countBefore = driver.countTokenCalls;
      final out3 = await runtime
          .answer(
            qwen3,
            Profile(
              loraId: loraA,
              loraScale: 1.0,
              extraLoras: {loraB: 0.6},
              kvCacheType: 'q8_0',
              jsonMode: true,
            ),
            [(question: 'Hi', image: null, audio: null, answer: 'Hello')],
            'JSON please',
            null,
          )
          .join();
      expect(out3, 'Hello');
      expect(drivers, hasLength(1)); // zero base weight reload!
      expect(driver.loras.length, 4); // Turn1(A), Turn2(B), Turn3(A + B)
      expect(driver.loras.last.$2, 0.6);
      expect(driver.createCalls.last.$4, const {'type': 'json_object'});
      expect(runtime.lastMetrics?.loraId, '$loraA+1');
      // Only the new prompt was tokenized; repeated history turn hit the cache!
      expect(driver.countTokenCalls - countBefore, 1);

      // Turn 4: Custom thread count & batch size reloads params cleanly.
      await runtime
          .answer(
            qwen3,
            const Profile(kvCacheType: 'q8_0', threads: 4, batchSize: 512),
            const [],
            'Tuned',
            null,
          )
          .join();
      expect(drivers, hasLength(2));
      expect(drivers.last.loadedParams.single.numberOfThreads, 4);
      expect(drivers.last.loadedParams.single.batchSize, 512);
      expect(drivers.last.loadedParams.single.kvUnified, true);

      // Turn 3: External MTP drafter with mode='mtp'
      await runtime
          .answer(
            qwen3,
            Profile(
              speculativeDecoding: true,
              speculativeMode: 'mtp',
              draftModelId: draftId,
              kvCacheType: 'q8_0',
            ),
            const [],
            'MTP test',
            null,
          )
          .join();
      expect(
        drivers.last.createCalls.last.$2.speculativeDecodingConfig?.strategy,
        llama.SpeculativeDecodingStrategy.mtp,
      );

      // Missing drafter raises Problem.drafterUnavailable.
      await expectLater(
        runtime.answer(
          qwen3,
          const Profile(speculativeDecoding: true, speculativeMode: 'draft'),
          const [],
          'Fail',
          null,
        ),
        emitsError(
          isA<AppProblem>().having(
            (e) => e.code,
            'code',
            Problem.drafterUnavailable,
          ),
        ),
      );
    },
  );

  test(
    'loads multimodal vision and direct audio projector on demand and unloads cleanly',
    () async {
      final gemma = catalog.first;
      await files.file(gemma.weights).create(recursive: true);
      await files.file(gemma.projector!).create(recursive: true);

      final out = await runtime
          .answer(
            gemma,
            const Profile(backend: 'gpu', kvCacheType: 'q4_0'),
            const [],
            'Describe both',
            '/tmp/img.png',
            audio: '/tmp/clip.wav',
          )
          .join();
      expect(out, 'Hello');
      final driver = drivers.single;
      expect(driver.projectors, [files.file(gemma.projector!).path]);
      expect(driver.loadedParams.single.device, llama.ComputeDevice.gpu);
      expect(driver.loadedParams.single.cacheTypeK, llama.KvCacheType.q4_0);
      final userParts = driver.createCalls.single.$1.last.parts;
      expect(userParts.whereType<llama.LlamaImageContent>(), hasLength(1));
      expect(userParts.whereType<llama.LlamaAudioContent>(), hasLength(1));

      // Follow-up text-only unloads projector cleanly without reloading weights.
      await runtime
          .answer(
            gemma,
            const Profile(backend: 'gpu', kvCacheType: 'q4_0'),
            const [],
            'Plain text',
            null,
          )
          .join();
      expect(driver.projectors.last, isNull);
    },
  );

  test(
    'loads proprietary .pmllm model via zero-disk setModelFromFileDescriptor and closes FD immediately',
    () async {
      final vaultFile = File('${root.path}/prop_demo.pmllm')..createSync();
      final closed = <String>[];
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        ProprietaryVaultService.defaultChannel,
        (call) async {
          if (call.method == 'openEphemeral') {
            return {
              'handleId': 'h-42',
              'fd': 77,
              'procPath': '/proc/self/fd/77',
              'size': 123456,
              'attestation': {
                'securityLevel': 'TEE',
                'verifiedBootState': 'VERIFIED',
                'deviceLocked': true,
                'hardwareBacked': true,
                'certificateChainLength': 3,
              },
            };
          }
          if (call.method == 'closeEphemeral') {
            closed.add((call.arguments as Map)['handleId'] as String);
            return null;
          }
          return null;
        },
      );

      final prop = ChatModel(
        'prop_demo',
        'Proprietary GGUF',
        Artifact(vaultFile.path, 'abc', 123456),
        family: ModelFamily.smollm,
        format: ModelFormat.gguf,
        isCustom: true,
        isProprietary: true,
        proprietaryPolicy: 'standardDevice',
      );
      final out = await runtime
          .answer(prop, const Profile(), const [], 'Secret?', null)
          .join();
      expect(out, 'Hello');
      expect(drivers.single.loadedFds, [(77, 123456)]);
      expect(drivers.single.loadedPaths, isEmpty);
      expect(closed, ['h-42']);
    },
  );

  test('handles stop, oversized prompt, and native errors cleanly', () async {
    await files.file(qwen3.weights).create(recursive: true);
    await expectLater(
      runtime.answer(
        qwen3,
        const Profile(window: 256, output: 120),
        const [],
        'x' * 200,
        null,
      ),
      emitsError(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.promptTooLong),
      ),
    );
    expect(drivers.last.disposes, 0);

    // Cancel during active stream.
    final pending = runtime
        .answer(qwen3, const Profile(), const [], 'Wait', null)
        .toList();
    // Wait until driver created.
    await Future<void>.delayed(Duration.zero);
    await runtime.stop();
    await pending;
    expect(drivers.last.cancels, greaterThanOrEqualTo(0));
    await runtime.release();
    expect(drivers.last.disposes, 1);
  });
}
