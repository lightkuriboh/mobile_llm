// Headless Mode A on-device profiler harness for Desktop Mobile LLM Profiler.
//
// Build & install on an attached Android phone:
//   flutter build apk --release --target-platform android-arm64 -t tool/profiler_harness.dart
//   adb install -r build/app/outputs/flutter-apk/app-release.apk
//
// Desktop daemon connects automatically via:
//   adb -s <serial> forward tcp:<host_port> tcp:18765
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/engine_runtime.dart';
import 'package:mobile_llm_app/inference/runtime.dart';
import 'package:mobile_llm_app/inference/system_health.dart';
import 'package:mobile_llm_app/security/proprietary_vault.dart';

const int _harnessPort = 18765;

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
  final runtime = createNativeRuntime(files);

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, _harnessPort);
  debugPrint('PocketProfilerHarness listening on 127.0.0.1:$_harnessPort');

  await for (final request in server) {
    try {
      await _handleRequest(request, files, runtime, vault);
    } catch (error, stack) {
      debugPrint('Harness error: $error\n$stack');
      await _writeJson(request.response, HttpStatus.internalServerError, {
        'status': 'error',
        'error': error.toString(),
      });
    }
  }
}

Future<void> _handleRequest(
  HttpRequest request,
  ArtifactStore files,
  EngineRuntime runtime,
  ProprietaryVaultService vault,
) async {
  final path = request.uri.path;
  if (request.method == 'GET' && path == '/health') {
    await _writeJson(request.response, HttpStatus.ok, {
      'status': 'ok',
      'harnessVersion': '0.1.0',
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
    } catch (_) {
      att = null;
    }
    await _writeJson(request.response, HttpStatus.ok, {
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
    await _writeJson(request.response, HttpStatus.ok, {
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

  if (request.method == 'POST' && path == '/unload') {
    await runtime.unload();
    await _writeJson(request.response, HttpStatus.ok, {'unloaded': true});
    return;
  }

  if (request.method == 'POST' && path == '/run') {
    final body = await utf8.decoder.bind(request).join();
    final json = jsonDecode(body) as Map<String, dynamic>;
    final result = await _executeRun(json, files, runtime);
    await _writeJson(request.response, HttpStatus.ok, result);
    return;
  }

  await _writeJson(request.response, HttpStatus.notFound, {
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
    orElse: () => throw StateError('Model not found in Pocket Chat catalog: $modelId'),
  );
  if (payload['coldReload'] == true) {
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
  final prompt = (payload['prompt'] as String?) ?? '';
  final sampleMs = ((payload['sampleIntervalMs'] as num?)?.toInt() ?? 250).clamp(100, 2000);

  final healthService = SystemHealthService(interval: Duration(milliseconds: sampleMs));
  final healthSession = await healthService.startSession();
  final watch = Stopwatch()..start();
  double? ttftMs;
  final tokenTimestampsMs = <double>[];
  final answer = StringBuffer();
  final phaseMarkers = <Map<String, Object?>>[];

  developer.Timeline.startSync('mllm_prefill');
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
          ttftMs = nowMs;
          developer.Timeline.finishSync();
          phaseMarkers.add({'name': 'mllm_prefill', 'start_ms': 0.0, 'end_ms': nowMs});
          developer.Timeline.startSync('mllm_decode_loop');
        }
        tokenTimestampsMs.add(nowMs);
        answer.write(delta);
      }
    }
  } finally {
    developer.Timeline.finishSync();
  }
  watch.stop();

  final elapsedMs = watch.elapsedMicroseconds / 1000.0;
  if (ttftMs != null) {
    phaseMarkers.add({'name': 'mllm_decode_loop', 'start_ms': ttftMs, 'end_ms': elapsedMs});
  }
  final samples = await healthSession.finish();
  final m = runtime.lastMetrics;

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
      'inputTokens': m?.inputTokens,
      'cachedPromptTokens': m?.cachedPromptTokens,
      'outputTokens': m?.outputTokens,
      'prefillMs': m?.prefillMs,
      'engineTtftMs': m?.engineTtftMs,
      'tokensPerSecond': m?.tokensPerSecond,
      'speculativeMode': m?.speculativeMode ?? profile.effectiveSpeculativeMode,
      'draftTokens': m?.draftTokens,
      'acceptedDraftTokens': m?.acceptedDraftTokens,
      'acceptanceRatePct': m?.acceptanceRate,
      'loraId': m?.loraId ?? profile.loraId,
      'peakRssMb': m?.peakRssMb,
      'thermalStatus': m?.thermalStatus,
      'batteryTempC': m?.batteryTempC,
    },
  };
}

Future<void> _writeJson(HttpResponse response, int status, Object body) async {
  response.statusCode = status;
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(body));
  await response.close();
}
