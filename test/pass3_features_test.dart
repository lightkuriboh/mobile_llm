import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:executorch_flutter/executorch_flutter.dart' show GenConfig;
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_test/flutter_test.dart';
import 'package:llamadart/llamadart.dart' as llama;
import 'package:mobile_llm_app/application/app_problem.dart';
import 'package:mobile_llm_app/application/conversation.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/engine_runtime.dart';
import 'package:mobile_llm_app/inference/executorch_runtime.dart';
import 'package:mobile_llm_app/inference/llama_cpp_runtime.dart';
import 'package:mobile_llm_app/inference/metrics.dart';
import 'package:mobile_llm_app/inference/runtime.dart';
import 'package:mobile_llm_app/inference/system_health.dart';
import 'package:mobile_llm_app/l10n/app_localizations.dart';
import 'package:mobile_llm_app/main.dart';
import 'package:mobile_llm_app/ui/formatted_message.dart';
import 'package:mobile_llm_app/ui/inference_stats.dart';
import 'package:mobile_llm_app/ui/memory_manager.dart';
import 'package:mobile_llm_app/ui/models.dart';
import 'package:mobile_llm_app/ui/system_health_view.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

class _FakeLlamaDriver implements LlamaSessionDriver {
  int setModelCalls = 0;
  int disposeCalls = 0;
  final List<(String, double)> loras = [];

  @override
  Future<void> setModel(
    llama.LlamaModel model,
    llama.LlamaCppModelParams params,
  ) async {
    setModelCalls++;
  }

  @override
  Future<void> setModelFromFileDescriptor(
    int fd, {
    int? size,
    required llama.LlamaCppModelParams params,
  }) async {
    setModelCalls++;
  }

  @override
  Future<void> loadMultimodalProjector(String path) async {}

  @override
  Future<void> unloadMultimodalProjector() async {}

  @override
  Future<void> setLora(String path, {double scale = 1.0}) async {
    loras.add((path, scale));
  }

  @override
  Future<void> clearLoras() async {
    loras.clear();
  }

  @override
  Future<int> countTokens(String text) async => 4;

  @override
  Stream<llama.LlamaCompletionChunk> create(
    List<llama.LlamaChatMessage> messages, {
    required llama.GenerationParams params,
    bool enableThinking = false,
    Map<String, dynamic>? responseFormat,
  }) async* {
    yield llama.LlamaCompletionChunk(
      id: 'c1',
      object: 'chat.completion.chunk',
      created: 1,
      model: 'test',
      choices: [
        llama.LlamaCompletionChunkChoice(
          index: 0,
          delta: llama.LlamaCompletionChunkDelta(
            content: '## Heading\n- **Bold** & `code`',
          ),
        ),
      ],
    );
  }

  @override
  Future<String> getBackendName() async => 'CPU';

  @override
  Future<llama.BackendPerfContextData?> getPerformanceContext() async => null;

  @override
  void cancelGeneration() {}

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }
}

class _FakeEdgeSession implements edge.InferenceModelSession {
  @override
  edge.SessionMetrics getSessionMetrics() => edge.SessionMetrics(
    inputTokens: 10,
    outputTokens: 4,
    timeToFirstTokenMs: 12,
    tokensPerSecond: 20,
  );

  @override
  Future<int> sizeInTokens(String text) async => 4;

  @override
  Future<void> stopGeneration() async {}

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeEdgeChat implements edge.InferenceChat {
  @override
  final edge.InferenceModelSession session = _FakeEdgeSession();

  @override
  Future<void> addQueryChunk(
    edge.Message message, [
    bool noTool = false,
    bool prefix = false,
  ]) async {}

  @override
  Future<void> clearHistory({List<edge.Message>? replayHistory}) async {}

  @override
  Stream<edge.ModelResponse> generateChatResponseAsync() async* {
    yield const edge.TextResponse('edge ok');
  }

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeEdgeModel implements edge.InferenceModel {
  @override
  edge.PreferredBackend? get activeBackend => edge.PreferredBackend.cpu;

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #openChat) {
      return Future<edge.InferenceChat>.value(_FakeEdgeChat());
    }
    return super.noSuchMethod(invocation);
  }
}

class _FakeResidentRuntime
    implements ChatRuntime, MeasuredRuntime, ResidentModelRuntime {
  final ValueNotifier<ResidentModelInfo?> _resident = ValueNotifier(null);
  int preloadCalls = 0;
  int unloadCalls = 0;
  int answerCalls = 0;
  String replyText = '<think>\nPlan\n</think>\n## Summary\n- **Bold** & `code`';
  RuntimeMetrics? nextMetrics;
  @override
  RuntimeMetrics? lastMetrics;

  @override
  ValueListenable<ResidentModelInfo?> get residentModel => _resident;

  @override
  Future<void> preload(ChatModel model, Profile profile) async {
    preloadCalls++;
    _resident.value = ResidentModelInfo(
      modelId: model.id,
      modelLabel: model.label,
      engine: model.engine,
      backend: profile.backend,
      status: ResidentModelStatus.loaded,
      loadedAt: DateTime(2026),
      kvCacheType: profile.kvCacheType,
      contextWindow: profile.window,
    );
  }

  @override
  Future<void> unload() async {
    unloadCalls++;
    _resident.value = null;
  }

  @override
  Stream<String> answer(
    ChatModel model,
    Profile profile,
    List<Exchange> history,
    String text,
    String? image, {
    String? audio,
  }) async* {
    answerCalls++;
    _resident.value = ResidentModelInfo(
      modelId: model.id,
      modelLabel: model.label,
      engine: model.engine,
      backend: profile.backend,
      status: ResidentModelStatus.generating,
      loadedAt: DateTime(2026),
      kvCacheType: profile.kvCacheType,
      contextWindow: profile.window,
    );
    yield replyText;
    lastMetrics = nextMetrics;
    _resident.value = _resident.value?.copyWith(
      status: ResidentModelStatus.loaded,
    );
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> release() => unload();
}

Future<void> _settleRealAsync(WidgetTester tester, {Finder? waitFor}) async {
  await tester.runAsync(() async {
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
      await tester.pump();
      if (waitFor != null && waitFor.evaluate().isNotEmpty) break;
    }
  });
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Catalog Gemma 4 Q4 & ONNX fixes', () {
    test('catalog includes HauhauCS Gemma 4 E2B & E4B Q4_K_P and valid ONNX repos', () {
      final e2b = catalog.firstWhere((m) => m.id == 'e2bQ4');
      final e4b = catalog.firstWhere((m) => m.id == 'e4bQ4');
      expect(e2b.label, contains('Q4_K_P'));
      expect(e2b.edition, 'HauhauCS Aggressive');
      expect(e2b.projector, e2bVision);
      expect(e2b.weights.sha.length, 64);
      expect(e2b.weights.url, contains('HauhauCS/Gemma-4-E2B'));

      expect(e4b.label, contains('Q4_K_P'));
      expect(e4b.edition, 'HauhauCS Aggressive');
      expect(e4b.projector, e4bVision);
      expect(e4b.weights.sha.length, 64);
      expect(e4b.weights.url, contains('HauhauCS/Gemma-4-E4B'));

      expect(qwen25Onnx.format, ModelFormat.onnx);
      expect(qwen25Onnx.weights.name, endsWith('/genai_config.json'));
      expect(
        qwen25Onnx.huggingFaceRepo,
        'xiaoyao9184/Qwen2.5-0.5B-Instruct-onnx-genai',
      );
      expect(phi4MiniOnnx.format, ModelFormat.onnx);
      expect(phi4MiniOnnx.weights.name, endsWith('/genai_config.json'));
      expect(phi4MiniOnnx.huggingFaceRepo, 'microsoft/Phi-4-mini-instruct-onnx');
    });
  });

  group('Download Queue, Background Service bridge & ONNX directory installer', () {
    late Directory dir;
    late HttpServer server;
    HttpOverrides? savedHttpOverrides;

    setUp(() async {
      savedHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      dir = await Directory.systemTemp.createTemp('pocket_queue_test');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ArtifactStore.channel, (call) async {
            if (call.method == 'space') return 1024 * 1024 * 1024;
            if (call.method == 'enqueueDownload') return false;
            return null;
          });
    });

    tearDown(() async {
      HttpOverrides.global = savedHttpOverrides;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ArtifactStore.channel, null);
      await server.close(force: true);
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    test('enqueues multiple artifacts and ONNX multi-file directory in FIFO order', () async {
      final fileA = utf8.encode('alpha-model-bytes');
      final fileB = utf8.encode('beta-model-bytes-longer');
      final onnxWeights = utf8.encode('fake-onnx-binary');
      final onnxConfig = utf8.encode('{"model":{"type":"qwen2"}}');

      final firstGate = Completer<void>();
      final firstStarted = Completer<void>();
      final servedOrder = <String>[];

      server.listen((req) async {
        servedOrder.add(req.uri.path);
        if (req.uri.path == '/a.gguf') {
          if (!firstStarted.isCompleted) firstStarted.complete();
          await firstGate.future;
          req.response.add(fileA);
        } else if (req.uri.path == '/b.gguf') {
          req.response.add(fileB);
        } else if (req.uri.path == '/onnx/model.onnx') {
          req.response.add(onnxWeights);
        } else if (req.uri.path == '/onnx/genai_config.json') {
          req.response.add(onnxConfig);
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final baseUrl = 'http://127.0.0.1:${server.port}';
      final artA = Artifact(
        'a.gguf',
        sha256.convert(fileA).toString(),
        fileA.length,
        '$baseUrl/a.gguf',
      );
      final artB = Artifact(
        'b.gguf',
        sha256.convert(fileB).toString(),
        fileB.length,
        '$baseUrl/b.gguf',
      );
      final onnxModel = ChatModel(
        'test_onnx',
        'Test ONNX',
        Artifact(
          'onnx/test_onnx/genai_config.json',
          '',
          onnxWeights.length + onnxConfig.length,
        ),
        family: ModelFamily.qwen3,
        format: ModelFormat.onnx,
        huggingFaceRepo: 'org/test-onnx',
      );

      final store = ArtifactStore(
        dir,
        onnxResolver: (repo) async => [
          // Intentionally put genai_config.json first to prove it is written last.
          (name: 'genai_config.json', url: '$baseUrl/onnx/genai_config.json'),
          (name: 'model.onnx', url: '$baseUrl/onnx/model.onnx'),
        ],
      );

      final futA = store.enqueueDownload(artA, label: 'Model A');
      await firstStarted.future;
      final futB = store.enqueueDownload(artB, label: 'Model B');
      final futOnnx = store.enqueueOnnxDownload(onnxModel);

      // Duplicate enqueue returns same future cleanly.
      final futBDup = store.enqueueDownload(artB, label: 'Model B');
      expect(store.downloadQueue.length, 3);
      expect(store.queuePosition(artA.name), 0);
      expect(store.queuePosition(artB.name), 1);
      expect(store.queuePosition(onnxModel.weights.name), 2);
      expect(store.isModelDownloading(onnxModel), true);

      // Dequeue Model B while Model A is still downloading.
      await store.cancelDownload(artB.name);
      await futB;
      await futBDup;
      expect(store.downloadQueue.length, 2);
      expect(store.has(artB), false);

      // Release Model A so Model A finishes and ONNX starts next.
      firstGate.complete();
      await Future.wait([futA, futOnnx]);

      expect(store.has(artA), true);
      expect(store.ready(onnxModel), true);
      expect(store.downloadQueue, isEmpty);
      expect(
        servedOrder,
        ['/a.gguf', '/onnx/model.onnx', '/onnx/genai_config.json'],
      );

      // Removing ONNX removes entire directory cleanly.
      await store.remove(onnxModel);
      expect(store.ready(onnxModel), false);
      expect(store.file(onnxModel.weights).parent.existsSync(), false);
    });

    test('handles native foreground service events, sync and error mapping', () async {
      final nativeCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ArtifactStore.channel, (call) async {
            nativeCalls.add(call.method);
            if (call.method == 'enqueueDownload') return true;
            if (call.method == 'downloadStatus') {
              return {
                'active': {
                  'id': 'resumed.gguf',
                  'label': 'Resumed Model',
                  'state': 'verifying',
                  'downloadedBytes': 100,
                  'totalBytes': 100,
                },
                'queued': [
                  {
                    'id': 'next.gguf',
                    'label': 'Next Model',
                    'totalBytes': 200,
                  },
                ],
              };
            }
            return null;
          });

      final store = ArtifactStore(dir);
      await store.syncNativeDownloads();
      expect(store.downloadQueue.length, 2);
      expect(store.verifying, true);

      // Complete resumed native item & cancel queued native item.
      store.handleNativeDownloadEvent({
        'type': 'complete',
        'id': 'resumed.gguf',
        'downloadedBytes': 100,
        'totalBytes': 100,
      });
      expect(store.downloadQueue.length, 1);

      await store.cancelAllDownloads();
      expect(nativeCalls, contains('cancelAllDownloads'));
      store.handleNativeDownloadEvent({'type': 'cancelled', 'id': 'next.gguf'});
      expect(store.downloadQueue, isEmpty);

      // Enqueue via native service and exercise progress -> verifying -> error.
      final art = Artifact('native.gguf', 'a' * 64, 500, 'https://example.com/a');
      final fut = store.enqueueDownload(art, label: 'Native');
      await Future<void>.delayed(Duration.zero);
      store.handleNativeDownloadEvent({
        'type': 'progress',
        'id': art.name,
        'downloadedBytes': 250,
        'totalBytes': 500,
      });
      expect(store.progress, closeTo(0.5, 0.01));
      store.handleNativeDownloadEvent({
        'type': 'error',
        'id': art.name,
        'code': 'notEnoughSpace',
      });
      await expectLater(
        fut,
        throwsA(
          isA<AppProblem>().having((p) => p.code, 'code', Problem.notEnoughSpace),
        ),
      );
    });

    test('tracks ONNX partial bytes and discards partial ONNX directory', () async {
      final store = ArtifactStore(dir);
      final onnxDir = store.file(qwen25Onnx.weights).parent;
      await onnxDir.create(recursive: true);
      await File('${onnxDir.path}/model.onnx.download').writeAsBytes([1, 2, 3, 4]);
      expect(store.partialBytes(qwen25Onnx.weights), 4);
      store.discardPartial(qwen25Onnx.weights);
      expect(store.partialBytes(qwen25Onnx.weights), 0);
      expect(onnxDir.existsSync(), false);
    });

    testWidgets('ModelsView displays Download Queue Card without greying out other models', (
      tester,
    ) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ArtifactStore.channel, (call) async {
            if (call.method == 'enqueueDownload') return true;
            return null;
          });
      final store = ArtifactStore(dir);
      final db = ChatStore(NativeDatabase.memory());
      addTearDown(db.close);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModelsView(
              files: store,
              db: db,
              choose: (_) async {},
              remove: (_) async {},
            ),
          ),
        ),
      );
      await tester.pump();

      // Queue two downloads back-to-back: second download button is NOT greyed out!
      final downloads = find.byIcon(Icons.download_outlined);
      expect(downloads, findsWidgets);
      await tester.tap(downloads.first);
      await tester.pump();
      // Second download button remains enabled even while first is downloading!
      await tester.tap(find.byIcon(Icons.download_outlined).first);
      await tester.pump();

      expect(find.text('Download queue (2)'), findsOneWidget);
      expect(find.text('Queued (#2)'), findsWidgets);
      expect(find.text('Cancel all'), findsOneWidget);

      // Remove second item from queue via close icon.
      await tester.tap(find.byTooltip('Remove from queue').first);
      await tester.pump();
      expect(find.text('Download queue (1)'), findsOneWidget);

      // Cancel active download cleanly.
      await tester.tap(find.text('Cancel transfer'));
      await tester.pump();
      store.handleNativeDownloadEvent({
        'type': 'cancelled',
        'id': store.downloadQueue.first.id,
      });
      await tester.pump();
      expect(store.downloadQueue, isEmpty);
    });
  });

  group('Formatted text rendering and raw vs formatted copy', () {
    test('formattedPlainText strips markdown & think tags cleanly', () {
      const raw = '''
<think>
Internal thoughts
</think>
# Main Title
## Subhead
- **Bold item** with *italic*, ~~strike~~, and `inline()`
```dart
final x = 42;
```
Plain __underlined bold__.''';
      final plain = formattedPlainText(raw);
      expect(plain, contains('Main Title'));
      expect(plain, contains('Subhead'));
      expect(plain, contains('• Bold item with italic, strike, and inline()'));
      expect(plain, contains('final x = 42;'));
      expect(plain, contains('Plain underlined bold.'));
      expect(plain, isNot(contains('**')));
      expect(plain, isNot(contains('```')));
      expect(plain, isNot(contains('<think>')));
    });

    testWidgets('PocketChat copies both formatted & raw text for input and output', (
      tester,
    ) async {
      final root = Directory.systemTemp.createTempSync('pocket_copy_test');
      addTearDown(() => root.deleteSync(recursive: true));
      final files = ArtifactStore(Directory('${root.path}/models'));
      files.root.createSync(recursive: true);
      files.file(catalog.first.weights).createSync(recursive: true);
      final db = ChatStore(NativeDatabase.memory());
      addTearDown(db.close);

      String? clipboardText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboardText = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      final runtime = _FakeResidentRuntime();
      await tester.runAsync(
        () => tester.pumpWidget(
          PocketChat(
            db: db,
            files: files,
            root: root,
            runtime: runtime,
            saveLanguage: (_) async {},
          ),
        ),
      );
      await _settleRealAsync(tester, waitFor: find.byType(EditableText));

      await tester.enterText(find.byType(EditableText).last, '**User** `prompt`');
      await tester.runAsync(() => tester.tap(find.byTooltip('Send')));
      await _settleRealAsync(tester, waitFor: find.byType(FormattedMessageText));

      // Both user input and assistant output render with FormattedMessageText.
      expect(find.byType(FormattedMessageText), findsNWidgets(2));

      // Copy formatted & raw on user input (first Copy / Copy raw buttons).
      await tester.tap(find.byTooltip('Copy').first);
      await tester.pump();
      expect(clipboardText, 'User prompt');

      await tester.tap(find.byTooltip('Copy raw').first);
      await tester.pump();
      expect(clipboardText, '**User** `prompt`');

      // Copy formatted & raw on assistant output (last Copy / Copy raw buttons).
      await tester.tap(find.byTooltip('Copy').last);
      await tester.pump();
      expect(clipboardText, contains('Summary'));
      expect(clipboardText, contains('• Bold & code'));
      expect(clipboardText, isNot(contains('**')));

      await tester.tap(find.byTooltip('Copy raw').last);
      await tester.pump();
      expect(clipboardText, runtime.replyText);
    });
  });

  group('Persistent In-Memory Model Manager', () {
    test('LlamaCppRuntime, LocalRuntime, ExecuTorchRuntime & EngineRuntime stay resident across chats and support preload/unload', () async {
      final dir = await Directory.systemTemp.createTemp('pocket_resident_test');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final files = ArtifactStore(dir);
      final llamaModel = catalog.first;
      final liteModel = catalog.firstWhere((m) => m.id == 'e2bLite');
      final pteModel = qwen3ExecuTorch;

      await files.file(llamaModel.weights).create(recursive: true);
      await files.file(liteModel.weights).create(recursive: true);
      await files.file(pteModel.weights).create(recursive: true);
      await files.file(pteModel.tokenizer!).create(recursive: true);

      final fakeLlama = _FakeLlamaDriver();
      final llamaRt = LlamaCppRuntime(files, createDriver: () => fakeLlama);
      final localRt = LocalRuntime(
        files,
        loadModel: (m, p, v, a) async => _FakeEdgeModel(),
      );
      var execLoads = 0;
      final execRt = ExecuTorchRuntime(
        files,
        load: (w, t) async {
          execLoads++;
          return (
            reset: () {},
            generate: (prompt, {config = const GenConfig()}) async* {
              yield 'pte reply';
            },
            stop: () {},
            dispose: () async {},
          );
        },
      );
      final engineRt = EngineRuntime({
        InferenceEngine.llamaCpp: llamaRt,
        InferenceEngine.liteRtLm: localRt,
        InferenceEngine.onnx: localRt,
        InferenceEngine.execuTorch: execRt,
      });

      const prof = Profile();
      // Preload llama.cpp model into RAM.
      await engineRt.preload(llamaModel, prof);
      expect(engineRt.residentModel.value?.modelId, llamaModel.id);
      expect(engineRt.residentModel.value?.status, ResidentModelStatus.loaded);
      expect(fakeLlama.setModelCalls, 1);

      // Run 2 separate new chats (empty history) -> ZERO reload!
      final reply1 = await engineRt
          .answer(llamaModel, prof, const [], 'First chat', null)
          .join();
      final reply2 = await engineRt
          .answer(llamaModel, prof, const [], 'Second new chat', null)
          .join();
      expect(reply1, isNotEmpty);
      expect(reply2, isNotEmpty);
      expect(fakeLlama.setModelCalls, 1);
      expect(engineRt.residentModel.value?.status, ResidentModelStatus.loaded);

      // Switch in RAM to LiteRT-LM -> unloads llama.cpp first!
      await engineRt.preload(liteModel, prof);
      expect(fakeLlama.disposeCalls, 1);
      expect(engineRt.residentModel.value?.modelId, liteModel.id);
      expect(
        await engineRt.answer(liteModel, prof, const [], 'Hi', null).join(),
        'edge ok',
      );
      expect(engineRt.residentModel.value?.status, ResidentModelStatus.loaded);

      // Switch in RAM to ExecuTorch and unload cleanly.
      await engineRt.preload(pteModel, prof);
      expect(execLoads, 1);
      expect(engineRt.residentModel.value?.modelId, pteModel.id);
      expect(
        await engineRt.answer(pteModel, prof, const [], 'Hi', null).join(),
        'pte reply',
      );
      expect(execLoads, 1);

      await engineRt.unload();
      expect(engineRt.residentModel.value, isNull);
    });

    testWidgets('Memory manager sheet monitors RAM, preloads, switches and unloads', (
      tester,
    ) async {
      final root = Directory.systemTemp.createTempSync('pocket_ram_ui');
      addTearDown(() => root.deleteSync(recursive: true));
      final files = ArtifactStore(Directory('${root.path}/models'));
      files.root.createSync(recursive: true);
      files.file(catalog[0].weights).createSync(recursive: true);
      files.file(catalog[1].weights).createSync(recursive: true);
      final db = ChatStore(NativeDatabase.memory());
      addTearDown(db.close);
      final runtime = _FakeResidentRuntime();

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModelsView(
              files: files,
              db: db,
              runtime: runtime,
              choose: (_) async {},
              remove: (_) async {},
              preload: (m) => runtime.preload(m, const Profile()),
              unload: runtime.unload,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ResidentModelCard), findsOneWidget);
      expect(find.text('No model in RAM'), findsOneWidget);

      // Load first installed model directly from its card.
      await tester.tap(find.text('Load into RAM').first);
      await tester.pumpAndSettle();
      expect(runtime.preloadCalls, 1);
      expect(find.textContaining('In-memory model:'), findsOneWidget);

      // Open Memory Manager sheet and switch to second model, then unload.
      await tester.tap(find.text('Switch in RAM'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Switch in RAM').last);
      await tester.pumpAndSettle();
      expect(runtime.preloadCalls, 2);

      await tester.tap(find.text('Unload').last);
      await tester.pumpAndSettle();
      expect(runtime.unloadCalls, 1);
      expect(find.text('No model in RAM'), findsWidgets);
    });
  });

  group('System Health Telemetry, Schema v5 Migration & Overtime Charts', () {
    test('HealthSample JSON, HealthSummary, and SystemHealthService session recording', () async {
      var tick = 0;
      var baselineReset = false;
      final service = SystemHealthService(
        interval: const Duration(milliseconds: 20),
        resetBaseline: () async => baselineReset = true,
        probe: () async {
          tick++;
          return {
            'appRssMb': 350.0 + tick * 10,
            'peakRssMb': 420.0,
            'deviceUsedRamMb': 3200.0,
            'deviceAvailRamMb': 2800.0 - tick * 15,
            'deviceTotalRamMb': 6000.0,
            'cpuPercent': 40.0 + tick * 5,
            'gpuPercent': 18.5,
            'tpuPercent': 62.0,
            'isGooglePixel': true,
            'pixelTpuDetected': true,
            'thermalStatus': 'LIGHT',
            'batteryTempC': 36.4,
          };
        },
      );

      final session = await service.startSession();
      await Future<void>.delayed(const Duration(milliseconds: 55));
      final samples = await session.finish();
      expect(baselineReset, true);
      expect(samples.length, greaterThanOrEqualTo(2));

      final encoded = HealthSample.encodeList(samples);
      final decoded = HealthSample.decodeList(encoded);
      expect(decoded.length, samples.length);
      expect(HealthSample.decodeList('not-json'), isEmpty);

      final summary = HealthSummary.of(decoded)!;
      expect(summary.isGooglePixel, true);
      expect(summary.hasGpu, true);
      expect(summary.hasTpu, true);
      expect(summary.peakAppRssMb, greaterThanOrEqualTo(360));
      expect(summary.minDeviceAvailRamMb, lessThanOrEqualTo(2785));
      expect(summary.peakCpuPercent, greaterThanOrEqualTo(45));
      expect(summary.peakTpuPercent, 62.0);
      expect(summary.peakTempC, 36.4);

      // Fallback when channel throws MissingPluginException (host Linux RSS).
      final fallback = await const SystemHealthService().snapshot(tMs: 10);
      expect(fallback, isNotNull);
      expect(fallback!.appRssMb, greaterThan(0));
    });

    test('migrates v4 SQLite database to v5 and stores/reads chatHealthHistory', () async {
      final tmp = await Directory.systemTemp.createTemp('pocket_v4_mig');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final dbFile = File('${tmp.path}/v4.sqlite');
      final raw = sqlite.sqlite3.open(dbFile.path);
      raw.execute('PRAGMA user_version = 4');
      raw.execute(
        'CREATE TABLE profiles(model TEXT PRIMARY KEY, settings TEXT NOT NULL)',
      );
      raw.execute(
        'CREATE TABLE chats(id INTEGER PRIMARY KEY, title TEXT NOT NULL, model TEXT NOT NULL, settings TEXT NOT NULL, updated INTEGER NOT NULL)',
      );
      raw.execute(
        'CREATE TABLE turns(id INTEGER PRIMARY KEY, chat INTEGER NOT NULL, question TEXT NOT NULL, image TEXT, audio TEXT)',
      );
      raw.execute(
        'CREATE TABLE attempts(id INTEGER PRIMARY KEY, turn INTEGER NOT NULL, answer TEXT NOT NULL DEFAULT \'\', status TEXT NOT NULL, settings TEXT NOT NULL, error TEXT, error_detail TEXT)',
      );
      raw.execute(
        'CREATE TABLE inference_runs(attempt INTEGER PRIMARY KEY, started INTEGER NOT NULL, model TEXT NOT NULL, engine TEXT NOT NULL, preferred_backend TEXT NOT NULL, backend TEXT, elapsed_ms REAL NOT NULL, ttft_ms REAL, native_ttft_ms REAL, prefill_ms REAL, tokens_per_second REAL, input_tokens INTEGER, output_tokens INTEGER, mtp_requested INTEGER, speculative_mode TEXT, draft_tokens INTEGER, accepted_draft_tokens INTEGER, lora_id TEXT, cached_prompt_tokens INTEGER, peak_rss_mb REAL)',
      );
      raw.execute(
        'CREATE TABLE custom_models(id TEXT PRIMARY KEY, metadata TEXT NOT NULL, proprietary INTEGER NOT NULL DEFAULT 0)',
      );
      raw.dispose();

      final store = ChatStore(NativeDatabase(dbFile));
      addTearDown(store.close);
      final controller = ConversationController(
        store,
        _FakeResidentRuntime(),
        healthService: SystemHealthService(
          probe: () async => {
            'appRssMb': 512.0,
            'deviceAvailRamMb': 3400.0,
            'deviceTotalRamMb': 6144.0,
            'cpuPercent': 72.5,
            'isGooglePixel': true,
            'tpuPercent': 35.0,
          },
        ),
      );
      int? chatId;
      await controller.send(
        chat: null,
        model: catalog.first,
        profile: const Profile(),
        question: 'Measure health',
        image: null,
        onSaved: (id) async => chatId = id,
      );
      final history = await store.chatHealthHistory(chatId!);
      expect(history, hasLength(1));
      expect(history.first.question, 'Measure health');
      expect(history.first.run.healthSamples, isNotEmpty);
      expect(history.first.run.healthSamples.first.tpuPercent, 35.0);
    });

    testWidgets('SystemHealthView renders RAM, CPU, GPU & Pixel TPU charts and switches turns', (
      tester,
    ) async {
      final run1 = InferenceRun(
        model: catalog.first.id,
        engine: InferenceEngine.llamaCpp.name,
        preferredBackend: 'cpu',
        startedAt: DateTime(2026),
        status: 'complete',
        elapsedMs: 1200,
        metrics: const RuntimeMetrics(backend: 'cpu', tokensPerSecond: 18.4),
        healthSamples: const [
          HealthSample(
            tMs: 0,
            appRssMb: 420,
            deviceAvailRamMb: 3600,
            deviceTotalRamMb: 6144,
            cpuPercent: 55,
            gpuPercent: 22,
            tpuPercent: 48,
            isGooglePixel: true,
            pixelTpuDetected: true,
            thermalStatus: 'NONE',
            batteryTempC: 34.5,
          ),
          HealthSample(
            tMs: 1000,
            appRssMb: 480,
            deviceAvailRamMb: 3500,
            deviceTotalRamMb: 6144,
            cpuPercent: 84,
            gpuPercent: 30,
            tpuPercent: 70,
            isGooglePixel: true,
            pixelTpuDetected: true,
            thermalStatus: 'LIGHT',
            batteryTempC: 35.8,
          ),
        ],
      );
      final run2 = InferenceRun(
        model: catalog.first.id,
        engine: InferenceEngine.llamaCpp.name,
        preferredBackend: 'cpu',
        startedAt: DateTime(2026),
        status: 'complete',
        elapsedMs: 600,
        metrics: const RuntimeMetrics(backend: 'cpu', tokensPerSecond: 20.1),
        healthSamples: const [
          HealthSample(
            tMs: 0,
            appRssMb: 490,
            deviceAvailRamMb: 3480,
            deviceTotalRamMb: 6144,
            cpuPercent: 60,
            isGooglePixel: true,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: SystemHealthView.forTurns(
            title: 'Pixel Benchmark Chat',
            turns: [
              (turnId: 1, question: 'First turn', run: run1),
              (turnId: 2, question: 'Second turn', run: run2),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('RAM usage over time (MB)'), findsOneWidget);
      expect(find.text('Pixel TPU'), findsOneWidget);
      expect(find.text('All turns'), findsOneWidget);
      expect(find.text('Turn 1'), findsOneWidget);
      expect(find.text('Turn 2'), findsOneWidget);

      final mainScroll = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.text('CPU / GPU / TPU load over time (%)'),
        200,
        scrollable: mainScroll,
      );
      expect(find.text('CPU / GPU / TPU load over time (%)'), findsOneWidget);

      // Select Turn 2 (restricted GPU/TPU -> displays honest sensor note).
      await tester.scrollUntilVisible(
        find.text('Turn 2'),
        -200,
        scrollable: mainScroll,
      );
      await tester.tap(find.text('Turn 2'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.textContaining('SELinux'),
        200,
        scrollable: mainScroll,
      );
      expect(find.textContaining('SELinux'), findsOneWidget);

      // Copy JSON export button works.
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => null,
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });
      await tester.tap(find.byTooltip('Export JSON'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('Copied report to clipboard.'), findsOneWidget);
    });

    testWidgets('History tab & InferenceStats open SystemHealthView', (
      tester,
    ) async {
      final root = Directory.systemTemp.createTempSync('pocket_hist_health');
      addTearDown(() => root.deleteSync(recursive: true));
      final files = ArtifactStore(Directory('${root.path}/models'));
      files.root.createSync(recursive: true);
      files.file(catalog.first.weights).createSync(recursive: true);
      final db = ChatStore(NativeDatabase.memory());
      addTearDown(db.close);

      await tester.runAsync(
        () => tester.pumpWidget(
          PocketChat(
            db: db,
            files: files,
            root: root,
            runtime: _FakeResidentRuntime(),
            saveLanguage: (_) async {},
          ),
        ),
      );
      await _settleRealAsync(tester, waitFor: find.byType(EditableText));

      // Send a turn so health samples are persisted.
      await tester.enterText(find.byType(EditableText).last, 'Check telemetry');
      await tester.runAsync(() => tester.tap(find.byTooltip('Send')));
      await _settleRealAsync(tester, waitFor: find.textContaining('In RAM:'));

      // Open Memory Manager from Chat quick bar pill, check RAM state, close.
      await tester.tap(find.textContaining('In RAM:').first);
      await _settleRealAsync(tester);
      expect(find.text('Switch to another installed model'), findsOneWidget);
      Navigator.of(
        tester.element(find.text('Switch to another installed model')),
      ).pop();
      await _settleRealAsync(tester);

      // Open History tab and tap the System health chart button on the chat row.
      await tester.tap(find.text('History'));
      await _settleRealAsync(tester);
      await tester.tap(find.byTooltip('System health chart').first);
      await _settleRealAsync(tester);
      expect(find.byType(SystemHealthView), findsOneWidget);
      expect(find.text('RAM usage over time (MB)'), findsOneWidget);
      await tester.pageBack();
      await _settleRealAsync(tester);

      // Open Inference statistics and navigate to SystemHealthView from attempt.
      await tester.tap(find.byTooltip('Inference statistics'));
      await _settleRealAsync(tester);
      expect(find.byType(InferenceStatsView), findsOneWidget);
      await tester.tap(find.text(catalog.first.label));
      await _settleRealAsync(tester);
      await tester.scrollUntilVisible(
        find.text('System health chart'),
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('System health chart'));
      await _settleRealAsync(tester);
      expect(find.byType(SystemHealthView), findsOneWidget);
    });

    testWidgets('per-message tok/s updates accurately when switching historical chats', (
      tester,
    ) async {
      final root = Directory.systemTemp.createTempSync('pocket_hist_tps');
      addTearDown(() => root.deleteSync(recursive: true));
      final files = ArtifactStore(Directory('${root.path}/models'));
      files.root.createSync(recursive: true);
      files.file(catalog.first.weights).createSync(recursive: true);
      final db = ChatStore(NativeDatabase.memory());
      addTearDown(db.close);
      final runtime = _FakeResidentRuntime()
        ..replyText = 'First reply'
        ..nextMetrics = const RuntimeMetrics(
          backend: 'cpu',
          tokensPerSecond: 12.5,
          peakRssMb: 410,
        );

      await tester.runAsync(
        () => tester.pumpWidget(
          PocketChat(
            db: db,
            files: files,
            root: root,
            runtime: runtime,
            saveLanguage: (_) async {},
          ),
        ),
      );
      await _settleRealAsync(tester, waitFor: find.byType(EditableText));

      // Chat A: 12.5 tok/s
      await tester.enterText(find.byType(EditableText).last, 'Chat A prompt');
      await tester.runAsync(() => tester.tap(find.byTooltip('Send')));
      await _settleRealAsync(tester, waitFor: find.textContaining('12.5 tok/s'));
      expect(find.textContaining('12.5 tok/s'), findsOneWidget);

      // Start Chat B with a different speed: 44.8 tok/s
      runtime
        ..replyText = 'Second reply'
        ..nextMetrics = const RuntimeMetrics(
          backend: 'gpu',
          tokensPerSecond: 44.8,
          peakRssMb: 520,
        );
      await tester.runAsync(
        () => tester.tap(find.byTooltip('New conversation')),
      );
      await _settleRealAsync(tester, waitFor: find.text('Start a conversation'));
      await tester.enterText(find.byType(EditableText).last, 'Chat B prompt');
      await tester.runAsync(() => tester.tap(find.byTooltip('Send')));
      await _settleRealAsync(tester, waitFor: find.textContaining('44.8 tok/s'));
      expect(find.textContaining('44.8 tok/s'), findsOneWidget);
      expect(find.textContaining('12.5 tok/s'), findsNothing);

      // Reopen historical Chat A from History -> must show 12.5 tok/s, NOT 44.8 tok/s!
      await tester.tap(find.text('History'));
      await _settleRealAsync(tester, waitFor: find.text('Chat A prompt'));
      await tester.runAsync(() => tester.tap(find.text('Chat A prompt')));
      await _settleRealAsync(tester, waitFor: find.textContaining('12.5 tok/s'));
      expect(find.textContaining('12.5 tok/s'), findsOneWidget);
      expect(find.textContaining('44.8 tok/s'), findsNothing);
    });
  });
}
