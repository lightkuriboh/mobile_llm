// Native device probe. See the operations guides for the fixture layout.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/engine_runtime.dart';
import 'package:mobile_llm_app/l10n/app_localizations.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(
        body: Center(child: Text('Running offline model qualification')),
      ),
    ),
  );
  const vietnamese = String.fromEnvironment('PROBE_LANGUAGE') == 'vi';
  const selection = String.fromEnvironment('PROBE_MODEL');
  const mtp = bool.fromEnvironment('PROBE_MTP');
  const backend = String.fromEnvironment('PROBE_BACKEND', defaultValue: 'cpu');
  const textOnly = bool.fromEnvironment('PROBE_TEXT_ONLY');
  const installed = bool.fromEnvironment('PROBE_USE_INSTALLED_MODELS');
  final support = await getApplicationSupportDirectory();
  final root = Platform.isIOS
      ? Directory('${support.path}/qualification')
      : (await getExternalStorageDirectory())!;
  await root.create(recursive: true);
  final modelRoot = installed ? Directory('${support.path}/models') : root;
  final strings = lookupAppLocalizations(Locale(vietnamese ? 'vi' : 'en'));
  final report = File('${root.path}/results.jsonl');
  Future<void> record(Map<String, Object?> result) async {
    debugPrint('Qualification ${jsonEncode(result)}');
    await report.writeAsString(
      '${jsonEncode(result)}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  final store = ArtifactStore(modelRoot);
  final runtime = createNativeRuntime(store);
  Future<void> qualify(ChatModel model) async {
    if (mtp && !model.supportsMtp) {
      throw StateError('Select a drafter-equipped model with PROBE_MODEL.');
    }
    for (final a in [model.weights, ?model.projector, ?model.tokenizer]) {
      final file = store.file(a);
      final sha = (await sha256.bind(file.openRead()).first).toString();
      final size = await file.length();
      final prepared = a.alternateImport;
      if (prepared?.bytes == size && prepared?.preparedSha == sha) continue;
      if (!a.acceptsImport(size, sha)) {
        throw StateError('Incorrect digest for ${a.name}');
      }
      await store.prepareVerifiedImport(a, file);
    }
    await record({
      'model': model.id,
      'verified': true,
      'locale': strings.localeName,
      'mtpRequested': model.mtpRequest(mtp),
      'preferredBackend': backend,
    });
    final profile = Profile(
      output: 64,
      backend: backend,
      speculativeDecoding: mtp,
      temperature: 0,
      prompt: strings.defaultPrompt,
    );
    if (selection.isNotEmpty || textOnly) {
      final question = vietnamese
          ? 'Thủ đô của Việt Nam là gì? Trả lời ngắn gọn.'
          : 'What is the capital of Vietnam? Answer briefly.';
      final watch = Stopwatch()..start();
      final answer = await runtime
          .answer(model, profile, [], question, null)
          .join();
      final metrics = runtime.lastMetrics;
      await record({
        'question': question,
        'answer': answer,
        'backend': metrics?.backend,
        'elapsedMs': watch.elapsedMilliseconds,
        'engineTtftMs': metrics?.engineTtftMs,
        'tokensPerSecond': metrics?.tokensPerSecond,
        'inputTokens': metrics?.inputTokens,
        'outputTokens': metrics?.outputTokens,
      });
      if (textOnly || model.projector == null && !model.embeddedVision) {
        return;
      }
    }
    for (final index in [1, 2]) {
      final path = '${root.path}/$index.png';
      const question = vietnamese
          ? 'Hình bên trái là hình gì và có màu gì?'
          : 'Which shape is on the left, and what color is it?';
      final watch = Stopwatch()..start();
      final answer = await runtime
          .answer(model, profile, [], question, path)
          .join();
      await record({
        'fixture': index,
        'question': question,
        'answer': answer,
        'elapsedMs': watch.elapsedMilliseconds,
        'backend': runtime.lastMetrics?.backend,
      });
      await runtime.release();
      final follow = await runtime
          .answer(
            model,
            profile,
            [(question: question, image: path, audio: null, answer: answer)],
            vietnamese
                ? 'Hình bên phải là hình gì và có màu gì?'
                : 'What was on the right?',
            null,
          )
          .join();
      await record({'fixture': index, 'restored': follow});
      await runtime.release();
    }
  }

  try {
    final models = selection.isEmpty
        ? [catalog.firstWhere((m) => store.has(m.weights) && store.vision(m))]
        : [
            for (final id in selection.split(','))
              catalog.firstWhere((m) => m.id == id),
          ];
    for (final model in models) {
      await qualify(model);
      await runtime.release();
    }
    await record({'finished': true});
  } catch (e, stack) {
    await record({'error': e.toString(), 'stack': stack.toString()});
  } finally {
    await runtime.release();
  }
}
