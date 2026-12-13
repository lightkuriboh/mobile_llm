// Headless Mode A on-device profiler harness for Desktop Mobile LLM Profiler.
//
// Build & install on an attached Android phone:
//   flutter build apk --profile --target-platform android-arm64 -t tool/profiler_harness.dart
//   adb install -r build/app/outputs/flutter-apk/app-release.apk
//
// Desktop daemon connects automatically via:
//   adb -s <serial> forward tcp:<host_port> tcp:18765
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mobile_llm_app/application/app_log.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/engine_runtime.dart';
import 'package:mobile_llm_app/inference/runtime.dart';
import 'package:mobile_llm_app/inference/system_health.dart';
import 'package:mobile_llm_app/security/proprietary_vault.dart';
import 'package:path_provider/path_provider.dart';

const int _harnessPort = 18765;

bool _runInFlight = false;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(
        body: Center(
          child: Text(
            'Pocket Profiler Mode A Harness\nListening on 127.0.0.1:18765',
            textAlign: TextAlign.center,
          ),
        ),
      ),
    ),
  );

  final support = await getApplicationSupportDirectory();
  final modelDir = Directory('${support.path}/models');
  await modelDir.create(recursive: true);

  final vault = const ProprietaryVaultService();
  final files = ArtifactStore(modelDir, vault: vault);

  // Load any sideloaded custom / proprietary models persisted in Pocket Chat's DB.
  final dbFile = File('${support.path}/chat.sqlite');
  if (await dbFile.exists()) {
    final db = ChatStore(NativeDatabase(dbFile));
    try {
      files.setCustomModels(await db.customModels());
    } catch (error, stack) {
      appLog('harness', 'Failed reading custom_models from chat.sqlite', error: error, stackTrace: stack);
    } finally {
      await db.close();
    }
  }

  final runtime = createNativeRuntime(files);
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, _harnessPort);
  if (kDebugMode) {
    debugPrint('PocketProfilerHarness listening on 127.0.0.1:$_harnessPort');
  }

  // Dispatch lightweight routes (/health, /device, /models, /stop) concurrently
  // so health probes and cancellation never block behind an active /run turn.
  server.listen((request) {
    unawaited(() async {
      try {
        await _handleRequest(request, files, runtime, vault);
      } catch (error, stack) {
        appLog('harness', 'Request handler error', error: error, stackTrace: stack);
        await _safeWriteJson(request.response, HttpStatus.internalServerError, {
          'status': 'error',
          'error': error.toString(),
        });
      }
    }());
  });
}

Future<void> _handleRequest(
  HttpRequest request,
  ArtifactStore files,
  EngineRuntime runtime,
  ProprietaryVaultService vault,
) async {
  final path = request.uri.path;
  if (request.method == 'GET' && path == '/health') {
    await _safeWriteJson(request.response, HttpStatus.ok, {
      'status': 'ok',
      'harnessVersion': '0.2.0',
      'busy': _runInFlight,
      'engines': [for (final e in InferenceEngine.values) e.name],
    });
    return;
  }

  if (request.method == 'GET' && path == '/device') {
    final hw = await vault.hardwareInfo();
    final mem = await vault.memoryStats();
    AttestationReport? att;
    try {
      att = await vault.attest();
    } catch (error, stack) {
      appLog('harness', 'Device attestation unavailable', error: error, stackTrace: stack);
      att = null;
    }
    await _safeWriteJson(request.response, HttpStatus.ok, {
      'hardware': hw == null
          ? null
          : {
              'model': hw.model,
              'soc': hw.soc,
              'abis': hw.abis,
              'sdkInt': hw.sdkInt,
              'cpuCores': hw.cpuCores,
              'totalRamMb': hw.totalRamMb,
              'availableRamMb': hw.availableRamMb,
              'vulkanVersion': hw.vulkanVersion,
              'isEmulator': hw.isEmulator,
              'thermalStatus': hw.thermalStatus,
              'batteryTempC': hw.batteryTempC,
            },
      'memory': mem == null
          ? null
          : {
              'rssMb': mem.rssMb,
              'peakRssMb': mem.peakRssMb,
              'availableRamMb': mem.availableRamMb,
              'totalRamMb': mem.totalRamMb,
              'thermalStatus': mem.thermalStatus,
              'batteryTempC': mem.batteryTempC,
            },
      'attestation': att?.toJson(),
    });
    return;
  }

  if (request.method == 'GET' && path == '/models') {
    await _safeWriteJson(request.response, HttpStatus.ok, {
      'models': [
        for (final m in files.allModels)
          {
            'id': m.id,
            'label': m.label,
            'engine': m.engine.name,
            'ready': files.ready(m),
          },
      ],
    });
    return;
  }

  if (request.method == 'POST' && path == '/stop') {
    await runtime.stop();
    await _safeWriteJson(request.response, HttpStatus.ok, {'stopped': true});
    return;
  }

  if (request.method == 'POST' && path == '/unload') {
    await runtime.unload();
    await _safeWriteJson(request.response, HttpStatus.ok, {'unloaded': true});
    return;
  }

  if (request.method == 'POST' && path == '/run') {
    if (_runInFlight) {
      await _safeWriteJson(request.response, HttpStatus.conflict, {
        'status': 'error',
        'error': 'Another inference turn is already executing',
      });
      return;
    }
    _runInFlight = true;
    try {
      final body = await utf8.decoder.bind(request).join();
      final json = jsonDecode(body) as Map<String, dynamic>;
      final result = await _executeRun(json, files, runtime);
      await _safeWriteJson(request.response, HttpStatus.ok, result);
    } finally {
      _runInFlight = false;
    }
    return;
  }

  await _safeWriteJson(request.response, HttpStatus.notFound, {
    'error': 'Unknown route ${request.method} $path',
  });
}

Future<Map<String, Object?>> _executeRun(
  Map<String, dynamic> payload,
  ArtifactStore files,
  EngineRuntime runtime,
) async {
  final modelId = payload['modelId'] as String;
  final model = files.allModels.firstWhere(
    (m) => m.id == modelId,
    orElse: () =>
        throw StateError('Model not found in Pocket Chat catalog: $modelId'),
  );
  final coldReload = payload['coldReload'] == true;
  if (coldReload) {
    await runtime.unload();
  }

  final rawProfile = (payload['profile'] as Map<String, dynamic>?) ?? const {};
  final rawExtras = rawProfile['extraLoras'];
  final extraLoras = <String, double>{
    if (rawExtras is Map)
      for (final e in rawExtras.entries)
        if (e.value is num) e.key.toString(): (e.value as num).toDouble(),
  };
  final specMode = (rawProfile['speculativeMode'] as String?) ?? 'off';
  final profile = Profile(
    prompt: (payload['systemPrompt'] as String?) ?? 'Answer clearly.',
    backend: (rawProfile['backend'] as String?) ?? 'cpu',
    window: (rawProfile['window'] as num?)?.toInt() ?? 2048,
    output: (rawProfile['output'] as num?)?.toInt() ?? 128,
    threads: (rawProfile['threads'] as num?)?.toInt() ?? 0,
    batchSize: (rawProfile['batchSize'] as num?)?.toInt() ?? 0,
    kvCacheType: (rawProfile['kvCacheType'] as String?) ?? 'f16',
    flashAttention: rawProfile['flashAttention'] != false,
    temperature: (rawProfile['temperature'] as num?)?.toDouble() ?? 0.0,
    topP: (rawProfile['topP'] as num?)?.toDouble() ?? 0.95,
    topK: (rawProfile['topK'] as num?)?.toInt() ?? 64,
    seed: (rawProfile['seed'] as num?)?.toInt(),
    dryMultiplier: (rawProfile['dryMultiplier'] as num?)?.toDouble() ?? 0.0,
    enableThinking: rawProfile['enableThinking'] == true,
    jsonMode: rawProfile['jsonMode'] == true,
    speculativeDecoding: specMode != 'off',
    speculativeMode: specMode,
    draftModelId: rawProfile['draftModelId'] as String?,
    draftMax: (rawProfile['draftMax'] as num?)?.toInt() ?? 5,
    loraId: rawProfile['loraId'] as String?,
    loraScale: (rawProfile['loraScale'] as num?)?.toDouble() ?? 1.0,
    extraLoras: extraLoras,
  );

  final rawHistory = (payload['history'] as List?) ?? const [];
  final history = <Exchange>[
    for (final h in rawHistory)
      if (h is Map)
        (
          question: (h['question'] as String?) ?? '',
          image: h['image'] as String?,
          audio: h['audio'] as String?,
          answer: (h['answer'] as String?) ?? '',
        ),
  ];
  final images = (payload['images'] as List?)?.cast<String>() ?? const [];
  final audio = (payload['audio'] as List?)?.cast<String>() ?? const [];
  if (images.length > 1 || audio.length > 1) {
    throw ArgumentError(
      'Mode A harness currently supports at most 1 image and 1 audio clip per turn',
    );
  }
  final prompt = (payload['prompt'] as String?) ?? '';
  final sampleMs = ((payload['sampleIntervalMs'] as num?)?.toInt() ?? 250)
      .clamp(100, 2000);

  final healthService = SystemHealthService(
    interval: Duration(milliseconds: sampleMs),
  );
  final phaseMarkers = <Map<String, Object?>>[];
  final watch = Stopwatch()..start();
  final healthSession = await healthService.startSession();
  double? loadMs;
  double? ttftMs;
  double? lastTokenMs;
  final tokenTimestampsMs = <double>[];
  final answer = StringBuffer();
  List<HealthSample> samples = const [];

  try {
    // Separate cold model preload timing from prompt prefill/TTFT when needed.
    final needsLoad =
        coldReload || runtime.residentModel.value?.modelId != model.id;
    if (needsLoad) {
      final loadStart = watch.elapsedMicroseconds / 1000.0;
      final loadTask = developer.TimelineTask()..start('mllm_model_load');
      try {
        await runtime.preload(model, profile);
      } finally {
        loadTask.finish();
      }
      final loadEnd = watch.elapsedMicroseconds / 1000.0;
      loadMs = loadEnd - loadStart;
      phaseMarkers.add({
        'name': 'mllm_model_load',
        'start_ms': loadStart,
        'end_ms': loadEnd,
      });
    }

    final inferStartMs = watch.elapsedMicroseconds / 1000.0;
    final prefillTask = developer.TimelineTask()..start('mllm_prefill');
    developer.TimelineTask? decodeTask;
    var inDecode = false;
    try {
      await for (final delta in runtime.answer(
        model,
        profile,
        history,
        prompt,
        images.firstOrNull,
        audio: audio.firstOrNull,
      )) {
        final nowMs = watch.elapsedMicroseconds / 1000.0;
        if (delta.isNotEmpty) {
          if (!inDecode) {
            inDecode = true;
            ttftMs = nowMs - inferStartMs;
            prefillTask.finish();
            phaseMarkers.add({
              'name': 'mllm_prefill',
              'start_ms': inferStartMs,
              'end_ms': nowMs,
            });
            decodeTask = developer.TimelineTask()..start('mllm_decode_loop');
          }
          lastTokenMs = nowMs;
          tokenTimestampsMs.add(nowMs);
          answer.write(delta);
        }
      }
    } finally {
      if (!inDecode) {
        prefillTask.finish();
      }
      decodeTask?.finish();
    }
    watch.stop();
    if (inDecode && lastTokenMs != null) {
      phaseMarkers.add({
        'name': 'mllm_decode_loop',
        'start_ms': inferStartMs + (ttftMs ?? 0.0),
        'end_ms': lastTokenMs,
      });
    }
  } finally {
    samples = await healthSession.finish();
  }

  final elapsedMs = watch.elapsedMicroseconds / 1000.0;
  final m = runtime.lastMetrics;
  final healthSummary = HealthSummary.of(samples);
  final decodeMs = (tokenTimestampsMs.length >= 2)
      ? tokenTimestampsMs.last - tokenTimestampsMs.first
      : null;

  return {
    'status': 'complete',
    'answer': answer.toString(),
    'elapsedMs': elapsedMs,
    'ttftMs': ttftMs,
    'tokenTimestampsMs': tokenTimestampsMs,
    'phaseMarkers': phaseMarkers,
    'healthSamples': [for (final s in samples) s.toJson()],
    'metrics': {
      'backend': m?.backend ?? profile.backend,
      'loadMs': loadMs ?? runtime.lastLoadMs,
      'decryptMs': runtime.lastDecryptMs,
      'loraSwapMs': runtime.lastLoraSwapMs,
      'inputTokens': m?.inputTokens,
      'cachedPromptTokens': m?.cachedPromptTokens,
      'outputTokens': m?.outputTokens,
      'prefillMs': m?.prefillMs,
      'decodeMs': decodeMs,
      'engineTtftMs': m?.engineTtftMs,
      'tokensPerSecond': m?.tokensPerSecond,
      'speculativeMode': m?.speculativeMode ?? profile.effectiveSpeculativeMode,
      'draftTokens': m?.draftTokens,
      'acceptedDraftTokens': m?.acceptedDraftTokens,
      'acceptanceRatePct': m?.acceptanceRate,
      'loraId': m?.loraId ?? profile.loraId,
      'peakRssMb': healthSummary?.peakAppRssMb ?? m?.peakRssMb,
      'thermalStatus': healthSummary?.lastThermalStatus ?? m?.thermalStatus,
      'batteryTempC': healthSummary?.peakTempC ?? m?.batteryTempC,
    },
  };
}

Future<void> _safeWriteJson(
  HttpResponse response,
  int status,
  Object body,
) async {
  try {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    await response.close();
  } catch (error, stack) {
    appLog('harness', 'Failed writing HTTP response', error: error, stackTrace: stack);
  }
}
