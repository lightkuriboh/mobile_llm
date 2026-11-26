import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/application/app_problem.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/runtime.dart';

class FakeSession implements edge.InferenceModelSession {
  int stops = 0;
  @override
  edge.SessionMetrics getSessionMetrics() => edge.SessionMetrics(
    inputTokens: 123,
    outputTokens: 12,
    timeToFirstTokenMs: 45,
    tokensPerSecond: 18,
  );
  @override
  Future<void> stopGeneration() async => stops++;
  @override
  Future<int> sizeInTokens(String text) async => text.length;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeChat implements edge.InferenceChat {
  @override
  final FakeSession session = FakeSession();
  final responses = StreamController<edge.ModelResponse>();
  final started = Completer<void>();
  List<edge.Message>? history;
  edge.Message? query;
  int closes = 0;
  @override
  Future<void> addQueryChunk(
    edge.Message message, [
    bool noTool = false,
    bool prefix = false,
  ]) async => query = message;
  @override
  Future<void> clearHistory({List<edge.Message>? replayHistory}) async =>
      history = replayHistory;
  @override
  Stream<edge.ModelResponse> generateChatResponseAsync() {
    started.complete();
    return responses.stream;
  }

  @override
  Future<void> close() async => closes++;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeModel implements edge.InferenceModel {
  final chats = <FakeChat>[];
  Map<Symbol, dynamic>? settings;
  int closes = 0;
  @override
  edge.PreferredBackend get activeBackend => edge.PreferredBackend.cpu;
  @override
  Future<void> close() async => closes++;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #openChat) {
      settings = invocation.namedArguments;
      final chat = FakeChat();
      chats.add(chat);
      return Future<edge.InferenceChat>.value(chat);
    }
    return super.noSuchMethod(invocation);
  }
}

Matcher problem(Problem code) =>
    isA<AppProblem>().having((e) => e.code, 'code', code);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late ArtifactStore files;
  late FakeModel engine;
  late LocalRuntime runtime;
  late List<(ChatModel, Profile, bool)> loads;
  final model = catalog.first;
  const profile = Profile(
    prompt: 'Use Vietnamese',
    window: 480,
    output: 36,
    seed: 7,
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('runtime-test');
    files = ArtifactStore(root);
    engine = FakeModel();
    loads = [];
    runtime = LocalRuntime(
      files,
      loadModel: (model, profile, vision) async {
        loads.add((model, profile, vision));
        return engine;
      },
    );
  });
  tearDown(() async {
    await runtime.release();
    files.dispose();
    await root.delete(recursive: true);
  });

  test(
    'switching MTP recreates the LiteRT model and reuses matching settings',
    () async {
      final lite = catalog.firstWhere((entry) => entry.id == 'e2bLite');
      await files.file(lite.weights).create();
      const on = Profile(speculativeDecoding: true);
      const off = Profile();
      expect(lite.mtpRequest(true), true);
      expect(lite.mtpRequest(false), false);
      expect(model.mtpRequest(true), isNull);

      for (final (i, settings) in [off, on, on, off].indexed) {
        final pending = runtime
            .answer(lite, settings, [], 'Question', null)
            .join();
        while (engine.chats.length <= i) {
          await Future<void>.delayed(Duration.zero);
        }
        final chat = engine.chats.last;
        await chat.started.future;
        chat.responses.add(edge.TextResponse('Answer'));
        await chat.responses.close();
        expect(await pending, 'Answer');
      }
      expect(loads.map((load) => load.$2.speculativeDecoding), [
        false,
        true,
        false,
      ]);
    },
  );

  test('changes per-chat LoRA without reloading weights', () async {
    final id = 'a' * 64;
    final adapter = File('${root.path}/adapters/${model.id}/$id.gguf');
    await adapter.create(recursive: true);
    await files.file(model.weights).create();
    for (final (index, selected) in [id, null, id].indexed) {
      final settings = Profile(loraId: selected);
      expect(Profile.decode(settings.encode()).loraId, selected);
      final pending = runtime
          .answer(model, settings, [], 'Question', null)
          .join();
      while (engine.chats.length <= index) {
        await Future<void>.delayed(Duration.zero);
      }
      final chat = engine.chats.last;
      await chat.started.future;
      expect(
        engine.settings?[#loraPath],
        selected == null ? null : adapter.path,
      );
      chat.responses.add(edge.TextResponse('Answer'));
      await chat.responses.close();
      expect(await pending, 'Answer');
    }
    expect(loads, hasLength(1));
    await adapter.delete();
    await expectLater(
      runtime.answer(model, Profile(loraId: id), [], 'Question', null),
      emitsError(problem(Problem.loraUnavailable)),
    );
    expect(engine.chats, hasLength(3));
  });

  test('requires a projector only for current or retained images', () async {
    await expectLater(
      runtime.answer(model, profile, [], 'Question', null),
      emitsError(problem(Problem.installModelFirst)),
    );
    await files.file(model.weights).create();
    await expectLater(
      runtime.answer(model, profile, [], 'Question', 'photo.png'),
      emitsError(problem(Problem.projectorRequired)),
    );
    expect(loads, isEmpty);
    await expectLater(
      runtime.answer(
        model,
        profile,
        [(question: 'Photo', image: 'photo.png', answer: 'Previous')],
        'Question',
        null,
      ),
      emitsError(problem(Problem.projectorRequired)),
    );
    expect(loads, [(model, profile, false)]);
  });

  test('prunes older turns, loads vision for replay and reuses it', () async {
    await files.file(model.weights).create();
    final photo = await files.file(model.projector!).writeAsBytes([1, 2, 3]);
    final pending = runtime
        .answer(
          model,
          profile,
          [
            (question: 'x' * 80, image: null, answer: 'y' * 80),
            (question: 'Photo', image: photo.path, answer: 'Blue'),
          ],
          'Color?',
          null,
        )
        .toList();
    while (engine.chats.length < 2) {
      await Future<void>.delayed(Duration.zero);
    }
    final chat = engine.chats.last;
    await chat.started.future;
    chat.responses.add(edge.TextResponse('Xanh'));
    await chat.responses.close();
    expect(await pending, ['Xanh']);
    expect(loads, [(model, profile, false), (model, profile, true)]);
    expect(engine.settings?[#randomSeed], 7);
    expect(engine.settings?[#systemInstruction], profile.prompt);
    expect(chat.history!.map((m) => m.text), ['Photo', 'Blue']);
    expect(chat.history!.first.imageBytes, [1, 2, 3]);
    expect(chat.query?.text, 'Color?');
    expect(runtime.backend, 'cpu');
    expect(runtime.lastMetrics?.inputTokens, 123);
    expect(runtime.lastMetrics?.outputTokens, 12);
    expect(chat.closes, 1);

    final next = runtime
        .answer(model, profile, [], 'What?', photo.path)
        .toList();
    while (engine.chats.length < 3) {
      await Future<void>.delayed(Duration.zero);
    }
    final nextChat = engine.chats.last;
    await nextChat.started.future;
    expect(nextChat.query?.imageBytes, [1, 2, 3]);
    await runtime.stop();
    nextChat.responses.add(edge.TextResponse('late'));
    await nextChat.responses.close();
    expect(await next, isEmpty);
    expect(nextChat.session.stops, 1);
    expect(loads, hasLength(2));
  });

  test(
    'text stays text-only when an old image is pruned and settings change',
    () async {
      await files.file(model.weights).create();
      await files.file(model.projector!).create();
      const changed = Profile(
        prompt: 'Answer in Vietnamese',
        window: 480,
        output: 72,
        temperature: .5,
      );
      final history = [
        (question: 'Old photo', image: 'old.png', answer: 'x' * 80),
      ];
      for (final (index, settings) in [profile, changed].indexed) {
        final pending = runtime
            .answer(model, settings, history, 'Question', null)
            .toList();
        while (engine.chats.length <= index) {
          await Future<void>.delayed(Duration.zero);
        }
        final chat = engine.chats.last;
        await chat.started.future;
        expect(chat.history, isNull);
        expect(engine.settings?[#supportImage], false);
        expect(engine.settings?[#temperature], settings.temperature);
        expect(engine.settings?[#systemInstruction], settings.prompt);
        expect(engine.settings?[#maxOutputTokens], settings.output);
        chat.responses.add(edge.TextResponse('Xanh'));
        await chat.responses.close();
        expect(await pending, ['Xanh']);
      }
      expect(loads, [(model, profile, false)]);
      expect(engine.closes, 0);
    },
  );

  test(
    'rejects an oversized prompt and releases failed model resources',
    () async {
      await files.file(model.weights).create();
      await expectLater(
        runtime.answer(model, profile, [], 'x' * 400, null),
        emitsError(problem(Problem.promptTooLong)),
      );
      expect(engine.closes, 1);
      expect(engine.chats.single.closes, 1);
      expect(runtime.backend, isNull);
    },
  );
}
