import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../inference/metrics.dart';
import '../inference/runtime.dart';
import '../inference/system_health.dart';
import 'app_log.dart';
import 'app_problem.dart';

class ConversationController extends ChangeNotifier {
  ConversationController(
    this.store,
    this.runtime, {
    SystemHealthService? healthService,
  }) : _healthService = healthService ?? const SystemHealthService();

  final ChatStore store;
  final ChatRuntime runtime;
  final SystemHealthService _healthService;
  bool busy = false, stopping = false;
  bool _disposed = false;
  String live = '';
  InferenceRun? lastRun;
  int? lastAttemptId;

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void clearLastRun() {
    lastRun = null;
    lastAttemptId = null;
  }

  Future<void> stop() async {
    if (!busy || stopping) return;
    stopping = true;
    _safeNotify();
    await runtime.stop();
  }

  Future<void> send({
    required int? chat,
    required ChatModel model,
    required Profile profile,
    required String question,
    required String? image,
    String? audio,
    int? retryTurn,
    void Function(String delta)? onDelta,
    required Future<void> Function(int id) onSaved,
  }) async {
    if (busy) return;
    busy = true;
    stopping = false;
    live = '';
    lastRun = null;
    lastAttemptId = null;
    _safeNotify();
    int? attempt;
    final startedAt = DateTime.now();
    final elapsed = Stopwatch();
    var hasStarted = false;
    double elapsedMs = 0;
    double? ttftMs;
    SystemHealthSession? healthSession;
    List<HealthSample> healthSamples = const [];
    Future<void>? pendingCheckpoint;
    final buffer = StringBuffer();

    InferenceRun? run(String status, List<HealthSample> samples) {
      if (!hasStarted) return null;
      final source = runtime;
      var metrics = status == 'complete' && source is MeasuredRuntime
          ? (source as MeasuredRuntime).lastMetrics
          : null;
      final healthSummary = HealthSummary.of(samples);
      if (healthSummary != null) {
        final base = metrics ?? const RuntimeMetrics();
        metrics = base.copyWith(
          peakRssMb: healthSummary.peakAppRssMb > 0
              ? healthSummary.peakAppRssMb
              : base.peakRssMb,
          thermalStatus: base.thermalStatus ?? healthSummary.lastThermalStatus,
          batteryTempC: healthSummary.peakTempC ?? base.batteryTempC,
        );
      }
      return InferenceRun(
        model: model.id,
        engine: model.engine.name,
        preferredBackend: profile.backend,
        mtpRequested: model.supportsSpeculative
            ? profile.isSpeculativeActive
            : model.mtpRequest(profile.isSpeculativeActive),
        speculativeMode: model.supportsSpeculative
            ? profile.effectiveSpeculativeMode
            : null,
        loraId: profile.loraId,
        startedAt: startedAt,
        status: status,
        elapsedMs: elapsedMs,
        ttftMs: ttftMs,
        metrics: metrics ?? const RuntimeMetrics(),
        healthSamples: samples,
      );
    }

    Future<List<HealthSample>> finishHealth() async {
      final session = healthSession;
      healthSession = null;
      if (session == null) return healthSamples;
      try {
        healthSamples = await session.finish();
      } catch (error, stack) {
        appLog('conversation', 'healthSession.finish failed', error: error, stackTrace: stack);
      }
      return healthSamples;
    }

    try {
      final history = <int, Exchange>{};
      if (chat != null) {
        for (final row in await store.turns(chat)) {
          final id = row.read<int>('id');
          if (id == retryTurn) break;
          if (row.read<String>('status') == 'complete') {
            history[id] = (
              question: row.read<String>('question'),
              image: row.readNullable('image'),
              audio: row.readNullable('audio'),
              answer: row.read<String>('answer'),
            );
          }
        }
      }
      final pair = await store.begin(
        chat,
        model.id,
        profile,
        question,
        image,
        audio: audio,
        retryTurn: retryTurn,
      );
      attempt = pair.$2;
      await onSaved(pair.$1);
      final checkpointWatch = Stopwatch()..start();
      final notifyWatch = Stopwatch()..start();
      var notifiedFirst = false;
      var dirtySinceNotify = false;
      if (!stopping) {
        healthSession = await _healthService.startSession();
      }
      if (!stopping) {
        hasStarted = true;
        elapsed.start();
        await for (final delta in runtime.answer(
          model,
          profile,
          history.values.toList(),
          question,
          image,
          audio: audio,
        )) {
          if (stopping) break;
          if (delta.trim().isNotEmpty) {
            ttftMs ??= elapsed.elapsedMicroseconds / 1000;
          }
          buffer.write(delta);
          live = buffer.toString();
          onDelta?.call(delta);
          if (!notifiedFirst || notifyWatch.elapsedMilliseconds >= 16) {
            notifiedFirst = true;
            dirtySinceNotify = false;
            notifyWatch.reset();
            _safeNotify();
          } else {
            dirtySinceNotify = true;
          }
          if (checkpointWatch.elapsedMilliseconds >= 500 &&
              pendingCheckpoint == null) {
            final snapshot = live;
            final currentAttempt = attempt;
            checkpointWatch.reset();
            pendingCheckpoint = store
                .checkpoint(currentAttempt, snapshot, 'generating')
                .then<void>((_) {})
                .catchError((Object err, StackTrace st) {
                  appLog('conversation', 'Checkpoint write failed', error: err, stackTrace: st);
                })
                .whenComplete(() => pendingCheckpoint = null);
          }
        }
        elapsed.stop();
        elapsedMs = elapsed.elapsedMicroseconds / 1000;
        if (dirtySinceNotify) _safeNotify();
      }
      if (pendingCheckpoint != null) {
        await pendingCheckpoint;
      }
      await finishHealth();
      if (!stopping && live.trim().isEmpty) {
        throw const AppProblem(Problem.emptyAnswer);
      }
      final status = stopping ? 'stopped' : 'complete';
      final completedRun = run(status, healthSamples);
      lastRun = completedRun;
      lastAttemptId = attempt;
      await store.finish(attempt, live, status, run: completedRun);
    } catch (e, stack) {
      if (elapsed.isRunning) {
        elapsed.stop();
        elapsedMs = elapsed.elapsedMicroseconds / 1000;
      }
      if (pendingCheckpoint != null) {
        await pendingCheckpoint;
      }
      await finishHealth();
      if (attempt == null) rethrow;
      if (!stopping && e is! AppProblem) {
        appLog('conversation', 'Generation failed', error: e, stackTrace: stack);
      }
      final status = stopping ? 'stopped' : 'failed';
      final detail = stopping
          ? null
          : (e is AppProblem ? e.detail : e.toString());
      final failedRun = run(status, healthSamples);
      lastRun = failedRun;
      lastAttemptId = attempt;
      await store.finish(
        attempt,
        live,
        status,
        error: e is AppProblem && !stopping ? e.code.name : null,
        errorDetail: detail,
        run: failedRun,
      );
    } finally {
      await finishHealth();
      busy = false;
      _safeNotify();
    }
  }
}
