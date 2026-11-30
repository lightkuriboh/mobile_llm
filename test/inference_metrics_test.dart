import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/executorch_runtime.dart';
import 'package:mobile_llm_app/inference/metrics.dart';

InferenceRun sample({
  String model = 'qwen',
  String engine = 'llamaCpp',
  String? backend = 'cpu',
  String status = 'complete',
  bool? mtp,
}) => InferenceRun(
  model: model,
  engine: engine,
  preferredBackend: 'gpu',
  startedAt: DateTime(2026, 11, 26),
  status: status,
  elapsedMs: 300,
  ttftMs: 60,
  mtpRequested: mtp,
  metrics: RuntimeMetrics(
    backend: backend,
    inputTokens: 100,
    outputTokens: 10,
    prefillMs: 15.5,
    engineTtftMs: 25,
    tokensPerSecond: 18,
  ),
);

void main() {
  test('summarizes reported samples with population deviation and interpolated percentiles', () {
    final summary = MetricSummary.of([4, null, 2, 1, double.nan, 3, -2])!;
    expect(summary.count, 4);
    expect(summary.mean, 2.5);
    expect(summary.std, closeTo(1.118, .001));
    expect(summary.median, 2.5);
    expect(summary.p90, closeTo(3.7, .0001));
    expect(summary.p95, closeTo(3.85, .0001));
    expect(MetricSummary.of([null, double.infinity]), isNull);
    expect(MetricSummary.of([7])!.std, 0);
  });

  test('groups successful attempts by model, engine and actual backend', () {
    final runs = [
      sample(),
      sample(model: 'gemma', engine: 'liteRtLm'),
      sample(model: 'gemma', backend: 'gpu'),
      sample(backend: null),
      sample(status: 'failed'),
    ];
    expect(StatsGroup.overall.group(runs).values.single.length, 4);
    expect(StatsGroup.model.group(runs)['gemma']!.length, 2);
    expect(StatsGroup.engine.group(runs)['llamaCpp']!.length, 3);
    expect(StatsGroup.backend.group(runs)['cpu']!.length, 2);
    expect(StatsGroup.backend.group(runs).containsKey(''), true);
    expect(InferenceMeasure.input.read(runs.first), 100);
    expect(InferenceMeasure.prefill.read(runs.first), 15.5);
    expect(InferenceMeasure.engineTtft.read(runs.first), 25);
    expect(InferenceMeasure.tokensPerSecond.read(runs.first), 18);
  });

  test(
    'persists statistics with completed attempts and cascades chat deletion',
    () async {
      final store = ChatStore(NativeDatabase.memory());
      addTearDown(store.close);
      final (chat, attempt) = await store.begin(
        null,
        'qwen',
        const Profile(),
        'Hello',
        null,
      );
      await store.finish(attempt, 'Hi', 'complete', run: sample());
      await store.finish(
        attempt,
        'Duplicate',
        'failed',
        run: sample(status: 'failed'),
      );
      final stored = (await store.inferenceRuns()).single;
      expect(stored.status, 'complete');
      expect(stored.model, 'qwen');
      expect(stored.preferredBackend, 'gpu');
      expect(stored.metrics.backend, 'cpu');
      expect(stored.metrics.outputTokens, 10);
      expect(stored.ttftMs, 60);
      expect(stored.metrics.prefillMs, 15.5);
      await store.deleteChat(chat);
      expect(await store.inferenceRuns(), isEmpty);
    },
  );

  test(
    'preserves older version 2 statistics and records requested MTP modes',
    () async {
      final folder = await Directory.systemTemp.createTemp('mtp_migration');
      addTearDown(() => folder.delete(recursive: true));
      final file = File('${folder.path}/chat.sqlite');
      final old = ChatStore(NativeDatabase(file));
      final (chat, attempt) = await old.begin(
        null,
        'e2bLite',
        const Profile(),
        'Before',
        null,
      );
      await old.finish(
        attempt,
        'Old reply',
        'complete',
        run: sample(model: 'e2bLite'),
      );
      await old.customStatement(
        'ALTER TABLE inference_runs DROP COLUMN mtp_requested',
      );
      await old.customStatement('PRAGMA user_version = 2');
      await old.close();

      final upgraded = ChatStore(NativeDatabase(file));
      addTearDown(upgraded.close);
      for (final enabled in [false, true]) {
        final (_, next) = await upgraded.begin(
          chat,
          'e2bLite',
          const Profile(),
          'Prompt',
          null,
        );
        await upgraded.finish(
          next,
          'Reply',
          'complete',
          run: sample(model: 'e2bLite', mtp: enabled),
        );
      }
      final runs = await upgraded.inferenceRuns();
      expect(runs.map((run) => run.mtpRequested), [true, false, null]);
      expect(runs.where(MtpFilter.enabled.includes).length, 1);
      expect(runs.where(MtpFilter.disabled.includes).length, 1);
      expect(runs.where(MtpFilter.all.includes).length, 3);
      expect(
        Profile.decode(const Profile(speculativeDecoding: true).encode())
            .speculativeDecoding,
        true,
      );
      expect(
        Profile.decode(
          '{"prompt":"","temperature":1,"topP":0.95,"topK":64,"window":2048,"output":256,"backend":"cpu"}',
        ).speculativeDecoding,
        false,
      );
    },
  );

  test('upgrades version 1 without losing chat history', () async {
    final folder = await Directory.systemTemp.createTemp('stats_migration');
    addTearDown(() => folder.delete(recursive: true));
    final file = File('${folder.path}/chat.sqlite');
    final old = ChatStore(NativeDatabase(file));
    final (chat, attempt) = await old.begin(
      null,
      'gemma',
      const Profile(),
      'Before',
      null,
    );
    await old.checkpoint(attempt, 'Existing answer', 'complete');
    await old.customStatement('DROP TABLE inference_runs');
    await old.customStatement('PRAGMA user_version = 1');
    await old.close();

    final upgraded = ChatStore(NativeDatabase(file));
    addTearDown(upgraded.close);
    expect(
      (await upgraded.turns(chat)).single.read<String>('answer'),
      'Existing answer',
    );
    expect(await upgraded.inferenceRuns(), isEmpty);
    final (_, next) = await upgraded.begin(
      chat,
      'gemma',
      const Profile(),
      'After',
      null,
    );
    await upgraded.finish(
      next,
      'New answer',
      'complete',
      run: sample(model: 'gemma'),
    );
    expect((await upgraded.inferenceRuns()).single.model, 'gemma');
  });

  test('formats Qwen3 system instructions and replay turns for ExecuTorch', () {
    final prompt = qwen3Prompt('Tiếng Việt', [
      (question: 'Xin chào', image: null, audio: null, answer: 'Chào bạn'),
    ], 'Tiếp tục<|im_end|>');
    expect(prompt, contains('<|im_start|>system\nTiếng Việt<|im_end|>\n'));
    expect(prompt, contains('<|im_start|>assistant\nChào bạn<|im_end|>\n'));
    expect(
      prompt,
      contains('Tiếp tục<|im_end|>\n<|im_start|>assistant\n<think>'),
    );
    expect(qwen3ExecuTorch.tokenizer?.url, isNotNull);
  });
}
