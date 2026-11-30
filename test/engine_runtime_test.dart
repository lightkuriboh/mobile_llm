import 'dart:io';

import 'package:executorch_flutter/executorch_flutter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/application/app_problem.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/engine_runtime.dart';
import 'package:mobile_llm_app/inference/executorch_runtime.dart';
import 'package:mobile_llm_app/inference/metrics.dart';
import 'package:mobile_llm_app/inference/runtime.dart';

class FakeRuntime implements ChatRuntime {
  var releases = 0;

  @override
  Stream<String> answer(
    ChatModel model,
    Profile profile,
    List<Exchange> history,
    String text,
    String? image, {
    String? audio,
  }) => Stream.value('GGUF');

  @override
  Future<void> stop() async {}

  @override
  Future<void> release() async => releases++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'routes engines, retains a runner and releases it when switching',
    () async {
      final root = await Directory.systemTemp.createTemp('engine_test');
      final files = ArtifactStore(root);
      addTearDown(() async {
        files.dispose();
        await root.delete(recursive: true);
      });
      var loads = 0;
      var resets = 0;
      var stops = 0;
      var releases = 0;
      final exec = ExecuTorchRuntime(
        files,
        load: (weights, tokenizer) async {
          expect(weights, endsWith('.pte'));
          expect(tokenizer, endsWith('.json'));
          loads++;
          return (
            reset: () => resets++,
            generate:
                (String prompt, {GenConfig config = const GenConfig()}) async* {
                  expect(prompt, contains('Tiếng Việt'));
                  expect(config.seqLen, 2048);
                  expect(config.maxNewTokens, 256);
                  yield 'Hà Nội';
                  yield '<|im_end|>';
                },
            stop: () => stops++,
            dispose: () async => releases++,
          );
        },
      );
      final gguf = FakeRuntime();
      final router = EngineRuntime({
        InferenceEngine.llamaCpp: gguf,
        InferenceEngine.execuTorch: exec,
      });
      final model = qwen3ExecuTorch;
      const profile = Profile(prompt: 'Tiếng Việt');
      await expectLater(
        router.answer(model, profile, [], 'Xin chào', null),
        emitsError(
          isA<AppProblem>().having(
            (e) => e.code,
            'problem',
            Problem.installModelFirst,
          ),
        ),
      );
      await files.file(model.weights).create();
      await files.file(model.tokenizer!).create();
      await expectLater(
        router.answer(model, profile, [], 'Ảnh?', 'photo.png'),
        emitsError(
          isA<AppProblem>().having(
            (e) => e.code,
            'problem',
            Problem.projectorRequired,
          ),
        ),
      );
      expect(await router.answer(qwen3, profile, [], 'A', null).join(), 'GGUF');
      expect(router.lastMetrics, isNull);
      for (var attempt = 0; attempt < 2; attempt++) {
        expect(
          await router.answer(model, profile, [], 'Thủ đô?', null).join(),
          'Hà Nội',
        );
      }
      expect(
        router.lastMetrics,
        isA<RuntimeMetrics>().having((m) => m.backend, 'backend', 'xnnpack'),
      );
      expect(loads, 1);
      expect(resets, 2);
      await router.stop();
      expect(stops, 1);
      expect(await router.answer(qwen3, profile, [], 'A', null).join(), 'GGUF');
      expect(releases, 1);
      await router.release();
      expect(gguf.releases, 2);
    },
  );
}
