import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:llamadart/llamadart.dart' as llama;

import '../application/app_log.dart';
import '../application/app_problem.dart';
import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../security/proprietary_vault.dart';
import 'metrics.dart';
import 'runtime.dart';

/// Injectable engine wrapper around `llamadart 0.23.1` [llama.LlamaEngine] so
/// host unit tests exercise every branch without loading native binaries.
abstract interface class LlamaSessionDriver {
  Future<void> setModel(llama.LlamaModel model, llama.LlamaCppModelParams params);
  Future<void> setModelFromFileDescriptor(
    int fd, {
    int? size,
    required llama.LlamaCppModelParams params,
  });
  Future<void> loadMultimodalProjector(String path);
  Future<void> unloadMultimodalProjector();
  Future<void> setLora(String path, {double scale = 1.0});
  Future<void> clearLoras();
  Future<int> countTokens(String text);
  Stream<llama.LlamaCompletionChunk> create(
    List<llama.LlamaChatMessage> messages, {
    required llama.GenerationParams params,
    bool enableThinking = false,
    Map<String, dynamic>? responseFormat,
  });
  Future<String> getBackendName();
  Future<llama.BackendPerfContextData?> getPerformanceContext();
  void cancelGeneration();
  Future<void> dispose();
}

class _NativeLlamaDriver implements LlamaSessionDriver {
  _NativeLlamaDriver() : _engine = llama.LlamaEngine(llama.LlamaBackend());
  final llama.LlamaEngine _engine;

  @override
  Future<void> setModel(
    llama.LlamaModel model,
    llama.LlamaCppModelParams params,
  ) => _engine.setModel(model, params: params);

  @override
  Future<void> setModelFromFileDescriptor(
    int fd, {
    int? size,
    required llama.LlamaCppModelParams params,
  }) => _engine.setModelFromFileDescriptor(fd, size: size, params: params);

  @override
  Future<void> loadMultimodalProjector(String path) =>
      _engine.loadMultimodalProjectorSource(llama.ModelSource.path(path));

  @override
  Future<void> unloadMultimodalProjector() =>
      _engine.unloadMultimodalProjector();

  @override
  Future<void> setLora(String path, {double scale = 1.0}) =>
      _engine.setLoraSource(llama.ModelSource.path(path), scale: scale);

  @override
  Future<void> clearLoras() => _engine.clearLoras();

  @override
  Future<int> countTokens(String text) async =>
      (await _engine.tokenize(text, addSpecial: false)).length;

  @override
  Stream<llama.LlamaCompletionChunk> create(
    List<llama.LlamaChatMessage> messages, {
    required llama.GenerationParams params,
    bool enableThinking = false,
    Map<String, dynamic>? responseFormat,
  }) => _engine.create(
    messages,
    params: params,
    enableThinking: enableThinking,
    responseFormat: responseFormat,
  );

  @override
  Future<String> getBackendName() => _engine.getBackendName();

  @override
  Future<llama.BackendPerfContextData?> getPerformanceContext() =>
      _engine.getPerformanceContext();

  @override
  void cancelGeneration() => _engine.cancelGeneration();

  @override
  Future<void> dispose() => _engine.dispose();
}

typedef LlamaDriverFactory = LlamaSessionDriver Function();

/// High-performance direct `llamadart 0.23.1` runtime with:
/// - Persistent CPU threadpool (14x speedup vs llamadart 0.20.x)
/// - Warm KV-cache prompt prefix reuse across turns (`cachedPromptTokens`)
/// - Token-by-token streaming (`streamBatchTokenThreshold: 1`) for minimal TTFT
/// - Speculative decoding: MTP (`draft-mtp`), Draft model (`draft-simple`), and
///   zero-drafter N-gram (`ngram-simple`), with draft acceptance telemetry
/// - Instant LoRA hot-swapping with adjustable scale (`0.0..2.0`)
/// - Multimodal Vision (`LlamaImageContent`) + Direct Audio (`LlamaAudioContent`)
/// - Zero-plaintext-on-disk proprietary model loading via `setModelFromFileDescriptor`
class LlamaCppRuntime
    implements ChatRuntime, MeasuredRuntime, ResidentModelRuntime {
  LlamaCppRuntime(
    this.files, {
    LlamaDriverFactory? createDriver,
    ProprietaryVaultService? vault,
  }) : _createDriver = createDriver ?? _NativeLlamaDriver.new,
       _vault = vault ?? files.vault;

  final ArtifactStore files;
  final LlamaDriverFactory _createDriver;
  final ProprietaryVaultService _vault;
  final ValueNotifier<ResidentModelInfo?> _resident = ValueNotifier(null);
  @override
  ValueListenable<ResidentModelInfo?> get residentModel => _resident;

  LlamaSessionDriver? _driver;
  ({
    String model,
    int window,
    String backend,
    String kvCache,
    bool flashAttention,
    bool loadMtp,
    int threads,
    int batchSize,
  })?
  _loadKey;
  String? _loadedProjector;
  List<(String path, double scale)> _activeLoras = const [];
  final Map<String, int> _tokenCountCache = <String, int>{};
  String? _activeBackendName;
  bool _stopped = false;

  @override
  RuntimeMetrics? lastMetrics;
  double? lastLoadMs;
  double? lastDecryptMs;
  double? lastLoraSwapMs;

  Future<int> _countTokensCached(
    LlamaSessionDriver driver,
    String modelId,
    String text,
  ) async {
    final digest = sha256.convert(utf8.encode(text)).toString();
    final cacheKey = '$modelId|${text.length}|$digest';
    final cached = _tokenCountCache.remove(cacheKey);
    if (cached != null) {
      // Re-insert at tail for true LRU eviction.
      _tokenCountCache[cacheKey] = cached;
      return cached;
    }
    final count = await driver.countTokens(text);
    if (_tokenCountCache.length >= 256) {
      _tokenCountCache.remove(_tokenCountCache.keys.first);
    }
    _tokenCountCache[cacheKey] = count;
    return count;
  }

  llama.KvCacheType _kvType(String raw) => switch (raw) {
    'q8_0' => llama.KvCacheType.q8_0,
    'q4_0' => llama.KvCacheType.q4_0,
    _ => llama.KvCacheType.f16,
  };

  static bool _isGpuBackend(String raw) => const {
    'gpu',
    'vulkan',
    'metal',
    'opencl',
    'cuda',
  }.contains(raw.toLowerCase());

  static llama.GpuBackend _preferredGpuBackend(String raw) {
    final lower = raw.toLowerCase();
    return switch (lower) {
      'metal' => llama.GpuBackend.metal,
      'vulkan' => llama.GpuBackend.vulkan,
      'opencl' => llama.GpuBackend.opencl,
      'cuda' => llama.GpuBackend.cuda,
      'gpu' =>
        (Platform.isIOS || Platform.isMacOS)
            ? llama.GpuBackend.metal
            : llama.GpuBackend.vulkan,
      _ => llama.GpuBackend.cpu,
    };
  }

  llama.LlamaCppModelParams _modelParams(Profile profile, bool loadMtp) {
    final wantGpu = _isGpuBackend(profile.backend);
    final kv = _kvType(profile.kvCacheType);
    final batch = profile.batchSize > 0 ? profile.batchSize : 0;
    final maxCores = Platform.numberOfProcessors;
    final clampedThreads = profile.threads > 0
        ? (profile.threads > maxCores ? maxCores : profile.threads)
        : 0;
    return llama.LlamaCppModelParams(
      contextSize: profile.window,
      device: wantGpu ? llama.ComputeDevice.gpu : llama.ComputeDevice.cpu,
      gpuLayers: wantGpu ? llama.ModelParams.maxGpuLayers : 0,
      preferredBackend: _preferredGpuBackend(profile.backend),
      flashAttention: profile.flashAttention
          ? llama.FlashAttention.enabled
          : llama.FlashAttention.disabled,
      cacheTypeK: kv,
      cacheTypeV: kv,
      kvUnified: true,
      numberOfThreads: clampedThreads,
      numberOfThreadsBatch: clampedThreads,
      batchSize: batch,
      microBatchSize: batch > 0 ? (batch < 256 ? batch : 256) : 0,
      loadMtp: loadMtp,
    );
  }

  Future<LlamaSessionDriver?> _ensureLoaded(
    ChatModel model,
    Profile profile, {
    required bool needsMedia,
    required bool loadMtp,
  }) async {
    final key = (
      model: model.id,
      window: profile.window,
      backend: profile.backend,
      kvCache: profile.kvCacheType,
      flashAttention: profile.flashAttention,
      loadMtp: loadMtp,
      threads: profile.threads,
      batchSize: profile.batchSize,
    );
    if (_driver == null || _loadKey != key) {
      await release();
      if (_stopped) return null;
      _resident.value = ResidentModelInfo(
        modelId: model.id,
        modelLabel: model.label,
        engine: model.engine,
        backend: profile.backend,
        status: ResidentModelStatus.loading,
        loadedAt: DateTime.now(),
        speculativeMode: profile.effectiveSpeculativeMode,
        kvCacheType: profile.kvCacheType,
        contextWindow: profile.window,
      );
      final driver = _createDriver();
      final params = _modelParams(profile, loadMtp);
      final loadWatch = Stopwatch()..start();
      lastDecryptMs = null;
      try {
        if (model.isProprietary) {
          final handle = await _vault.openEphemeral(
            model.id,
            policyOverride: model.proprietaryPolicy,
          );
          lastDecryptMs = handle.decryptMs;
          try {
            await driver.setModelFromFileDescriptor(
              handle.fd,
              size: handle.size,
              params: params,
            );
          } finally {
            // llama.cpp duplicates the descriptor during mmap/load, so closing
            // our handle immediately leaves zero named files or active FDs.
            await _vault.closeEphemeral(handle.handleId);
          }
        } else {
          await driver.setModel(
            llama.LlamaModel(
              llama.ModelSource.path(
                files.file(model.weights).path,
                format: llama.ModelFormat.gguf,
              ),
            ),
            params,
          );
        }
        loadWatch.stop();
        lastLoadMs = loadWatch.elapsedMicroseconds / 1000.0;
        _driver = driver;
        _loadKey = key;
        _loadedProjector = null;
        _activeLoras = const [];
        _activeBackendName = _normalizeBackend(await driver.getBackendName());
        _resident.value = _resident.value?.copyWith(
          backend: _activeBackendName ?? profile.backend,
          status: ResidentModelStatus.loaded,
        );
      } catch (_) {
        _resident.value = null;
        await driver.dispose();
        rethrow;
      }
    }
    if (_stopped) return null;

    final wantedProjector = needsMedia && model.projector != null
        ? files.file(model.projector!).path
        : null;
    if (wantedProjector != _loadedProjector) {
      if (wantedProjector != null) {
        await _driver!.loadMultimodalProjector(wantedProjector);
      } else if (_loadedProjector != null) {
        await _driver!.unloadMultimodalProjector();
      }
      _loadedProjector = wantedProjector;
    }
    return _driver;
  }

  bool _sameLoras(
    List<(String path, double scale)> a,
    List<(String path, double scale)> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> _syncLoras(
    LlamaSessionDriver driver,
    List<(String path, double scale)> target,
  ) async {
    if (_sameLoras(_activeLoras, target)) {
      lastLoraSwapMs = 0.0;
      return;
    }
    final watch = Stopwatch()..start();
    await driver.clearLoras();
    for (final (path, scale) in target) {
      await driver.setLora(path, scale: scale);
    }
    watch.stop();
    lastLoraSwapMs = watch.elapsedMicroseconds / 1000.0;
    _activeLoras = List.unmodifiable(target);
  }

  llama.SpeculativeDecodingConfig? _speculativeConfig(
    ChatModel model,
    Profile profile,
    String? drafterPath,
  ) {
    final mode = profile.effectiveSpeculativeMode;
    final maxDraft = profile.draftMax.clamp(1, 16);
    return switch (mode) {
      'mtp' => llama.SpeculativeDecodingConfig.mtp(
        draftTokenMax: maxDraft,
        draftModel: drafterPath == null
            ? null
            : llama.ModelSource.path(
                drafterPath,
                format: llama.ModelFormat.gguf,
              ),
      ),
      'draft' =>
        drafterPath == null
            ? throw const AppProblem(Problem.drafterUnavailable)
            : llama.SpeculativeDecodingConfig.draftSimple(
                draftTokenMax: maxDraft,
                draftModel: llama.ModelSource.path(
                  drafterPath,
                  format: llama.ModelFormat.gguf,
                ),
              ),
      'ngram' => llama.SpeculativeDecodingConfig.ngramSimple(
        draftTokenMax: maxDraft,
      ),
      'on' || 'adaptive' =>
        drafterPath != null
            ? llama.SpeculativeDecodingConfig.draftSimple(
                draftTokenMax: maxDraft,
                draftModel: llama.ModelSource.path(
                  drafterPath,
                  format: llama.ModelFormat.gguf,
                ),
              )
            : llama.SpeculativeDecodingConfig.ngramSimple(
                draftTokenMax: maxDraft,
              ),
      _ => null,
    };
  }

  llama.LlamaChatMessage _userMessage(
    String text,
    String? imagePath,
    String? audioPath,
  ) {
    if (imagePath == null && audioPath == null) {
      return llama.LlamaChatMessage.fromText(
        role: llama.LlamaChatRole.user,
        text: text,
      );
    }
    return llama.LlamaChatMessage.withContent(
      role: llama.LlamaChatRole.user,
      content: [
        if (imagePath != null) llama.LlamaImageContent(path: imagePath),
        if (audioPath != null) llama.LlamaAudioContent(path: audioPath),
        if (text.isNotEmpty) llama.LlamaTextContent(text),
      ],
    );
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
    lastLoadMs = 0.0;
    lastDecryptMs = null;
    lastLoraSwapMs = null;
    if (!files.ready(model)) {
      throw const AppProblem(Problem.installModelFirst);
    }
    if (image != null && !files.vision(model)) {
      throw const AppProblem(Problem.projectorRequired);
    }
    if (audio != null && !files.audio(model)) {
      throw const AppProblem(Problem.audioUnavailable);
    }
    final activeLoraMap = profile.activeLoras;
    final resolvedLoras = <(String path, double scale)>[];
    for (final entry in activeLoraMap.entries) {
      final path = files.adapterFile(model, entry.key)?.path;
      if (path == null) {
        throw const AppProblem(Problem.loraUnavailable);
      }
      resolvedLoras.add((path, entry.value));
    }
    final loraSummaryId = activeLoraMap.isEmpty
        ? null
        : (activeLoraMap.length == 1
              ? activeLoraMap.keys.first
              : '${activeLoraMap.keys.first}+${activeLoraMap.length - 1}');
    final draftId = profile.draftModelId;
    final drafterPath = draftId == null
        ? null
        : files.drafterFile(model, draftId)?.path;
    if (draftId != null && drafterPath == null) {
      throw const AppProblem(Problem.drafterUnavailable);
    }
    final specMode = profile.effectiveSpeculativeMode;
    final specConfig = _speculativeConfig(model, profile, drafterPath);
    final loadMtp = specMode == 'mtp' && drafterPath == null;
    final startWithMedia =
        image != null ||
        audio != null ||
        (_loadedProjector != null &&
            history.any((t) => t.image != null || t.audio != null));

    var generationStarted = false;
    try {
      var driver = await _ensureLoaded(
        model,
        profile,
        needsMedia: startWithMedia,
        loadMtp: loadMtp,
      );
      if (driver == null || _stopped) return;

      var remaining =
          profile.window -
          profile.output -
          128 -
          await _countTokensCached(driver, model.id, '${profile.prompt} $text') -
          (image == null ? 0 : 256) -
          (audio == null ? 0 : 256);
      if (remaining < 0) {
        throw const AppProblem(Problem.promptTooLong);
      }
      final retained = <Exchange>[];
      for (final turn in history.reversed) {
        remaining -=
            await _countTokensCached(
              driver,
              model.id,
              '${turn.question} ${turn.answer}',
            ) +
            16 +
            (turn.image == null ? 0 : 256) +
            (turn.audio == null ? 0 : 256);
        if (remaining < 0) break;
        retained.add(turn);
      }

      final needsVision =
          image != null || retained.any((t) => t.image != null);
      final needsAudio =
          audio != null || retained.any((t) => t.audio != null);
      if (needsVision && !files.vision(model)) {
        throw const AppProblem(Problem.projectorRequired);
      }
      if (needsAudio && !files.audio(model)) {
        throw const AppProblem(Problem.audioUnavailable);
      }
      final needsMedia = needsVision || needsAudio;
      if (needsMedia != startWithMedia) {
        driver = await _ensureLoaded(
          model,
          profile,
          needsMedia: needsMedia,
          loadMtp: loadMtp,
        );
        if (driver == null || _stopped) return;
      }

      // Hot-swap single or stacked multi-LoRAs without reloading base weights.
      await _syncLoras(driver, resolvedLoras);
      if (_stopped) return;
      _resident.value = _resident.value?.copyWith(
        backend: _activeBackendName ?? profile.backend,
        status: ResidentModelStatus.generating,
        activeLoras: activeLoraMap.keys.toList(),
        speculativeMode: specMode,
        kvCacheType: profile.kvCacheType,
        contextWindow: profile.window,
      );

      final messages = <llama.LlamaChatMessage>[
        if (profile.prompt.isNotEmpty)
          llama.LlamaChatMessage.fromText(
            role: llama.LlamaChatRole.system,
            text: profile.prompt,
          ),
        for (final turn in retained.reversed) ...[
          _userMessage(turn.question, turn.image, turn.audio),
          llama.LlamaChatMessage.fromText(
            role: llama.LlamaChatRole.assistant,
            text: turn.answer,
          ),
        ],
        _userMessage(text, image, audio),
      ];

      final params = llama.GenerationParams(
        maxTokens: profile.output,
        temp: profile.temperature,
        topK: profile.topK,
        topP: profile.topP,
        seed: profile.seed,
        dryMultiplier: profile.dryMultiplier,
        reusePromptPrefix: true,
        streamBatchTokenThreshold: 1,
        speculativeDecoding: specConfig != null,
        speculativeDecodingConfig: specConfig,
      );

      llama.LlamaGenerationUsage? usage;
      var inThinking = false;
      generationStarted = true;
      await for (final chunk in driver.create(
        messages,
        params: params,
        enableThinking: profile.enableThinking,
        responseFormat: profile.jsonMode
            ? const {'type': 'json_object'}
            : null,
      )) {
        if (_stopped) break;
        if (chunk.usage != null) usage = chunk.usage;
        if (profile.enableThinking && chunk.thinking.isNotEmpty) {
          if (!inThinking) {
            inThinking = true;
            yield '<think>\n${chunk.thinking}';
          } else {
            yield chunk.thinking;
          }
        }
        final piece = chunk.text;
        if (piece.isNotEmpty) {
          if (inThinking) {
            inThinking = false;
            yield '\n</think>\n\n$piece';
          } else {
            yield piece;
          }
        }
      }
      if (inThinking && !_stopped) {
        yield '\n</think>';
      }

      if (!_stopped) {
        llama.BackendPerfContextData? perf;
        try {
          perf = await driver.getPerformanceContext();
        } catch (error, stack) {
          appLog('llama', 'getPerformanceContext unavailable', error: error, stackTrace: stack);
        }
        final evalTokens = usage?.completionTokens ?? perf?.evalTokens;
        final evalMs = perf?.decodeMs ?? perf?.evalMs;
        double? tps;
        if (evalTokens != null && evalTokens > 0 && evalMs != null && evalMs > 0) {
          tps = evalTokens * 1000 / evalMs;
        } else if (usage != null &&
            usage.completionTokens > 0 &&
            usage.duration != null &&
            usage.duration!.inMicroseconds > 0) {
          final ttftUs = usage.timeToFirstToken?.inMicroseconds;
          if (ttftUs != null && usage.completionTokens > 1) {
            final decodeMicros = usage.duration!.inMicroseconds - ttftUs;
            if (decodeMicros > 0) {
              tps = (usage.completionTokens - 1) * 1000000 / decodeMicros;
            }
          } else if (ttftUs == null) {
            tps = usage.completionTokens * 1000000 / usage.duration!.inMicroseconds;
          }
        }
        lastMetrics = RuntimeMetrics(
          backend: _activeBackendName ?? profile.backend,
          inputTokens: usage?.promptTokens ?? perf?.promptEvalTokens,
          cachedPromptTokens: usage?.cachedPromptTokens,
          outputTokens: evalTokens,
          prefillMs: perf != null && perf.promptEvalMs > 0
              ? perf.promptEvalMs
              : null,
          engineTtftMs: usage?.timeToFirstToken == null
              ? null
              : usage!.timeToFirstToken!.inMicroseconds / 1000,
          tokensPerSecond: tps,
          speculativeMode: specMode,
          draftTokens: perf?.speculativeDraftTokens,
          acceptedDraftTokens: perf?.speculativeAcceptedDraftTokens,
          loraId: loraSummaryId,
        );
      }
    } catch (error) {
      // Preserve healthy resident weights on recoverable pre-generation validation errors.
      if (generationStarted || error is! AppProblem) {
        await release();
      }
      rethrow;
    } finally {
      if (_driver != null && _resident.value?.status == ResidentModelStatus.generating) {
        _resident.value = _resident.value?.copyWith(
          status: ResidentModelStatus.loaded,
        );
      }
    }
  }

  @override
  Future<void> preload(ChatModel model, Profile profile) async {
    _stopped = false;
    if (!files.ready(model)) {
      throw const AppProblem(Problem.installModelFirst);
    }
    final activeLoraMap = profile.activeLoras;
    final resolvedLoras = <(String path, double scale)>[];
    for (final entry in activeLoraMap.entries) {
      final path = files.adapterFile(model, entry.key)?.path;
      if (path == null) throw const AppProblem(Problem.loraUnavailable);
      resolvedLoras.add((path, entry.value));
    }
    final specMode = profile.effectiveSpeculativeMode;
    final loadMtp = specMode == 'mtp' && profile.draftModelId == null;
    try {
      final driver = await _ensureLoaded(
        model,
        profile,
        needsMedia: false,
        loadMtp: loadMtp,
      );
      if (driver == null || _stopped) return;
      await _syncLoras(driver, resolvedLoras);
      _resident.value = _resident.value?.copyWith(
        backend: _activeBackendName ?? profile.backend,
        status: ResidentModelStatus.loaded,
        activeLoras: activeLoraMap.keys.toList(),
        speculativeMode: specMode,
        kvCacheType: profile.kvCacheType,
        contextWindow: profile.window,
      );
    } catch (_) {
      await release();
      rethrow;
    }
  }

  @override
  Future<void> unload() => release();

  String _normalizeBackend(String raw) {
    final lower = raw.toLowerCase();
    if (lower.contains('vulkan') ||
        lower.contains('metal') ||
        lower.contains('cuda') ||
        lower.contains('opencl') ||
        lower.contains('gpu')) {
      return 'gpu';
    }
    return 'cpu';
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _driver?.cancelGeneration();
  }

  @override
  Future<void> release() async {
    final driver = _driver;
    _driver = null;
    _loadKey = null;
    _loadedProjector = null;
    _activeLoras = const [];
    _tokenCountCache.clear();
    _activeBackendName = null;
    _resident.value = null;
    await driver?.dispose();
  }
}
