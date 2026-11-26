import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import 'executorch_runtime.dart';
import 'metrics.dart';
import 'runtime.dart';

/// Routes each model to the runtime that can read its artifacts.
class EngineRuntime implements ChatRuntime, MeasuredRuntime {
  EngineRuntime(this.engines);
  final Map<InferenceEngine, ChatRuntime> engines;
  ChatRuntime? _active;
  bool _stopped = false;

  @override
  RuntimeMetrics? get lastMetrics {
    final runtime = _active;
    return runtime is MeasuredRuntime
        ? (runtime as MeasuredRuntime).lastMetrics
        : null;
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
    final runtime = engines[model.engine]!;
    if (runtime != _active) {
      await release();
      if (_stopped) return;
      _active = runtime;
    }
    yield* runtime.answer(model, profile, history, text, image);
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    await _active?.stop();
  }

  @override
  Future<void> release() async {
    final runtime = _active;
    _active = null;
    await runtime?.release();
  }
}

EngineRuntime createNativeRuntime(ArtifactStore files) {
  final local = LocalRuntime(files);
  return EngineRuntime({
    InferenceEngine.llamaCpp: local,
    InferenceEngine.liteRtLm: local,
    InferenceEngine.execuTorch: ExecuTorchRuntime(files),
  });
}
