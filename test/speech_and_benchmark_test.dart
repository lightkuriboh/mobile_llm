import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/application/app_problem.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/executorch_runtime.dart';
import 'package:mobile_llm_app/inference/metrics.dart';
import 'package:mobile_llm_app/inference/runtime.dart';
import 'package:mobile_llm_app/l10n/app_localizations.dart';
import 'package:mobile_llm_app/security/proprietary_vault.dart';
import 'package:mobile_llm_app/speech/speech_service.dart';
import 'package:mobile_llm_app/ui/benchmark_lab.dart';
import 'package:mobile_llm_app/ui/inference_stats.dart';

class BenchFakeRuntime implements ChatRuntime, MeasuredRuntime {
  int calls = 0;
  @override
  RuntimeMetrics? lastMetrics;

  @override
  Stream<String> answer(
    ChatModel model,
    Profile profile,
    List<Exchange> history,
    String text,
    String? image, {
    String? audio,
  }) async* {
    calls++;
    final fast = profile.isSpeculativeActive;
    lastMetrics = RuntimeMetrics(
      backend: profile.backend,
      inputTokens: 48,
      cachedPromptTokens: history.isEmpty ? 0 : 32,
      outputTokens: 20,
      prefillMs: 18,
      engineTtftMs: 25,
      tokensPerSecond: fast ? 45.0 : 25.0,
      speculativeMode: profile.effectiveSpeculativeMode,
      draftTokens: fast ? 20 : null,
      acceptedDraftTokens: fast ? 16 : null,
      loraId: profile.loraId,
      peakRssMb: 312.5,
      thermalStatus: 'NONE',
      batteryTempC: 31.5,
    );
    yield profile.jsonMode
        ? '{"topic":"mobile llm","bottlenecks":["ram","thermal"],"quantized":true}'
        : 'Benchmark reply #$calls';
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> release() async {}
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(SpeechService.defaultChannel, null);
    messenger.setMockMethodCallHandler(
      ProprietaryVaultService.defaultChannel,
      null,
    );
  });

  test('SentenceSpeechBuffer splits sentences and cleans markdown', () {
    final buf = SentenceSpeechBuffer();
    expect(buf.push('**Hello** '), isEmpty);
    expect(buf.push('world! This is a '), ['Hello world!']);
    expect(buf.push('second sentence.\n\nAnd tail'), [
      'This is a second sentence.',
    ]);
    expect(buf.flush(), 'And tail');
    expect(buf.flush(), isNull);
    buf.push('discard me');
    buf.clear();
    expect(buf.flush(), isNull);
  });

  test('SpeechService handles recording, dictation, streaming TTS and barge-in', () async {
    final dir = await Directory.systemTemp.createTemp('speech-test');
    addTearDown(() => dir.delete(recursive: true));
    final spoken = <String>[];
    final methods = <String>[];
    String? activePath;

    messenger.setMockMethodCallHandler(SpeechService.defaultChannel, (call) async {
      methods.add(call.method);
      switch (call.method) {
        case 'status':
          return {'ttsAvailable': true, 'sttAvailable': true, 'micGranted': true};
        case 'startRecording':
          activePath = (call.arguments as Map)['path'] as String;
          return null;
        case 'stopRecording':
          return activePath;
        case 'speak':
          spoken.add((call.arguments as Map)['text'] as String);
          return null;
        default:
          return null;
      }
    });

    final speech = SpeechService(mediaDirectory: dir);
    addTearDown(speech.dispose);

    final st = await speech.status();
    expect(st['ttsAvailable'], true);

    // Direct audio recording lifecycle + amplitude callback.
    final path = await speech.startRecording();
    expect(speech.recording, true);
    await messenger.handlePlatformMessage(
      SpeechService.defaultChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('amplitude', 0.65),
      ),
      (_) {},
    );
    expect(speech.level, 0.65);
    expect(await speech.stopRecording(), path);
    expect(speech.recording, false);

    // Streaming sentence-chunked TTS.
    speech.setAutoSpeak(true);
    speech.setSpeechRate(1.2);
    speech.onStreamingDelta('First sentence is ready. ', localeTag: 'en-US');
    speech.onStreamingDelta('Trailing words', localeTag: 'en-US');
    speech.onStreamingComplete(localeTag: 'en-US');
    await Future<void>.delayed(Duration.zero);
    expect(spoken, ['First sentence is ready.', 'Trailing words']);

    // Dictation partial & final callbacks.
    final received = <(String, bool)>[];
    await speech.startDictation(
      localeTag: 'en-US',
      onResult: (t, fin) => received.add((t, fin)),
    );
    expect(speech.dictating, true);
    await messenger.handlePlatformMessage(
      SpeechService.defaultChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('sttPartial', 'Hello'),
      ),
      (_) {},
    );
    await messenger.handlePlatformMessage(
      SpeechService.defaultChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('sttFinal', 'Hello world'),
      ),
      (_) {},
    );
    expect(received, [('Hello', false), ('Hello world', true)]);
    expect(speech.dictating, false);

    // Play & stop clip.
    await speech.playFile(path);
    expect(speech.playingClip, true);
    await speech.stopPlayback();
    expect(speech.playingClip, false);

    // Permission denied maps to Problem.micPermissionDenied.
    messenger.setMockMethodCallHandler(SpeechService.defaultChannel, (call) async {
      if (call.method == 'startRecording') {
        throw PlatformException(code: 'micPermissionDenied');
      }
      return null;
    });
    await expectLater(
      speech.startRecording(),
      throwsA(
        isA<AppProblem>().having(
          (e) => e.code,
          'code',
          Problem.micPermissionDenied,
        ),
      ),
    );
  });

  test('ExecuTorch formats Llama 3 and Gemma prompts and ChatStore migrates v3 to v4', () async {
    final llamaP = llama3Prompt('Sys', [
      (question: 'Q1', image: null, audio: null, answer: 'A1'),
    ], 'Q2');
    expect(llamaP, contains('<|begin_of_text|>'));
    expect(llamaP, contains('<|start_header_id|>system<|end_header_id|>'));

    final gemmaP = gemmaPrompt('Sys', [
      (question: 'Q1', image: null, audio: null, answer: 'A1'),
    ], 'Q2');
    expect(gemmaP, contains('<start_of_turn>user\nSys\n\nQ1<end_of_turn>'));
    expect(gemmaP, contains('<start_of_turn>model\nA1<end_of_turn>'));

    // Test v3 -> v4 SQLite upgrade & custom_models + CSV/JSON export.
    final dir = await Directory.systemTemp.createTemp('v4-migration');
    addTearDown(() => dir.delete(recursive: true));
    final dbFile = File('${dir.path}/chat.sqlite');
    final db = ChatStore(NativeDatabase(dbFile), mediaDirectory: '${dir.path}/m');
    final custom = ChatModel(
      'custom_1',
      'Custom Model',
      const Artifact('custom/c1.gguf', 'abc', 100),
      family: ModelFamily.smollm,
      format: ModelFormat.gguf,
      isCustom: true,
    );
    await db.saveCustomModel(custom);
    expect((await db.customModels()).single.id, 'custom_1');
    final (chat, attempt) = await db.begin(
      null,
      'custom_1',
      const Profile(),
      'Voice',
      null,
      audio: '/tmp/clip.wav',
    );
    await db.finish(
      attempt,
      'Heard',
      'complete',
      run: InferenceRun(
        model: 'custom_1',
        engine: 'llamaCpp',
        preferredBackend: 'cpu',
        startedAt: DateTime(2026, 12, 1),
        status: 'complete',
        elapsedMs: 120,
        ttftMs: 40,
        speculativeMode: 'ngram',
        loraId: 'lora1',
        metrics: const RuntimeMetrics(
          backend: 'cpu',
          inputTokens: 50,
          cachedPromptTokens: 20,
          outputTokens: 10,
          tokensPerSecond: 30,
          draftTokens: 10,
          acceptedDraftTokens: 8,
          peakRssMb: 256,
        ),
      ),
    );
    final rows = await db.turns(chat);
    expect(rows.single.read<String>('audio'), '${dir.path}/m/clip.wav');
    final run = (await db.inferenceRuns()).single;
    expect(run.metrics.cachedPromptTokens, 20);
    expect(run.metrics.acceptanceRate, 80.0);
    expect(run.metrics.peakRssMb, 256.0);
    expect(run.toJson()['speculativeMode'], 'ngram');
    expect(run.toCsvRow(), contains('ngram'));
    await db.deleteCustomModel('custom_1');
    expect(await db.customModels(), isEmpty);
    await db.close();
  });

  testWidgets('BenchmarkLabView runs throughput and speculative A/B suites', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final root = Directory.systemTemp.createTempSync('bench-ui-test');
    addTearDown(() => root.deleteSync(recursive: true));
    final files = ArtifactStore(root);
    addTearDown(files.dispose);
    files.file(qwen3.weights).createSync(recursive: true);

    messenger.setMockMethodCallHandler(ProprietaryVaultService.defaultChannel, (
      call,
    ) async {
      if (call.method == 'hardwareInfo') {
        return {
          'model': 'Emulator Pixel',
          'soc': 'x86_64',
          'abis': ['arm64-v8a'],
          'sdkInt': 37,
          'cpuCores': 4,
          'totalRamMb': 4096.0,
          'availableRamMb': 2048.0,
          'vulkanVersion': '1.3.0',
          'isEmulator': true,
          'thermalStatus': 'NONE',
          'batteryTempC': 31.0,
        };
      }
      if (call.method == 'memoryStats') {
        return {
          'rssMb': 200.0,
          'peakRssMb': 312.5,
          'availableRamMb': 2048.0,
          'totalRamMb': 4096.0,
          'thermalStatus': 'NONE',
          'batteryTempC': 31.5,
        };
      }
      if (call.method == 'attest') {
        return {
          'securityLevel': 'SOFTWARE',
          'verifiedBootState': 'UNVERIFIED',
          'deviceLocked': false,
          'isDebuggable': true,
          'isEmulator': true,
          'rootIndicators': <String>[],
          'appSigningCertSha256': 'abc',
          'certificateChainLength': 2,
          'leafCertSha256': 'leaf',
          'challengeNonce': (call.arguments as Map?)?['nonce'] ?? 'n',
          'hardwareBacked': false,
          'timestampMs': 1,
        };
      }
      return null;
    });

    final runtime = BenchFakeRuntime();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: BenchmarkLabView(
          files: files,
          runtime: runtime,
          vault: files.vault,
          initialModel: qwen3,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Emulator Pixel'), findsOneWidget);
    expect(find.textContaining('Keystore Attestation: SOFTWARE'), findsOneWidget);

    // Run Text Throughput suite.
    await tester.tap(find.text('Run benchmark'));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    await tester.pumpAndSettle();
    expect(find.text('Turn 1 (Cold)'), findsOneWidget);
    expect(find.text('Turn 2 (Warm KV)'), findsOneWidget);

    // Switch to Speculative / MTP A/B suite and run.
    await tester.tap(find.text('Text throughput'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Speculative / MTP A/B').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run benchmark'));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pumpAndSettle();
    expect(find.textContaining('Decode Ratio: 1.80x'), findsOneWidget);
    expect(find.textContaining('Acc 80.0%'), findsOneWidget);

    String? copiedText;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedText = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    // Export JSON and Markdown table via AppBar buttons.
    await tester.tap(find.byTooltip('Export JSON'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Copied report to clipboard.'), findsOneWidget);
    expect(copiedText, contains('"speculativeAb"'));

    await tester.tap(find.byTooltip('Copy Markdown table'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(copiedText, contains('| Case | Backend |'));

    // Run KV Cache Quantization A/B suite.
    await tester.tap(find.text('Speculative / MTP A/B'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('KV cache precision A/B (F16/Q8/Q4)').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run benchmark'));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pumpAndSettle();
    expect(find.text('KV F16'), findsOneWidget);
    expect(find.text('KV Q8_0'), findsOneWidget);
    expect(find.text('KV Q4_0'), findsOneWidget);

    // Run CPU Thread Scaling Sweep suite.
    await tester.tap(find.text('KV cache precision A/B (F16/Q8/Q4)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('CPU thread scaling sweep').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run benchmark'));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pumpAndSettle();
    expect(find.text('CPU 2 threads'), findsOneWidget);
    expect(find.text('CPU Auto'), findsOneWidget);

    // Run Structured JSON Adherence suite.
    await tester.tap(find.text('CPU thread scaling sweep'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Structured JSON adherence').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run benchmark'));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pumpAndSettle();
    expect(find.textContaining('JSON: VALID'), findsOneWidget);
  });

  testWidgets('InferenceStatsView exports JSON and CSV reports', (
    tester,
  ) async {
    String? copiedText;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedText = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final db = ChatStore(NativeDatabase.memory());
    addTearDown(() => tester.runAsync(db.close));
    await tester.runAsync(() async {
      final (_, attempt) = await db.begin(
        null,
        qwen3.id,
        const Profile(),
        'Hello',
        null,
      );
      await db.finish(
        attempt,
        'Hi',
        'complete',
        run: InferenceRun(
          model: qwen3.id,
          engine: 'llamaCpp',
          preferredBackend: 'cpu',
          startedAt: DateTime(2026, 12, 1),
          status: 'complete',
          elapsedMs: 100,
          ttftMs: 20,
          speculativeMode: 'ngram',
          loraId: 'abcdef123456',
          metrics: const RuntimeMetrics(
            backend: 'cpu',
            inputTokens: 30,
            cachedPromptTokens: 10,
            outputTokens: 15,
            tokensPerSecond: 40,
            peakRssMb: 280,
          ),
        ),
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: InferenceStatsView(store: db),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(find.textContaining('SPEC:ngram'), findsOneWidget);
    await tester.tap(find.byTooltip('Export JSON'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export CSV'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Copied report to clipboard.'), findsOneWidget);
    expect(copiedText, contains('speculative_mode'));
  });
}
