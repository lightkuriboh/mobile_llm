import 'package:flutter/foundation.dart';

import '../data/chat_store.dart';
import '../data/catalog.dart';
import '../inference/runtime.dart';
import '../inference/metrics.dart';
import 'app_problem.dart';

class ConversationController extends ChangeNotifier {
  ConversationController(this.store, this.runtime);
  final ChatStore store;
  final ChatRuntime runtime;
  bool busy = false, stopping = false;
  String live = '';
  InferenceRun? lastRun;

  Future<void> stop() async {
    if (!busy || stopping) return;
    stopping = true;
    notifyListeners();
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
    notifyListeners();
    int? attempt;
    final startedAt = DateTime.now();
    final elapsed = Stopwatch();
    double? ttftMs;
    InferenceRun? run(String status) {
      if (!elapsed.isRunning) return null;
      final source = runtime;
      final metrics = status == 'complete' && source is MeasuredRuntime
          ? (source as MeasuredRuntime).lastMetrics
          : null;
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
        elapsedMs: elapsed.elapsedMicroseconds / 1000,
        ttftMs: ttftMs,
        metrics: metrics ?? const RuntimeMetrics(),
      );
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
      final timer = Stopwatch()..start();
      if (!stopping) {
        elapsed.start();
        await for (final delta in runtime.answer(
          model,
          profile,
          history.values.toList(),
          question,
          image,
          audio: audio,
        )) {
          if (stopping) continue;
          if (delta.trim().isNotEmpty) {
            ttftMs ??= elapsed.elapsedMicroseconds / 1000;
          }
          live += delta;
          onDelta?.call(delta);
          notifyListeners();
          if (timer.elapsedMilliseconds >= 500) {
            await store.checkpoint(attempt, live, 'generating');
            timer.reset();
          }
        }
      }
      if (!stopping && live.trim().isEmpty) {
        throw const AppProblem(Problem.emptyAnswer);
      }
      final status = stopping ? 'stopped' : 'complete';
      final completedRun = run(status);
      lastRun = completedRun;
      await store.finish(attempt, live, status, run: completedRun);
    } catch (e) {
      if (attempt == null) rethrow;
      if (!stopping && e is! AppProblem) debugPrint(e.toString());
      final status = stopping ? 'stopped' : 'failed';
      final detail = stopping
          ? null
          : (e is AppProblem ? e.detail : e.toString());
      await store.finish(
        attempt,
        live,
        status,
        error: e is AppProblem && !stopping ? e.code.name : null,
        errorDetail: detail,
        run: run(status),
      );
    } finally {
      busy = false;
      notifyListeners();
    }
  }
}
