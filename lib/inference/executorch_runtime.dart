import 'package:executorch_flutter/executorch_flutter.dart';

import '../application/app_problem.dart';
import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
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

class ExecuTorchRuntime implements ChatRuntime, MeasuredRuntime {
  ExecuTorchRuntime(this.files, {ExecuTorchLoader load = _load})
    : _loadModel = load;

  final ArtifactStore files;
  final ExecuTorchLoader _loadModel;
  ExecuTorchSession? _model;
  String? _modelId;
  bool _stopped = false;
  @override
  RuntimeMetrics? lastMetrics;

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
    if (image != null) throw const AppProblem(Problem.projectorRequired);
    if (_modelId != model.id) {
      await release();
      if (_stopped) return;
      _model = await _loadModel(
        files.file(model.weights).path,
        files.file(model.tokenizer!).path,
      );
      _modelId = model.id;
    }
    if (_stopped) return;
    final runner = _model!;
    runner.reset();
    if (_stopped) return;
    lastMetrics = const RuntimeMetrics(backend: 'xnnpack');
    await for (final piece in runner.generate(
      qwen3Prompt(profile.prompt, history, text),
      config: GenConfig(
        temperature: profile.temperature.clamp(0, 1).toDouble(),
        seqLen: profile.window,
        maxNewTokens: profile.output,
      ),
    )) {
      if (_stopped) break;
      final visible = piece
          .replaceAll('<|im_end|>', '')
          .replaceAll('<|endoftext|>', '');
      if (visible.isNotEmpty) yield visible;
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
    await runner?.dispose();
  }
}

String qwen3Prompt(String instruction, List<Exchange> history, String text) {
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
    '<|im_start|>assistant\n<think>\n\n</think>\n\n',
  ].join();
}
