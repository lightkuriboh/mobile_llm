import 'package:executorch_flutter/executorch_flutter.dart';
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;

import '../application/app_problem.dart';
import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../security/proprietary_vault.dart';
import 'metrics.dart';
import 'runtime.dart';

typedef ExecuTorchSession = ({
  void Function() reset,
  Stream<String> Function(String, {GenConfig config}) generate,
  void Function() stop,
  Future<void> Function() dispose,
});
typedef ExecuTorchLoader = Future<ExecuTorchSession> Function(String, String);

Future<ExecuTorchSession> _load(String weights, String tokenizer) async {
  final runner = await ExecuTorchLLM.load(
    modelPath: weights,
    tokenizerPath: tokenizer,
  );
  return (
    reset: runner.reset,
    generate: runner.generate,
    stop: runner.stop,
    dispose: runner.dispose,
  );
}

class ExecuTorchRuntime
    implements ChatRuntime, MeasuredRuntime, ResidentModelRuntime {
  ExecuTorchRuntime(
    this.files, {
    ExecuTorchLoader load = _load,
    ProprietaryVaultService? vault,
  }) : _loadModel = load,
       _vault = vault ?? files.vault;

  final ArtifactStore files;
  final ExecuTorchLoader _loadModel;
  final ProprietaryVaultService _vault;
  final ValueNotifier<ResidentModelInfo?> _resident = ValueNotifier(null);
  @override
  ValueListenable<ResidentModelInfo?> get residentModel => _resident;
  ExecuTorchSession? _model;
  EphemeralModelHandle? _ephemeral;
  String? _modelId;
  bool _stopped = false;
  @override
  RuntimeMetrics? lastMetrics;

  Future<ExecuTorchSession?> _ensureLoaded(
    ChatModel model,
    Profile profile,
  ) async {
    if (_modelId == model.id && _model != null) return _model;
    await release();
    if (_stopped) return null;
    _resident.value = ResidentModelInfo(
      modelId: model.id,
      modelLabel: model.label,
      engine: model.engine,
      backend: 'xnnpack',
      status: ResidentModelStatus.loading,
      loadedAt: DateTime.now(),
      contextWindow: profile.window,
    );
    try {
      String weightsPath;
      if (model.isProprietary) {
        final handle = await _vault.openEphemeral(
          model.id,
          policyOverride: model.proprietaryPolicy,
        );
        _ephemeral = handle;
        weightsPath = handle.procPath;
      } else {
        weightsPath = files.file(model.weights).path;
      }
      final tokenizer = model.tokenizer;
      if (tokenizer == null) {
        throw const AppProblem(
          Problem.installModelFirst,
          'ExecuTorch model requires a tokenizer file',
        );
      }
      _model = await _loadModel(
        weightsPath,
        files.file(tokenizer).path,
      );
      _modelId = model.id;
      _resident.value = _resident.value?.copyWith(
        status: ResidentModelStatus.loaded,
      );
      return _model;
    } catch (_) {
      await release();
      rethrow;
    }
  }

  @override
  Future<void> preload(ChatModel model, Profile profile) async {
    _stopped = false;
    if (!files.ready(model)) {
      throw const AppProblem(Problem.installModelFirst);
    }
    await _ensureLoaded(model, profile);
  }

  @override
  Future<void> unload() => release();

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
    if (image != null) throw const AppProblem(Problem.projectorRequired);
    if (audio != null) throw const AppProblem(Problem.audioUnavailable);
    final runner = await _ensureLoaded(model, profile);
    if (runner == null || _stopped) return;
    _resident.value = _resident.value?.copyWith(
      status: ResidentModelStatus.generating,
      contextWindow: profile.window,
    );
    var generationStarted = false;
    try {
      runner.reset();
      if (_stopped) return;
      final charBudget = (profile.window - profile.output - 128) * 3;
      var usedChars = profile.prompt.length + text.length;
      final retained = <Exchange>[];
      for (final turn in history.reversed) {
        final cost = turn.question.length + turn.answer.length + 48;
        if (charBudget > 0 && usedChars + cost > charBudget) break;
        usedChars += cost;
        retained.add(turn);
      }
      final prompt = formatExecuTorchPrompt(
        model.family,
        profile.prompt,
        retained.reversed.toList(),
        text,
        enableThinking: profile.enableThinking,
      );
      final watch = Stopwatch()..start();
      double? firstTokenMs;
      double? lastTokenMs;
      var pieces = 0;
      generationStarted = true;
      await for (final piece in runner.generate(
        prompt,
        config: GenConfig(
          temperature: profile.temperature.clamp(0, 1).toDouble(),
          seqLen: profile.window,
          maxNewTokens: profile.output,
        ),
      )) {
        if (_stopped) break;
        final visible = piece
            .replaceAll('<|im_end|>', '')
            .replaceAll('<|endoftext|>', '')
            .replaceAll('<|eot_id|>', '')
            .replaceAll('<end_of_turn>', '');
        if (visible.isNotEmpty) {
          final nowMs = watch.elapsedMicroseconds / 1000;
          firstTokenMs ??= nowMs;
          lastTokenMs = nowMs;
          pieces++;
          yield visible;
        }
      }
      watch.stop();
      if (!_stopped) {
        final decodeMs =
            firstTokenMs != null &&
                lastTokenMs != null &&
                lastTokenMs > firstTokenMs
            ? lastTokenMs - firstTokenMs
            : null;
        final tps = pieces > 1 && decodeMs != null && decodeMs > 0
            ? (pieces - 1) * 1000 / decodeMs
            : null;
        lastMetrics = RuntimeMetrics(
          backend: 'xnnpack',
          outputTokens: pieces > 0 ? pieces : null,
          engineTtftMs: firstTokenMs,
          tokensPerSecond: tps,
        );
      }
    } catch (error) {
      if (generationStarted || error is! AppProblem) {
        await release();
      }
      rethrow;
    } finally {
      if (_model != null &&
          _resident.value?.status == ResidentModelStatus.generating) {
        _resident.value = _resident.value?.copyWith(
          status: ResidentModelStatus.loaded,
        );
      }
    }
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _model?.stop();
  }

  @override
  Future<void> release() async {
    final runner = _model;
    _model = null;
    _modelId = null;
    _resident.value = null;
    try {
      await runner?.dispose();
    } finally {
      final ephemeral = _ephemeral;
      _ephemeral = null;
      if (ephemeral != null) {
        await _vault.closeEphemeral(ephemeral.handleId);
      }
    }
  }
}

String formatExecuTorchPrompt(
  ModelFamily family,
  String instruction,
  List<Exchange> history,
  String text, {
  bool enableThinking = false,
}) => switch (family) {
  ModelFamily.llama3 => llama3Prompt(instruction, history, text),
  ModelFamily.gemma3 || ModelFamily.gemma4 =>
    gemmaPrompt(instruction, history, text),
  _ => qwen3Prompt(
    instruction,
    history,
    text,
    enableThinking: enableThinking,
  ),
};

String qwen3Prompt(
  String instruction,
  List<Exchange> history,
  String text, {
  bool enableThinking = false,
}) {
  String message(String role, String value) =>
      '<|im_start|>$role\n'
      '${value.replaceAll('<|im_start|>', '').replaceAll('<|im_end|>', '')}'
      '<|im_end|>\n';
  return [
    if (instruction.isNotEmpty) message('system', instruction),
    for (final turn in history) ...[
      message('user', turn.question),
      message('assistant', turn.answer),
    ],
    message('user', text),
    enableThinking
        ? '<|im_start|>assistant\n'
        : '<|im_start|>assistant\n<think>\n\n</think>\n\n',
  ].join();
}

String llama3Prompt(String instruction, List<Exchange> history, String text) {
  String block(String role, String value) {
    final cleaned = value
        .replaceAll('<|begin_of_text|>', '')
        .replaceAll('<|start_header_id|>', '')
        .replaceAll('<|end_header_id|>', '')
        .replaceAll('<|eot_id|>', '');
    return '<|start_header_id|>$role<|end_header_id|>\n\n$cleaned<|eot_id|>';
  }
  return [
    '<|begin_of_text|>',
    if (instruction.isNotEmpty) block('system', instruction),
    for (final turn in history) ...[
      block('user', turn.question),
      block('assistant', turn.answer),
    ],
    block('user', text),
    '<|start_header_id|>assistant<|end_header_id|>\n\n',
  ].join();
}

String gemmaPrompt(String instruction, List<Exchange> history, String text) {
  String turnBlock(String role, String value) {
    final cleaned = value
        .replaceAll('<start_of_turn>', '')
        .replaceAll('<end_of_turn>', '');
    return '<start_of_turn>$role\n$cleaned<end_of_turn>\n';
  }
  final firstPrefix = instruction.isNotEmpty ? '$instruction\n\n' : '';
  return [
    if (history.isEmpty)
      turnBlock('user', '$firstPrefix$text')
    else ...[
      for (var i = 0; i < history.length; i++) ...[
        turnBlock(
          'user',
          i == 0 ? '$firstPrefix${history[i].question}' : history[i].question,
        ),
        turnBlock('model', history[i].answer),
      ],
      turnBlock('user', text),
    ],
    '<start_of_turn>model\n',
  ].join();
}
