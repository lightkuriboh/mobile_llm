import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;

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
        resident.residentModel.addListener(() {
          if (_active == runtime) {
            _resident.value = resident.residentModel.value;
          }
        });
      }
    }
  }

  final Map<InferenceEngine, ChatRuntime> engines;
  final ProprietaryVaultService? vault;
  final ValueNotifier<ResidentModelInfo?> _resident = ValueNotifier(null);
  @override
  ValueListenable<ResidentModelInfo?> get residentModel => _resident;

  ChatRuntime? _active;
  bool _stopped = false;
  RuntimeMetrics? _enrichedMetrics;

  @override
  RuntimeMetrics? get lastMetrics {
    if (_enrichedMetrics != null) return _enrichedMetrics;
    final runtime = _active;
    return runtime is MeasuredRuntime
        ? (runtime as MeasuredRuntime).lastMetrics
        : null;
  }

  @override
  Future<void> preload(ChatModel model, Profile profile) async {
    _stopped = false;
    final runtime = engines[model.engine]!;
    if (runtime != _active) {
      await release();
      if (_stopped) return;
      _active = runtime;
    }
    if (runtime case final ResidentModelRuntime resident) {
      await resident.preload(model, profile);
      _resident.value = resident.residentModel.value;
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
    _stopped = false;
    _enrichedMetrics = null;
    final runtime = engines[model.engine]!;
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
        _enrichedMetrics = base.copyWith(
          peakRssMb: mem.peakRssMb > 0 ? mem.peakRssMb : null,
          thermalStatus: mem.thermalStatus,
          batteryTempC: mem.batteryTempC,
        );
      }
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
    _resident.value = null;
    await runtime?.release();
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
