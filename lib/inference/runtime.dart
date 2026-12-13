import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
// The pinned adapter exposes the conversation here for raw prefill counters.
// ignore: implementation_imports
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart'
    show FfiInferenceModelSession;
import 'package:litertlm_dart/internal.dart' show conversationHandle;

import '../application/app_log.dart';
import '../application/app_problem.dart';
import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../security/proprietary_vault.dart';
import 'metrics.dart';

typedef Exchange = ({
  String question,
  String? image,
  String? audio,
  String answer,
});

enum ResidentModelStatus { loading, loaded, generating }

class ResidentModelInfo {
  const ResidentModelInfo({
    required this.modelId,
    required this.modelLabel,
    required this.engine,
    required this.backend,
    required this.status,
    required this.loadedAt,
    this.activeLoras = const [],
    this.speculativeMode,
    this.kvCacheType,
    this.contextWindow,
  });

  final String modelId;
  final String modelLabel;
  final InferenceEngine engine;
  final String backend;
  final ResidentModelStatus status;
  final DateTime loadedAt;
  final List<String> activeLoras;
  final String? speculativeMode;
  final String? kvCacheType;
  final int? contextWindow;

  ResidentModelInfo copyWith({
    String? backend,
    ResidentModelStatus? status,
    List<String>? activeLoras,
    String? speculativeMode,
    String? kvCacheType,
    int? contextWindow,
  }) => ResidentModelInfo(
    modelId: modelId,
    modelLabel: modelLabel,
    engine: engine,
    backend: backend ?? this.backend,
    status: status ?? this.status,
    loadedAt: loadedAt,
    activeLoras: activeLoras ?? this.activeLoras,
    speculativeMode: speculativeMode ?? this.speculativeMode,
    kvCacheType: kvCacheType ?? this.kvCacheType,
    contextWindow: contextWindow ?? this.contextWindow,
  );
}

abstract interface class ResidentModelRuntime {
  ValueListenable<ResidentModelInfo?> get residentModel;
  Future<void> preload(ChatModel model, Profile profile);
  Future<void> unload();
}

abstract interface class ChatRuntime {
  Stream<String> answer(
    ChatModel model,
    Profile profile,
    List<Exchange> history,
    String text,
    String? image, {
    String? audio,
  });
  Future<void> stop();
  Future<void> release();
}

typedef ModelLoader =
    Future<edge.InferenceModel> Function(
      ChatModel model,
      Profile profile,
      bool vision,
      bool audio,
    );

/// Shared `flutter_edge_ai` runtime backing **LiteRT-LM 1.22.1** (MTP + LoRA +
/// Vision + Audio + CPU/GPU/NPU) and **ONNX Runtime GenAI 0.10.1** (4th engine).
///
/// Reuses warm sessions across turns whenever model, settings, capabilities,
/// and retained history prefix match — eliminating redundant history & image
/// re-prefill on warm turns.
class LocalRuntime
    implements ChatRuntime, MeasuredRuntime, ResidentModelRuntime {
  LocalRuntime(
    this.files, {
    ModelLoader? loadModel,
    ProprietaryVaultService? vault,
  }) : _vault = vault ?? files.vault {
    _loadModel = loadModel ?? _loadNativeModel;
  }

  late final ModelLoader _loadModel;
  final ArtifactStore files;
  final ProprietaryVaultService _vault;
  final ValueNotifier<ResidentModelInfo?> _resident = ValueNotifier(null);
  @override
  ValueListenable<ResidentModelInfo?> get residentModel => _resident;
  edge.InferenceModel? _model;
  edge.InferenceChat? _chat;
  EphemeralModelHandle? _ephemeral;
  ({
    String model,
    int window,
    String backend,
    bool vision,
    bool audio,
    bool? mtp,
  })?
  _key;
  ({
    String prompt,
    double temperature,
    double topP,
    int topK,
    int? seed,
    int output,
    String? loraPath,
    bool vision,
    bool audio,
  })?
  _sessionKey;
  List<Exchange> _warmHistory = const [];
  bool _stopped = false, _initialized = false;
  String? get backend => _model?.activeBackend?.name;
  @override
  RuntimeMetrics? lastMetrics;

  Future<void> _init() async {
    if (_initialized) return;
    await edge.FlutterEdgeAi.initialize(
      inferenceEngines: [LiteRtLmEngine(), const OnnxEngine()],
      sttBackends: [LiteRtSttBackend()],
      ttsBackends: [LiteRtTtsBackend()],
    );
    _initialized = true;
  }

  edge.PreferredBackend _preferredBackend(String name) =>
      switch (name.toLowerCase()) {
        'gpu' || 'vulkan' || 'metal' || 'opencl' || 'cuda' =>
          edge.PreferredBackend.gpu,
        'npu' => edge.PreferredBackend.npu,
        _ => edge.PreferredBackend.cpu,
      };

  Future<edge.InferenceModel> _loadNativeModel(
    ChatModel model,
    Profile profile,
    bool vision,
    bool audio,
  ) async {
    await _init();
    String modelPath;
    if (model.isProprietary) {
      final handle = await _vault.openEphemeral(
        model.id,
        policyOverride: model.proprietaryPolicy,
      );
      _ephemeral = handle;
      modelPath = handle.procPath;
    } else if (model.format == ModelFormat.onnx) {
      final configFile = files.file(model.weights);
      modelPath = configFile.path;
    } else {
      modelPath = files.file(model.weights).path;
    }

    await edge.FlutterEdgeAi.installModel(
      modelType: switch (model.family) {
        ModelFamily.gemma4 => edge.ModelType.gemma4,
        ModelFamily.gemma3 => edge.ModelType.gemmaIt,
        ModelFamily.qwen3 => edge.ModelType.qwen3,
        ModelFamily.qwen35 => edge.ModelType.qwen35,
        _ => edge.ModelType.general,
      },
      fileType: switch (model.format) {
        ModelFormat.liteRtLm => edge.ModelFileType.litertlm,
        ModelFormat.onnx => edge.ModelFileType.onnx,
        ModelFormat.gguf => edge.ModelFileType.gguf,
        ModelFormat.pte => throw UnsupportedError(model.format.name),
      },
    ).fromFile(modelPath).install();

    return edge.FlutterEdgeAi.getActiveModel(
      maxTokens: profile.window,
      maxNumImages: vision ? 4 : null,
      supportImage: vision,
      supportAudio: audio,
      enableSpeculativeDecoding: model.mtpRequest(profile.isSpeculativeActive),
      preferredBackend: _preferredBackend(profile.backend),
    );
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    await _chat?.session.stopGeneration();
  }

  Future<void> _closeChat() async {
    final chat = _chat;
    _chat = null;
    _sessionKey = null;
    _warmHistory = const [];
    await chat?.close();
  }

  @override
  Future<void> preload(ChatModel model, Profile profile) async {
    _stopped = false;
    if (!files.ready(model)) {
      throw const AppProblem(Problem.installModelFirst);
    }
    final loraId = profile.loraId;
    final loraPath = loraId == null
        ? null
        : files.adapterFile(model, loraId)?.path;
    if (loraId != null && loraPath == null) {
      throw const AppProblem(Problem.loraUnavailable);
    }
    _resident.value = ResidentModelInfo(
      modelId: model.id,
      modelLabel: model.label,
      engine: model.engine,
      backend: model.format == ModelFormat.onnx ? 'ort' : profile.backend,
      status: ResidentModelStatus.loading,
      loadedAt: DateTime.now(),
      activeLoras: loraId == null ? const [] : [loraId],
      speculativeMode: model.supportsMtp
          ? profile.effectiveSpeculativeMode
          : null,
      contextWindow: profile.window,
    );
    try {
      final chat = await _openOrReuseChat(
        model,
        profile,
        model.embeddedVision,
        model.embeddedAudio,
        loraPath,
        null,
      );
      if (chat == null || _stopped) {
        if (_stopped) await release();
        return;
      }
      _resident.value =
          (_resident.value ??
                  ResidentModelInfo(
                    modelId: model.id,
                    modelLabel: model.label,
                    engine: model.engine,
                    backend:
                        backend ??
                        (model.format == ModelFormat.onnx
                            ? 'ort'
                            : profile.backend),
                    status: ResidentModelStatus.loaded,
                    loadedAt: DateTime.now(),
                    contextWindow: profile.window,
                  ))
              .copyWith(
                backend:
                    backend ??
                    (model.format == ModelFormat.onnx
                        ? 'ort'
                        : profile.backend),
                status: ResidentModelStatus.loaded,
                activeLoras: loraId == null ? const [] : [loraId],
                speculativeMode: model.supportsMtp
                    ? profile.effectiveSpeculativeMode
                    : null,
                contextWindow: profile.window,
              );
    } catch (_) {
      await release();
      rethrow;
    }
  }

  @override
  Future<void> unload() => release();

  @override
  Future<void> release() async {
    try {
      await _closeChat();
    } finally {
      final model = _model;
      _model = null;
      _key = null;
      _resident.value = null;
      try {
        await model?.close();
      } finally {
        final ephemeral = _ephemeral;
        _ephemeral = null;
        if (ephemeral != null) {
          await _vault.closeEphemeral(ephemeral.handleId);
        }
      }
    }
  }

  Future<edge.Message> _user(
    String text,
    String? imagePath,
    String? audioPath,
  ) async {
    final imageBytes = imagePath == null
        ? null
        : await File(imagePath).readAsBytes();
    final audioBytes = audioPath == null
        ? null
        : await File(audioPath).readAsBytes();
    if (imageBytes == null && audioBytes == null) {
      return edge.Message.text(text: text, isUser: true);
    }
    return edge.Message(
      text: text,
      isUser: true,
      imageBytes: imageBytes,
      images: imageBytes == null ? const [] : [imageBytes],
      audioBytes: audioBytes,
    );
  }

  bool _sameHistory(List<Exchange> a, List<Exchange> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<edge.InferenceChat?> _openOrReuseChat(
    ChatModel model,
    Profile profile,
    bool vision,
    bool audio,
    String? loraPath,
    List<Exchange>? expectedWarmHistory, {
    bool keepForTokenCount = false,
  }) async {
    final key = (
      model: model.id,
      window: profile.window,
      backend: profile.backend,
      vision: vision,
      audio: audio,
      mtp: model.mtpRequest(profile.isSpeculativeActive),
    );
    final sessionKey = (
      prompt: profile.prompt,
      temperature: profile.temperature,
      topP: profile.topP,
      topK: profile.topK,
      seed: profile.seed,
      output: profile.output,
      loraPath: loraPath,
      vision: vision,
      audio: audio,
    );
    if (_key != key) {
      await release();
      if (_stopped) return null;
      _resident.value = ResidentModelInfo(
        modelId: model.id,
        modelLabel: model.label,
        engine: model.engine,
        backend: model.format == ModelFormat.onnx ? 'ort' : profile.backend,
        status: ResidentModelStatus.loading,
        loadedAt: DateTime.now(),
        activeLoras: profile.loraId == null ? const [] : [profile.loraId!],
        speculativeMode: model.supportsMtp
            ? profile.effectiveSpeculativeMode
            : null,
        contextWindow: profile.window,
      );
      _model = await _loadModel(model, profile, vision, audio);
      _key = key;
      _resident.value = _resident.value?.copyWith(
        backend:
            backend ??
            (model.format == ModelFormat.onnx ? 'ort' : profile.backend),
        status: ResidentModelStatus.loaded,
      );
    }
    if (_stopped) return null;
    if (_chat != null &&
        _sessionKey == sessionKey &&
        (keepForTokenCount ||
            (expectedWarmHistory != null &&
                _sameHistory(_warmHistory, expectedWarmHistory)))) {
      return _chat;
    }
    await _closeChat();
    if (_stopped) return null;
    _chat = await _model!.openChat(
      systemInstruction: profile.prompt,
      temperature: profile.temperature,
      topP: profile.topP,
      topK: profile.topK,
      randomSeed: profile.seed,
      maxOutputTokens: profile.output,
      loraPath: loraPath,
      supportImage: vision,
      supportAudio: audio,
    );
    _sessionKey = sessionKey;
    _warmHistory = const [];
    return _chat;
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
    _stopped = false;
    lastMetrics = null;
    if (!files.ready(model)) {
      throw const AppProblem(Problem.installModelFirst);
    }
    if (image != null && !files.vision(model)) {
      throw const AppProblem(Problem.projectorRequired);
    }
    if (audio != null && !files.audio(model)) {
      throw const AppProblem(Problem.audioUnavailable);
    }
    final loraId = profile.loraId;
    final loraPath = loraId == null
        ? null
        : files.adapterFile(model, loraId)?.path;
    if (loraId != null && loraPath == null) {
      throw const AppProblem(Problem.loraUnavailable);
    }
    final startWithVision =
        model.embeddedVision ||
        image != null ||
        (_key?.model == model.id &&
            _key?.window == profile.window &&
            _key?.backend == profile.backend &&
            _key?.vision == true &&
            files.vision(model) &&
            history.any((turn) => turn.image != null));
    final startWithAudio =
        model.embeddedAudio ||
        audio != null ||
        (_key?.model == model.id &&
            _key?.audio == true &&
            files.audio(model) &&
            history.any((turn) => turn.audio != null));
    final coldLoad =
        _model == null ||
        _key?.model != model.id ||
        _key?.window != profile.window ||
        _key?.backend != profile.backend ||
        _key?.vision != startWithVision ||
        _key?.audio != startWithAudio ||
        _key?.mtp != model.mtpRequest(profile.isSpeculativeActive);
    if (coldLoad) {
      _resident.value = ResidentModelInfo(
        modelId: model.id,
        modelLabel: model.label,
        engine: model.engine,
        backend: model.format == ModelFormat.onnx ? 'ort' : profile.backend,
        status: ResidentModelStatus.loading,
        loadedAt: DateTime.now(),
        activeLoras: loraId == null ? const [] : [loraId],
        speculativeMode: model.supportsMtp
            ? profile.effectiveSpeculativeMode
            : null,
        contextWindow: profile.window,
      );
    }
    var generationStarted = false;
    try {
      var chat = await _openOrReuseChat(
        model,
        profile,
        startWithVision,
        startWithAudio,
        loraPath,
        history,
        keepForTokenCount: true,
      );
      if (chat == null || _stopped) return;
      _resident.value =
          (_resident.value ??
                  ResidentModelInfo(
                    modelId: model.id,
                    modelLabel: model.label,
                    engine: model.engine,
                    backend:
                        backend ??
                        (model.format == ModelFormat.onnx
                            ? 'ort'
                            : profile.backend),
                    status: ResidentModelStatus.generating,
                    loadedAt: DateTime.now(),
                    contextWindow: profile.window,
                  ))
              .copyWith(
                backend:
                    backend ??
                    (model.format == ModelFormat.onnx
                        ? 'ort'
                        : profile.backend),
                status: ResidentModelStatus.generating,
                activeLoras: loraId == null ? const [] : [loraId],
                speculativeMode: model.supportsMtp
                    ? profile.effectiveSpeculativeMode
                    : null,
                contextWindow: profile.window,
              );
      var remaining =
          profile.window -
          profile.output -
          128 -
          await chat.session.sizeInTokens('${profile.prompt} $text') -
          (image == null ? 0 : 256) -
          (audio == null ? 0 : 256);
      if (remaining < 0) {
        throw const AppProblem(Problem.promptTooLong);
      }
      final retained = <Exchange>[];
      for (final turn in history.reversed) {
        remaining -=
            await chat.session.sizeInTokens('${turn.question} ${turn.answer}') +
            16 +
            (turn.image == null ? 0 : 256) +
            (turn.audio == null ? 0 : 256);
        if (remaining < 0) break;
        retained.add(turn);
      }
      final orderedRetained = retained.reversed.toList();
      final needsVision =
          model.embeddedVision ||
          image != null ||
          orderedRetained.any((turn) => turn.image != null);
      final needsAudio =
          model.embeddedAudio ||
          audio != null ||
          orderedRetained.any((turn) => turn.audio != null);
      if (needsVision && !files.vision(model)) {
        throw const AppProblem(Problem.projectorRequired);
      }
      if (needsAudio && !files.audio(model)) {
        throw const AppProblem(Problem.audioUnavailable);
      }
      if (_stopped) return;
      final capabilitiesMatch =
          needsVision == startWithVision && needsAudio == startWithAudio;
      final warmHit =
          capabilitiesMatch && _sameHistory(_warmHistory, orderedRetained);
      if (!warmHit) {
        // Avoid double openChat when we already have a fresh empty session with matching capabilities.
        if (!capabilitiesMatch || _warmHistory.isNotEmpty) {
          chat = await _openOrReuseChat(
            model,
            profile,
            needsVision,
            needsAudio,
            loraPath,
            null,
          );
          if (chat == null || _stopped) return;
        }
        final replay = <edge.Message>[];
        for (final t in orderedRetained) {
          replay.add(await _user(t.question, t.image, t.audio));
          replay.add(edge.Message.text(text: t.answer));
        }
        if (replay.isNotEmpty) await chat.clearHistory(replayHistory: replay);
      }
      if (_stopped) return;
      generationStarted = true;
      await chat.addQueryChunk(await _user(text, image, audio));
      if (_stopped) return;
      final answerBuffer = StringBuffer();
      await for (final part in chat.generateChatResponseAsync()) {
        if (_stopped) break;
        if (part is edge.TextResponse) {
          answerBuffer.write(part.token);
          yield part.token;
        }
      }
      if (_stopped) {
        // Invalidate warm session after stop so partial state cannot leak.
        await _closeChat();
      } else {
        _warmHistory = [
          ...orderedRetained,
          (
            question: text,
            image: image,
            audio: audio,
            answer: answerBuffer.toString(),
          ),
        ];
        int? inputTokens;
        int? outputTokens;
        double? prefillMs;
        double? engineTtftMs;
        double? tokensPerSecond;
        try {
          final session = chat.session;
          if (session is FfiInferenceModelSession) {
            final bench = conversationHandle(
              session.conversation,
            ).getNativeBenchmark();
            final lastPrefill = bench?.prefill.lastOrNull;
            final lastDecode = bench?.decode.lastOrNull;
            if (lastPrefill != null) {
              if (lastPrefill.tokens > 0) inputTokens = lastPrefill.tokens;
              if (lastPrefill.tokensPerSecond > 0) {
                prefillMs =
                    lastPrefill.tokens * 1000 / lastPrefill.tokensPerSecond;
              }
            }
            if (lastDecode != null) {
              if (lastDecode.tokens > 0) outputTokens = lastDecode.tokens;
              if (lastDecode.tokensPerSecond > 0) {
                tokensPerSecond = lastDecode.tokensPerSecond;
              }
            }
            if (bench != null &&
                bench.prefill.length == 1 &&
                bench.timeToFirstTokenSeconds > 0) {
              engineTtftMs = bench.timeToFirstTokenSeconds * 1000;
            }
          } else {
            final metrics = session.getSessionMetrics();
            if (metrics.inputTokens > 0) inputTokens = metrics.inputTokens;
            if (metrics.outputTokens > 0) outputTokens = metrics.outputTokens;
            engineTtftMs = metrics.timeToFirstTokenMs;
            tokensPerSecond = metrics.tokensPerSecond;
          }
        } catch (error, stack) {
          appLog('edge_ai', 'Engine metrics unavailable', error: error, stackTrace: stack);
        }
        lastMetrics = RuntimeMetrics(
          backend: backend ?? (model.format == ModelFormat.onnx ? 'ort' : null),
          inputTokens: inputTokens,
          outputTokens: outputTokens,
          prefillMs: prefillMs,
          engineTtftMs: engineTtftMs,
          tokensPerSecond: tokensPerSecond,
          speculativeMode: model.supportsMtp
              ? profile.effectiveSpeculativeMode
              : null,
          loraId: loraId,
        );
      }
    } catch (error) {
      if (generationStarted || error is! AppProblem) {
        await release();
      }
      rethrow;
    } finally {
      if (_model != null && _resident.value?.status == ResidentModelStatus.generating) {
        _resident.value = _resident.value?.copyWith(
          status: ResidentModelStatus.loaded,
        );
      }
    }
  }
}
