import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:executorch_flutter/executorch_flutter.dart' show GenConfig;
import 'package:flutter/material.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/application/app_log.dart';
import 'package:mobile_llm_app/application/app_problem.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/executorch_runtime.dart';
import 'package:mobile_llm_app/inference/metrics.dart';
import 'package:mobile_llm_app/inference/runtime.dart';
import 'package:mobile_llm_app/inference/system_health.dart';
import 'package:mobile_llm_app/l10n/app_localizations.dart';
import 'package:mobile_llm_app/security/proprietary_vault.dart';
import 'package:mobile_llm_app/speech/speech_service.dart';
import 'package:mobile_llm_app/ui/benchmark_lab.dart';
import 'package:mobile_llm_app/ui/formatted_message.dart';
import 'package:mobile_llm_app/ui/memory_manager.dart';

class _FakeNeuralStt implements edge.SpeechRecognizer {
  final List<Uint8List> seenPcm = [];
  bool closed = false;

  @override
  Future<String> transcribe(Uint8List pcmBytes, {String? language}) async {
    seenPcm.add(pcmBytes);
    return '  Moonshine transcribed ${pcmBytes.length} bytes  ';
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeNeuralTts implements edge.SpeechSynthesizer {
  bool shouldThrow = false;
  final List<String> synthesized = [];
  bool closed = false;

  @override
  int get sampleRate => 22050;

  @override
  Future<Uint8List> synthesize(String text) async {
    if (shouldThrow) throw StateError('synth failure');
    synthesized.add(text);
    return Uint8List.fromList([1, 2, 3, 4]);
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubResidentRuntime implements ResidentModelRuntime {
  _StubResidentRuntime([ResidentModelInfo? initial])
    : _notifier = ValueNotifier(initial);
  final ValueNotifier<ResidentModelInfo?> _notifier;

  @override
  ValueNotifier<ResidentModelInfo?> get residentModel => _notifier;

  @override
  Future<void> preload(ChatModel model, Profile profile) async {}

  @override
  Future<void> unload() async {
    _notifier.value = null;
  }
}

class _FakeHealthService extends SystemHealthService {
  _FakeHealthService(this.sample);
  final HealthSample sample;
  int snapshotCalls = 0;

  @override
  Future<HealthSample?> snapshot({int tMs = 0}) async {
    snapshotCalls++;
    return sample;
  }
}

class _HistoryCapturingRuntime implements ChatRuntime, MeasuredRuntime {
  final List<List<Exchange>> histories = [];
  bool stopped = false;
  Completer<void>? gate;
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
    histories.add(List<Exchange>.from(history));
    if (gate != null) {
      await gate!.future;
    }
    lastMetrics = RuntimeMetrics(
      backend: profile.backend,
      inputTokens: 64,
      cachedPromptTokens: history.isEmpty ? 0 : 48,
      outputTokens: 32,
      prefillMs: 12,
      engineTtftMs: 15,
      tokensPerSecond: 38.0,
      peakRssMb: 420.0,
    );
    yield 'A' * 120;
  }

  @override
  Future<void> stop() async {
    stopped = true;
    if (gate != null && !gate!.isCompleted) gate!.complete();
  }

  @override
  Future<void> release() async {}
}

Uint8List _buildWavWithExtraListChunk(List<int> pcmBytes) {
  final listPayload = [0x49, 0x4E, 0x46, 0x4F, 0x00, 0x00]; // 6 bytes
  final fmtPayload = List<int>.filled(16, 0);
  final totalData =
      4 + (8 + fmtPayload.length) + (8 + listPayload.length) + (8 + pcmBytes.length);
  final out = BytesBuilder();
  final header = ByteData(12);
  // "RIFF"
  out.add([0x52, 0x49, 0x46, 0x46]);
  header.setUint32(0, totalData, Endian.little);
  out.add(header.buffer.asUint8List(0, 4));
  // "WAVE"
  out.add([0x57, 0x41, 0x56, 0x45]);
  // "fmt " chunk
  out.add([0x66, 0x6D, 0x74, 0x20]);
  header.setUint32(0, fmtPayload.length, Endian.little);
  out.add(header.buffer.asUint8List(0, 4));
  out.add(fmtPayload);
  // "LIST" chunk (non-standard metadata chunk before "data")
  out.add([0x4C, 0x49, 0x53, 0x54]);
  header.setUint32(0, listPayload.length, Endian.little);
  out.add(header.buffer.asUint8List(0, 4));
  out.add(listPayload);
  // "data" chunk
  out.add([0x64, 0x61, 0x74, 0x61]);
  header.setUint32(0, pcmBytes.length, Endian.little);
  out.add(header.buffer.asUint8List(0, 4));
  out.add(pcmBytes);
  return out.toBytes();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(SpeechService.defaultChannel, null);
    messenger.setMockMethodCallHandler(ArtifactStore.channel, null);
    messenger.setMockMethodCallHandler(
      ProprietaryVaultService.defaultChannel,
      null,
    );
  });

  test('appLog logs safely with optional error and stackTrace', () {
    appLog('test', 'simple message');
    appLog(
      'test',
      'error message',
      error: StateError('boom'),
      stackTrace: StackTrace.current,
    );
  });

  testWidgets(
    'FormattedMessageText preserves snake_case, splits inline <think>, handles code blocks & selectable flag',
    (tester) async {
      const sample = '''# Heading 1
## Heading 2
### Heading 3
- Bullet with `inline_code_var` and snake_case_name
Inline <think>hidden thought</think> visible **bold** __bold2__ ~~strike~~ *italic*
```dart
final foo_bar = 1;

```''';

      final plain = formattedPlainText(sample);
      expect(plain, contains('inline_code_var'));
      expect(plain, contains('snake_case_name'));
      expect(plain, contains('final foo_bar = 1;'));
      expect(plain, isNot(contains('<think>')));
      expect(plain, isNot(contains('</think>')));
      expect(formattedPlainText(''), '');

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                FormattedMessageText(sample, selectable: false),
                FormattedMessageText(sample, selectable: true),
              ],
            ),
          ),
        ),
      );

      expect(find.byType(SelectableText), findsOneWidget);
      final nonSelectable = tester.widget<Text>(find.byType(Text).first);
      final rootSpan = nonSelectable.textSpan! as TextSpan;
      final childSpans = rootSpan.children!.whereType<TextSpan>().toList();
      // Inline <think> segment must be italic while trailing " visible " is normal.
      final thoughtSpan = childSpans.firstWhere(
        (s) => (s.text ?? '').contains('hidden thought'),
      );
      final visibleSpan = childSpans.firstWhere(
        (s) => (s.text ?? '').contains('visible'),
      );
      expect(thoughtSpan.style?.fontStyle, FontStyle.italic);
      expect(visibleSpan.style?.fontStyle, isNot(FontStyle.italic));
    },
  );

  test(
    'SpeechService handles neural Moonshine STT RIFF chunk walking and Matcha TTS FIFO queue + fallback',
    () async {
      final dir = await Directory.systemTemp.createTemp('speech-reg-');
      addTearDown(() => dir.delete(recursive: true));

      final playedPcm = <int>[];
      final spokenSystem = <String>[];
      String? recordedPath;
      messenger.setMockMethodCallHandler(SpeechService.defaultChannel, (call) async {
        switch (call.method) {
          case 'startRecording':
            recordedPath = (call.arguments as Map)['path'] as String;
            final wavBytes = _buildWavWithExtraListChunk([10, 20, 30, 40, 50, 60]);
            await File(recordedPath!).writeAsBytes(wavBytes);
            return null;
          case 'stopRecording':
            return recordedPath;
          case 'playPcm':
            final pcm = (call.arguments as Map)['pcm'] as Uint8List;
            playedPcm.add(pcm.length);
            return null;
          case 'speak':
            spokenSystem.add((call.arguments as Map)['text'] as String);
            return null;
          default:
            return null;
        }
      });

      final fakeStt = _FakeNeuralStt();
      final fakeTts = _FakeNeuralTts();
      final speech = SpeechService(
        mediaDirectory: dir,
        neuralStt: fakeStt,
        neuralTts: fakeTts,
      );
      speech.neuralSttInstalled = true;
      speech.sttBackend = SpeechBackendKind.neuralLiteRt;
      speech.neuralTtsInstalled = true;
      speech.ttsBackend = SpeechBackendKind.neuralLiteRt;

      // 1. Streaming SentenceSpeechBuffer with multi-chunk <think> tags.
      final buf = SentenceSpeechBuffer();
      expect(buf.push('<think>plan step 1'), isEmpty);
      expect(buf.push(' step 2</think>Hello there! '), ['Hello there!']);

      // 2. Moonshine Neural STT dictation records WAV with extra LIST chunk & cleans up clip.
      final results = <(String, bool)>[];
      await speech.startDictation(
        localeTag: 'en-US',
        onResult: (t, fin) => results.add((t, fin)),
      );
      expect(speech.dictating, true);
      expect(speech.recording, true);
      final transcript = await speech.stopDictation(language: 'en');
      expect(transcript, 'Moonshine transcribed 6 bytes');
      expect(fakeStt.seenPcm.single.length, 6);
      expect(results, [('Moonshine transcribed 6 bytes', true)]);
      expect(await File(recordedPath!).exists(), false);

      // 3. Empty WAV raises speechUnavailable.
      final emptyWav = File('${dir.path}/empty.wav');
      await emptyWav.writeAsBytes([0, 1, 2]);
      await expectLater(
        speech.transcribeWavWithNeuralStt(emptyWav.path),
        throwsA(
          isA<AppProblem>().having((e) => e.code, 'code', Problem.speechUnavailable),
        ),
      );

      // 4. Matcha Neural TTS FIFO queue + fallback to system TTS on error.
      await Future.wait([
        speech.speak('First neural sentence.', localeTag: 'en-US', queue: true),
        speech.speak('Second neural sentence.', localeTag: 'en-US', queue: true),
      ]);
      expect(fakeTts.synthesized, ['First neural sentence.', 'Second neural sentence.']);
      expect(playedPcm, [4, 4]);

      fakeTts.shouldThrow = true;
      await speech.speak('Fallback sentence.', localeTag: 'en-US', queue: false);
      expect(spokenSystem, ['Fallback sentence.']);

      speech.clearDictationCallback();
      speech.dispose();
      expect(fakeStt.closed, true);
      expect(fakeTts.closed, true);
    },
  );

  test(
    'ArtifactStore sanitizes ONNX paths, enforces .pte tokenizer, tracks stateVersion, and discards partials async',
    () async {
      final root = await Directory.systemTemp.createTemp('artifacts-reg-');
      addTearDown(() => root.delete(recursive: true));

      final store = ArtifactStore(
        root,
        onnxResolver: (_) async => [
          (name: '../escape.onnx', url: 'https://example.test/escape.onnx'),
        ],
      );
      addTearDown(store.dispose);

      // ONNX path traversal must be rejected.
      final onnxModel = catalog.firstWhere((m) => m.format == ModelFormat.onnx);
      await expectLater(
        store.enqueueOnnxDownload(onnxModel),
        throwsA(isA<AppProblem>().having((e) => e.code, 'code', Problem.downloadFailed)),
      );
      expect(File('${root.path}/escape.onnx').existsSync(), false);

      // .pte model requires tokenizer file in ready().
      final pteModel = catalog.firstWhere((m) => m.format == ModelFormat.pte);
      final weightsFile = store.file(pteModel.weights);
      await weightsFile.parent.create(recursive: true);
      await weightsFile.writeAsBytes([1, 2, 3]);
      expect(store.ready(pteModel), false);
      final tokFile = store.file(pteModel.tokenizer!);
      await tokFile.writeAsBytes([4, 5, 6]);
      expect(store.ready(pteModel), true);

      // stateVersion increments on discardPartialAsync.
      final vBefore = store.stateVersion;
      final partial = File('${weightsFile.path}.download');
      await partial.writeAsBytes([9, 9]);
      await store.discardPartialAsync(pteModel.weights);
      expect(partial.existsSync(), false);
      expect(store.stateVersion, greaterThan(vBefore));
    },
  );

  test(
    'ChatStore schema v6 persists run_battery_temp_c and thermal_status in turns() and inferenceRuns()',
    () async {
      final dir = await Directory.systemTemp.createTemp('chatstore-v6-');
      addTearDown(() => dir.delete(recursive: true));
      final db = ChatStore(NativeDatabase.memory(), mediaDirectory: dir.path);
      addTearDown(db.close);

      final (chatId, attemptId) = await db.begin(
        null,
        'e4bQ4',
        const Profile(),
        'Thermal test question',
        null,
      );
      await db.finish(
        attemptId,
        'Reply',
        'complete',
        run: InferenceRun(
          model: 'e4bQ4',
          engine: 'llamaCpp',
          preferredBackend: 'vulkan',
          startedAt: DateTime.now(),
          status: 'complete',
          elapsedMs: 1200,
          ttftMs: 180,
          metrics: const RuntimeMetrics(
            backend: 'vulkan',
            tokensPerSecond: 31.0,
            peakRssMb: 1200.0,
            thermalStatus: 'LIGHT',
            batteryTempC: 37.4,
          ),
        ),
      );

      final turns = await db.turns(chatId);
      expect(turns.single.readNullable<double>('run_battery_temp_c'), closeTo(37.4, 0.01));

      final runs = await db.inferenceRuns(limit: 5, includeHealthSamples: false);
      expect(runs.single.metrics.thermalStatus, 'LIGHT');
      expect(runs.single.metrics.batteryTempC, closeTo(37.4, 0.01));
    },
  );

  test('ExecuTorchRuntime guards missing tokenizer and trims long history', () async {
    final root = await Directory.systemTemp.createTemp('et-reg-');
    addTearDown(() => root.delete(recursive: true));
    final files = ArtifactStore(root);
    addTearDown(files.dispose);

    const noTokModel = ChatModel(
      'et_no_tok',
      'No Tokenizer',
      Artifact(
        'et_no_tok.pte',
        'https://example.test/et_no_tok.pte',
        100,
      ),
      family: ModelFamily.llama3,
      format: ModelFormat.pte,
    );
    await files.file(noTokModel.weights).writeAsBytes([1, 2, 3]);
    final rt = ExecuTorchRuntime(
      files,
      load: (_, _) async => (
        reset: () {},
        generate: (p, {config = const GenConfig()}) => Stream.value('ok'),
        stop: () {},
        dispose: () async {},
      ),
    );
    await expectLater(
      rt.preload(noTokModel, const Profile()),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.installModelFirst),
      ),
    );

    // Valid .pte model exercises preload, history trimming, and unload.
    final pte = catalog.firstWhere((m) => m.format == ModelFormat.pte);
    await files.file(pte.weights).writeAsBytes([1, 2, 3]);
    await files.file(pte.tokenizer!).writeAsBytes([4, 5, 6]);
    String? seenPrompt;
    final rt2 = ExecuTorchRuntime(
      files,
      load: (_, _) async => (
        reset: () {},
        generate: (p, {config = const GenConfig()}) {
          seenPrompt = p;
          return Stream.fromIterable(['Hello', ' world']);
        },
        stop: () {},
        dispose: () async {},
      ),
    );
    await rt2.preload(pte, const Profile(window: 300, output: 100));
    final longHistory = [
      (question: 'OLD ' * 150, image: null, audio: null, answer: 'ANS ' * 150),
      (question: 'RECENT Q', image: null, audio: null, answer: 'RECENT A'),
    ];
    final reply = await rt2
        .answer(pte, const Profile(window: 300, output: 100), longHistory, 'Now?', null)
        .join();
    expect(reply, 'Hello world');
    expect(seenPrompt, contains('RECENT Q'));
    expect(seenPrompt, isNot(contains('OLD OLD OLD')));
    await rt2.unload();
  });

  testWidgets(
    'ResidentModelCard skips RAM refresh while generating, formats GB, handles runtime swap, and MemoryManagerSheet shows errors',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('mem-reg-');
      addTearDown(() => root.deleteSync(recursive: true));
      final files = ArtifactStore(root);
      addTearDown(files.dispose);
      final model = catalog.first;
      final weightFile = files.file(model.weights);
      weightFile.parent.createSync(recursive: true);
      weightFile.writeAsBytesSync([1, 2, 3]);

      final health = _FakeHealthService(
        const HealthSample(
          tMs: 0,
          appRssMb: 1536, // >= 1024 -> GB formatting
          deviceAvailRamMb: 4096,
          deviceTotalRamMb: 8192,
        ),
      );
      final rt1 = _StubResidentRuntime(
        ResidentModelInfo(
          modelId: model.id,
          modelLabel: model.label,
          engine: model.engine,
          backend: 'vulkan',
          status: ResidentModelStatus.loaded,
          loadedAt: DateTime.now(),
          kvCacheType: 'q8_0',
          contextWindow: 2048,
          activeLoras: const ['adapter_1'],
        ),
      );
      final rt2 = _StubResidentRuntime();
      var unloadCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ResidentModelCard(
              runtime: rt1,
              busy: false,
              healthService: health,
              onUnload: () async {
                unloadCalls++;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('1.50 GB'), findsOneWidget);
      expect(find.textContaining('LoRA ×1'), findsOneWidget);
      final snapshotsAfterInit = health.snapshotCalls;

      // Transitioning to generating must NOT trigger RAM snapshot.
      rt1.residentModel.value = rt1.residentModel.value!.copyWith(
        status: ResidentModelStatus.generating,
      );
      await tester.pump();
      expect(health.snapshotCalls, snapshotsAfterInit);

      // Returning to loaded + tapping Unload refreshes RAM after unload finishes.
      rt1.residentModel.value = rt1.residentModel.value!.copyWith(
        status: ResidentModelStatus.loaded,
      );
      await tester.pump();
      await tester.tap(find.text('Unload'));
      await tester.pumpAndSettle();
      expect(unloadCalls, 1);

      // Swapping runtime instance updates listener in didUpdateWidget.
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ResidentModelCard(
              runtime: rt2,
              busy: false,
              healthService: health,
              onUnload: () async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // showMemoryManagerSheet displays inline error when load fails.
      final busyNotifier = ValueNotifier<bool>(false);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showMemoryManagerSheet(
                  ctx,
                  runtime: rt2,
                  files: files,
                  busy: false,
                  busyListenable: busyNotifier,
                  healthService: health,
                  onLoadModel: (_) async =>
                      throw const AppProblem(Problem.downloadFailed, 'Load OOM'),
                  onUnload: () async {},
                ),
                child: const Text('Open Sheet'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open Sheet'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Load into RAM'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Load OOM'), findsOneWidget);
    },
  );

  testWidgets(
    'BenchmarkLabView passes full Turn-1 answer into Warm KV Turn 2 and stops runtime on dispose',
    (tester) async {
      messenger.setMockMethodCallHandler(
        ProprietaryVaultService.defaultChannel,
        (call) async {
          if (call.method == 'memoryStats') {
            return {'rssMb': 420.0, 'thermalStatus': 'NONE', 'batteryTempC': 32.0};
          }
          if (call.method == 'hardwareInfo') {
            return {'model': 'Test Pixel', 'soc': 'Tensor', 'ramMb': 12288};
          }
          return null;
        },
      );
      final root = Directory.systemTemp.createTempSync('bench-reg-');
      addTearDown(() => root.deleteSync(recursive: true));
      final files = ArtifactStore(root);
      addTearDown(files.dispose);
      final model = catalog.firstWhere((m) => m.engine == InferenceEngine.llamaCpp);
      final weightFile = files.file(model.weights);
      weightFile.parent.createSync(recursive: true);
      weightFile.writeAsBytesSync([1, 2, 3]);

      final rt = _HistoryCapturingRuntime();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BenchmarkLabView(
            files: files,
            runtime: rt,
            vault: const ProprietaryVaultService(),
            initialModel: model,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Default suite is textThroughput (Cold + Warm KV Reuse): Turn 2 must receive FULL 120-char Turn-1 answer!
      await tester.tap(find.text('Run benchmark'));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(rt.histories.length, 2);
      expect(rt.histories[1].single.answer.length, 120);

      // Start another run blocked on gate, then dispose the view -> must stop runtime cleanly.
      rt.gate = Completer<void>();
      await tester.tap(find.text('Run benchmark'));
      await tester.pump();
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump();
      expect(rt.stopped, true);
    },
  );
}
