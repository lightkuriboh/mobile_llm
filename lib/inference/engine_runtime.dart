import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, VoidCallback;

import '../application/app_problem.dart';
import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../security/proprietary_vault.dart';
import 'executorch_runtime.dart';
import 'llama_cpp_runtime.dart';
import 'metrics.dart';
import 'runtime.dart';

/// Routes each model to the runtime that can read its artifacts, tracks which
/// model is currently resident in RAM for zero-reload new chats & LoRA swaps,
/// and enriches completed measurements with live process peak RSS memory.
class EngineRuntime
    implements ChatRuntime, MeasuredRuntime, ResidentModelRuntime {
  EngineRuntime(this.engines, {this.vault}) {
    final seen = <ResidentModelRuntime>{};
    for (final runtime in engines.values) {
      if (runtime case final ResidentModelRuntime resident
          when seen.add(resident)) {
        void listener() {
          if (_active == runtime) {
            _resident.value = resident.residentModel.value;
          }
        }
        resident.residentModel.addListener(listener);
        _childListeners.add((resident.residentModel, listener));
      }
    }
  }

  final Map<InferenceEngine, ChatRuntime> engines;
  final ProprietaryVaultService? vault;
  final ValueNotifier<ResidentModelInfo?> _resident = ValueNotifier(null);
  final List<(ValueListenable<ResidentModelInfo?>, VoidCallback)>
  _childListeners = [];
  @override
  ValueListenable<ResidentModelInfo?> get residentModel => _resident;

  ChatRuntime? _active;
  bool _stopped = false;
  bool _busy = false;
  RuntimeMetrics? _enrichedMetrics;

  ChatRuntime _requireEngine(InferenceEngine engine) {
    final runtime = engines[engine];
    if (runtime == null) {
      throw AppProblem(
        Problem.installModelFirst,
        'Inference engine ${engine.label} is unavailable',
      );
    }
    return runtime;
  }

  @override
  RuntimeMetrics? get lastMetrics {
    if (_enrichedMetrics != null) return _enrichedMetrics;
    final runtime = _active;
    return runtime is MeasuredRuntime
        ? (runtime as MeasuredRuntime).lastMetrics
        : null;
  }

  double? get lastLoadMs =>
      _active is LlamaCppRuntime ? (_active as LlamaCppRuntime).lastLoadMs : null;
  double? get lastDecryptMs => _active is LlamaCppRuntime
      ? (_active as LlamaCppRuntime).lastDecryptMs
      : null;
  double? get lastLoraSwapMs => _active is LlamaCppRuntime
      ? (_active as LlamaCppRuntime).lastLoraSwapMs
      : null;

  @override
  Future<void> preload(ChatModel model, Profile profile) async {
    if (_busy) return;
    _busy = true;
    _stopped = false;
    try {
      final runtime = _requireEngine(model.engine);
      if (runtime != _active) {
        await release();
        if (_stopped) return;
        _active = runtime;
      }
      if (runtime case final ResidentModelRuntime resident) {
        await resident.preload(model, profile);
        _resident.value = resident.residentModel.value;
      }
    } finally {
      _busy = false;
    }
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
    _busy = true;
    _stopped = false;
    _enrichedMetrics = null;
    try {
      final runtime = _requireEngine(model.engine);
      if (runtime != _active) {
        await release();
        if (_stopped) return;
        _active = runtime;
      }
      yield* runtime.answer(
        model,
        profile,
        history,
        text,
        image,
        audio: audio,
      );
      if (!_stopped && runtime is MeasuredRuntime) {
        final base = (runtime as MeasuredRuntime).lastMetrics;
        final mem = await vault?.memoryStats();
        if (base != null && mem != null) {
          // Prefer current RSS over process-lifetime VmHWM so previous heavier
          // models do not bias subsequent smaller-model runs.
          final rss = mem.rssMb > 0 ? mem.rssMb : (mem.peakRssMb > 0 ? mem.peakRssMb : null);
          _enrichedMetrics = base.copyWith(
            peakRssMb: rss,
            thermalStatus: mem.thermalStatus,
            batteryTempC: mem.batteryTempC,
          );
        }
      }
    } finally {
      _busy = false;
    }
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
    _enrichedMetrics = null;
    try {
      await runtime?.release();
    } finally {
      _resident.value = null;
    }
  }

  void dispose() {
    for (final (listenable, listener) in _childListeners) {
      listenable.removeListener(listener);
    }
    _childListeners.clear();
    _resident.dispose();
  }
}

EngineRuntime createNativeRuntime(ArtifactStore files) {
  final edgeAi = LocalRuntime(files);
  return EngineRuntime({
    InferenceEngine.llamaCpp: LlamaCppRuntime(files),
    InferenceEngine.liteRtLm: edgeAi,
    InferenceEngine.onnx: edgeAi,
    InferenceEngine.execuTorch: ExecuTorchRuntime(files),
  }, vault: files.vault);
}
