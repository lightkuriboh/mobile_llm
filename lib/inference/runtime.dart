import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_edge_ai_llama/flutter_edge_ai_llama.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
// The pinned adapter exposes the conversation here for raw prefill counters.
// ignore: implementation_imports
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart'
    show FfiInferenceModelSession;
import 'package:litertlm_dart/internal.dart' show conversationHandle;

import '../application/app_problem.dart';
import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import 'metrics.dart';

typedef Exchange = ({String question, String? image, String answer});

abstract interface class ChatRuntime {
  Stream<String> answer(
    ChatModel model,
    Profile profile,
    List<Exchange> history,
    String text,
    String? image,
  );
  Future<void> stop();
  Future<void> release();
}

typedef ModelLoader = Future<edge.InferenceModel> Function(
  ChatModel model,
  Profile profile,
  bool vision,
);

class LocalRuntime implements ChatRuntime, MeasuredRuntime {
  LocalRuntime(this.files, {ModelLoader? loadModel}) {
    _loadModel = loadModel ?? _loadNativeModel;
  }
  late final ModelLoader _loadModel;
  final ArtifactStore files;
  edge.InferenceModel? _model;
  edge.InferenceChat? _chat;
  ({String model, int window, String backend, bool vision, bool? mtp})? _key;
  String? _projector;
  bool _stopped = false, _initialized = false;
  String? get backend => _model?.activeBackend?.name;
  @override
  RuntimeMetrics? lastMetrics;
  Future<void> _init() async {
    if (_initialized) return;
    await edge.FlutterEdgeAi.initialize(
      inferenceEngines: [
        LlamaEngineProvider(projectorResolver: (_, _) async => _projector),
        LiteRtLmEngine(),
      ],
    );
    _initialized = true;
  }

  Future<edge.InferenceModel> _loadNativeModel(
    ChatModel model,
    Profile profile,
    bool vision,
  ) async {
    await _init();
    _projector = model.projector != null && vision
        ? files.file(model.projector!).path
        : null;
    await edge.FlutterEdgeAi.installModel(
      modelType: switch (model.family) {
        ModelFamily.gemma4 => edge.ModelType.gemma4,
        ModelFamily.qwen3 => edge.ModelType.qwen3,
        ModelFamily.qwen35 => edge.ModelType.qwen35,
      },
      fileType: switch (model.format) {
        ModelFormat.gguf => edge.ModelFileType.gguf,
        ModelFormat.liteRtLm => edge.ModelFileType.litertlm,
        ModelFormat.pte => throw UnsupportedError(model.format.name),
      },
    ).fromFile(files.file(model.weights).path).install();
    return edge.FlutterEdgeAi.getActiveModel(
      maxTokens: profile.window,
      maxNumImages: vision ? 1 : null,
      supportImage: vision,
      enableSpeculativeDecoding: model.mtpRequest(profile.speculativeDecoding),
      preferredBackend: profile.backend == 'gpu'
          ? edge.PreferredBackend.gpu
          : edge.PreferredBackend.cpu,
    );
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    await _chat?.session.stopGeneration();
  }

  @override
  Future<void> release() async {
    try {
      await _chat?.close();
    } finally {
      _chat = null;
      final model = _model;
      _model = null;
      _key = null;
      await model?.close();
    }
  }

  Future<edge.Message> _user(String text, String? path) async => path == null
      ? edge.Message.text(text: text, isUser: true)
      : edge.Message.withImage(
          text: text,
          imageBytes: await File(path).readAsBytes(),
          isUser: true,
        );

  Future<edge.InferenceChat?> _openChat(
    ChatModel model,
    Profile profile,
    bool vision,
    String? loraPath,
  ) async {
    final key = (
      model: model.id,
      window: profile.window,
      backend: profile.backend,
      vision: vision,
      mtp: model.mtpRequest(profile.speculativeDecoding),
    );
    if (_key != key) {
      await release();
      if (_stopped) return null;
      _model = await _loadModel(model, profile, vision);
      _key = key;
    }
    if (_stopped) return null;
    return _chat = await _model!.openChat(
      systemInstruction: profile.prompt,
      temperature: profile.temperature,
      topP: profile.topP,
      topK: profile.topK,
      randomSeed: profile.seed,
      maxOutputTokens: profile.output,
      loraPath: loraPath,
      supportImage: vision,
    );
  }

  @override
  Stream<String> answer(
    ChatModel model,
    Profile profile,
    List<Exchange> history,
    String text,
    String? image,
  ) async* {
    _stopped = false;
    lastMetrics = null;
    if (!files.ready(model)) {
      throw const AppProblem(Problem.installModelFirst);
    }
    if (image != null && !files.vision(model)) {
      throw const AppProblem(Problem.projectorRequired);
    }
    final loraId = profile.loraId;
    final loraPath = loraId == null
        ? null
        : files.adapterFile(model, loraId)?.path;
    if (loraId != null && loraPath == null) {
      throw const AppProblem(Problem.loraUnavailable);
    }
    // A loaded vision model can also tokenize history. On a cold text
    // follow-up, use the text model to find out which images still fit.
    final startWithVision =
        model.embeddedVision ||
        image != null ||
        (_key?.model == model.id &&
            _key?.window == profile.window &&
            _key?.backend == profile.backend &&
            _key?.vision == true &&
            files.vision(model) &&
            history.any((turn) => turn.image != null));
    try {
      var chat = await _openChat(model, profile, startWithVision, loraPath);
      if (chat == null || _stopped) return;
      var remaining =
          profile.window -
          profile.output -
          128 -
          await chat.session.sizeInTokens('${profile.prompt} $text') -
          (image == null ? 0 : 256);
      if (remaining < 0) {
        throw const AppProblem(Problem.promptTooLong);
      }
      final retained = <Exchange>[];
      for (final turn in history.reversed) {
        remaining -=
            await chat.session.sizeInTokens('${turn.question} ${turn.answer}') +
            16 +
            (turn.image == null ? 0 : 256);
        if (remaining < 0) break;
        retained.add(turn);
      }
      final needsVision =
          model.embeddedVision ||
          image != null ||
          retained.any((turn) => turn.image != null);
      if (needsVision && !files.vision(model)) {
        throw const AppProblem(Problem.projectorRequired);
      }
      if (_stopped) return;
      if (needsVision != startWithVision) {
        chat = await _openChat(model, profile, needsVision, loraPath);
        if (chat == null || _stopped) return;
      }
      final replay = <edge.Message>[];
      for (final t in retained.reversed) {
        replay.add(await _user(t.question, t.image));
        replay.add(edge.Message.text(text: t.answer));
      }
      if (replay.isNotEmpty) await chat.clearHistory(replayHistory: replay);
      if (_stopped) return;
      await chat.addQueryChunk(await _user(text, image));
      if (_stopped) return;
      await for (final part in chat.generateChatResponseAsync()) {
        if (_stopped) break;
        if (part is edge.TextResponse) yield part.token;
      }
      if (!_stopped) {
        edge.SessionMetrics? metrics;
        double? prefillMs;
        try {
          final session = chat.session;
          metrics = session.getSessionMetrics();
          if (session is FfiInferenceModelSession) {
            final prefill = conversationHandle(session.conversation)
                .getNativeBenchmark()
                ?.prefill
                .lastOrNull;
            if (prefill != null && prefill.tokensPerSecond > 0) {
              prefillMs = prefill.tokens * 1000 / prefill.tokensPerSecond;
            }
          }
        } catch (error) {
          debugPrint('Engine metrics unavailable: ${error.runtimeType}');
        }
        lastMetrics = RuntimeMetrics(
          backend: backend,
          inputTokens: metrics != null && metrics.inputTokens > 0
              ? metrics.inputTokens
              : null,
          outputTokens: metrics != null && metrics.outputTokens > 0
              ? metrics.outputTokens
              : null,
          prefillMs: prefillMs,
          engineTtftMs: metrics?.timeToFirstTokenMs,
          tokensPerSecond: metrics?.tokensPerSecond,
        );
      }
    } catch (_) {
      await release();
      rethrow;
    } finally {
      final chat = _chat;
      _chat = null;
      await chat?.close();
    }
  }
}
