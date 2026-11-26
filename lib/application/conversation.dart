import 'package:flutter/foundation.dart';

import '../data/chat_store.dart';
import '../data/catalog.dart';
import '../inference/runtime.dart';

class ConversationController extends ChangeNotifier {
  ConversationController(this.store, this.runtime);
  final ChatStore store;
  final ChatRuntime runtime;
  bool busy = false, stopping = false;
  String live = '';
  String get status => stopping
      ? 'Stopping…'
      : live.isEmpty
      ? 'Opening model…'
      : 'Generating…';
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
        await for (final delta in runtime.answer(
          model,
          profile,
          history.values.toList(),
          question,
          image,
        )) {
          if (stopping) continue;
          live += delta;
          notifyListeners();
          if (timer.elapsedMilliseconds >= 500) {
            await store.checkpoint(attempt, live, 'generating');
            timer.reset();
          }
        }
      }
      if (!stopping && live.trim().isEmpty) {
        throw StateError('The model returned an empty answer.');
      }
      await store.checkpoint(attempt, live, stopping ? 'stopped' : 'complete');
    } catch (e) {
      if (attempt == null) rethrow;
      await store.checkpoint(
        attempt,
        live,
        stopping ? 'stopped' : 'failed',
        stopping ? null : e.toString(),
      );
    } finally {
      busy = false;
      notifyListeners();
    }
  }
}
