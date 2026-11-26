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
    int? retryTurn,
    required Future<void> Function(int id) onSaved,
  }) async {
    if (busy) return;
    busy = true;
    stopping = false;
    live = '';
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
        mtpRequested: model.mtpRequest(profile.speculativeDecoding),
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
        )) {
          if (stopping) continue;
          if (delta.trim().isNotEmpty) {
            ttftMs ??= elapsed.elapsedMicroseconds / 1000;
          }
          live += delta;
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
      await store.finish(attempt, live, status, run: run(status));
    } catch (e) {
      if (attempt == null) rethrow;
      if (!stopping && e is! AppProblem) debugPrint(e.toString());
      final status = stopping ? 'stopped' : 'failed';
      await store.finish(
        attempt,
        live,
        status,
        error: e is AppProblem && !stopping ? e.code.name : null,
        run: run(status),
      );
    } finally {
      busy = false;
      notifyListeners();
    }
  }
}
