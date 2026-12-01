import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/application/app_problem.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';

class LoopbackHttpOverrides extends HttpOverrides {}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  late Directory root;
  late ArtifactStore store;
  late HttpServer server;
  final bytes = utf8.encode('verified model');
  Artifact artifact({String? sha, int? size, String route = '/file'}) =>
      Artifact(
        'test.gguf',
        sha ?? sha256.convert(bytes).toString(),
        size ?? bytes.length,
        'http://127.0.0.1:${server.port}$route',
      );
  Future<void> download(Artifact model) => HttpOverrides.runWithHttpOverrides(
    () => store.install(model, download: true),
    LoopbackHttpOverrides(),
  );
  Matcher problem(Problem code) =>
      isA<AppProblem>().having((e) => e.code, 'code', code);
  void platform(Future<Object?> Function(MethodCall) handler) =>
      messenger.setMockMethodCallHandler(ArtifactStore.channel, handler);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('artifacts-test');
    store = ArtifactStore(root);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    platform((_) async => null);
  });
  tearDown(() async {
    platform((_) async => null);
    await server.close(force: true);
    store.dispose();
    await root.delete(recursive: true);
  });

  List<int> adapterHeader({
    String architecture = 'qwen3',
    String type = 'adapter',
    bool named = true,
  }) {
    final header = BytesBuilder()..add(ascii.encode('GGUF'));
    void number(int value, int bytes) {
      final encoded = ByteData(8)..setUint64(0, value, Endian.little);
      header.add(encoded.buffer.asUint8List(0, bytes));
    }

    void string(String value) {
      final encoded = utf8.encode(value);
      number(encoded.length, 8);
      header.add(encoded);
    }

    final metadata = {
      'general.architecture': architecture,
      'general.type': type,
      'adapter.type': 'lora',
      if (named) 'general.name': '  Vietnamese QA  ',
    };
    number(3, 4);
    number(2, 8);
    number(metadata.length, 8);
    for (final entry in metadata.entries) {
      string(entry.key);
      number(8, 4);
      string(entry.value);
    }
    return header.takeBytes();
  }

  void mockAdapter(List<int> data, {String? digest}) {
    platform((call) async {
      if (call.method == 'pick') return 'content://provider/adapter';
      if (call.method != 'copyAdapter') return null;
      final args = call.arguments as Map;
      expect(args['sha'], isNull);
      expect(args['bytes'], 512 * 1024 * 1024);
      await File(args['destination'] as String).writeAsBytes(data);
      return digest ?? sha256.convert(data).toString();
    });
  }

  test('scopes, deduplicates and removes imported adapters by model', () async {
    final data = adapterHeader();
    final id = sha256.convert(data).toString();
    mockAdapter(data);
    await store.importAdapter(qwen3);
    await store.importAdapter(qwen3);
    expect(await store.adapters(qwen3), [(id: id, label: 'Vietnamese QA')]);
    expect(await store.adapters(qwen35), isEmpty);
    expect(await store.adapters(qwen3ExecuTorch), isEmpty);
    expect(store.adapterFile(qwen35, id), isNull);
    expect(store.adapterFile(qwen3, '../$id'), isNull);
    expect(await store.adapterFile(qwen3, id)?.readAsBytes(), data);
    await store.adapterFile(qwen3, id)!.writeAsBytes([]);
    expect(await store.adapters(qwen3), [(id: id, label: id.substring(0, 12))]);
    await store.importAdapter(qwen3);
    expect(await store.adapters(qwen3), [(id: id, label: 'Vietnamese QA')]);
    await store.removeAdapter(qwen3, id);
    expect(store.adapterFile(qwen3, id), isNull);
  });

  test('rejects bad adapters and preserves installed data', () async {
    for (final data in [
      [1, 2, 3],
      adapterHeader(architecture: 'qwen35'),
      adapterHeader(type: 'model'),
    ]) {
      mockAdapter(data);
      await expectLater(
        store.importAdapter(qwen3),
        throwsA(problem(Problem.invalidLoraAdapter)),
      );
      expect(await store.adapters(qwen3), isEmpty);
      expect(store.isBusy, false);
      expect(await File('${root.path}/adapter.import').exists(), false);
    }
    mockAdapter(adapterHeader(), digest: 'bad-id');
    await expectLater(
      store.importAdapter(qwen3),
      throwsA(problem(Problem.verificationFailed)),
    );
    await expectLater(
      store.importAdapter(qwen3ExecuTorch),
      throwsA(problem(Problem.loraUnavailable)),
    );
    final data = adapterHeader(named: false);
    mockAdapter(data);
    await store.importAdapter(qwen3);
    final id = sha256.convert(data).toString();
    expect(await store.adapters(qwen3), [(id: id, label: id.substring(0, 12))]);
  });

  test('cancelled adapter copy leaves no staged or installed files', () async {
    final started = Completer<void>();
    final resume = Completer<void>();
    platform((call) async {
      if (call.method == 'pick') return 'content://provider/adapter';
      if (call.method != 'copyAdapter') return null;
      final args = call.arguments as Map;
      await File(args['destination'] as String).writeAsBytes([1, 2, 3]);
      started.complete();
      await resume.future;
      throw PlatformException(code: 'importFailed');
    });
    final pending = store.importAdapter(qwen3);
    await started.future;
    expect(store.importingAdapter, true);
    await store.importAdapter(qwen3);
    await store.install(artifact(), download: false);
    expect(store.current, isNull);
    await store.cancel();
    resume.complete();
    await pending;
    expect(store.isBusy, false);
    expect(await store.adapters(qwen3), isEmpty);
    expect(await File('${root.path}/adapter.import').exists(), false);
  });

  test(
    'imports via picker, updates progress and ignores duplicate installs',
    () async {
      final model = artifact();
      var copies = 0;
      platform((call) async {
        if (call.method == 'pick') return 'content://provider/test';
        if (call.method == 'copy') {
          copies++;
          final args = call.arguments as Map;
          expect(args['sha'], model.sha);
          expect(args['bytes'], model.bytes);
          await messenger.handlePlatformMessage(
            ArtifactStore.channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('progress', bytes.length),
            ),
            (_) {},
          );
          await File(args['destination'] as String).writeAsBytes(bytes);
        }
        return null;
      });
      await store.install(model, download: false);
      await store.install(model, download: false);
      expect(copies, 1);
      expect(store.progress, 1);
      expect(await store.file(model).readAsBytes(), bytes);
    },
  );

  test(
    'Qwen imports keep exact digests and independent vision capabilities',
    () async {
      final weights = qwen35.weights;
      final alternate = weights.alternateImport!;
      expect(weights.acceptsImport(weights.bytes, weights.sha), true);
      expect(weights.acceptsImport(alternate.bytes, alternate.sha), true);
      expect(weights.acceptsImport(alternate.bytes, weights.sha), false);

      platform((call) async {
        if (call.method == 'pick') return 'content://provider/qwen';
        if (call.method == 'copy') {
          final args = call.arguments as Map;
          expect(args['alternateBytes'], alternate.bytes);
          expect(args['alternateSha'], alternate.sha);
          await File(args['destination'] as String).create();
        }
        return null;
      });
      await store.install(weights, download: false);
      expect(store.has(weights), true);
      expect(store.vision(qwen35), false);
      await store.file(qwen35.projector!).create();
      expect(store.vision(qwen35), true);
      expect(store.vision(qwen3), false);
      await expectLater(
        store.install(qwen3.weights, download: true),
        throwsA(problem(Problem.downloadFailed)),
      );
    },
  );

  test('prepares the older GGUF import without resizing the file', () async {
    const model = Artifact('headers.gguf', 'primary', 8, null, (
      bytes: 7,
      sha: 'alternate',
      tokenTypeOffset: 2,
      preparedSha: 'prepared',
    ));
    final staged = await store.file(model).writeAsBytes([0, 1, 4, 0, 0, 0, 9]);
    await store.prepareVerifiedImport(model, staged);
    expect(await staged.readAsBytes(), [0, 1, 5, 0, 0, 0, 9]);
    await expectLater(
      store.prepareVerifiedImport(model, staged),
      throwsA(problem(Problem.verificationFailed)),
    );
  });

  test('cancelled picker and low storage leave no installation', () async {
    final model = artifact();
    platform((call) async {
      if (call.method == 'pick') await store.cancel();
      return null;
    });
    await store.install(model, download: false);
    platform((call) async => call.method == 'space' ? 1 : null);
    await expectLater(
      store.install(model, download: true),
      throwsA(problem(Problem.notEnoughSpace)),
    );
    expect(store.has(model), false);
    expect(store.current, isNull);
  });

  test('resumes a partial download and verifies the combined digest', () async {
    final model = artifact();
    await File('${store.file(model).path}.download')
        .writeAsBytes(bytes.take(3).toList());
    server.listen((request) async {
      expect(request.headers.value('range'), 'bytes=3-');
      request.response.statusCode = 206;
      request.response.headers.set(
        'content-range',
        'bytes 3-${bytes.length - 1}/${bytes.length}',
      );
      request.response.add(bytes.skip(3).toList());
      await request.response.close();
    });
    await download(model);
    expect(await store.file(model).readAsBytes(), bytes);
    expect(store.current, isNull);
  });

  test(
    'cancels verification and can verify the staged file on resume',
    () async {
      final model = artifact();
      final stage = File('${store.file(model).path}.download');
      await stage.writeAsBytes(bytes);
      Future<void>? cancellation;
      void cancelVerification() {
        if (store.verifying) cancellation ??= store.cancel();
      }

      store.addListener(cancelVerification);
      await download(model);
      expect(cancellation, isNotNull);
      await cancellation;
      expect(store.verifying, false);
      expect(store.current, isNull);
      expect(store.has(model), false);
      expect(store.partialBytes(model), bytes.length);

      store.removeListener(cancelVerification);
      await download(model);
      expect(await store.file(model).readAsBytes(), bytes);
      expect(store.partialBytes(model), lessThanOrEqualTo(0));
    },
  );

  test('rejects a bad digest and reports an HTTP failure separately', () async {
    server.listen((request) async {
      if (request.uri.path == '/missing') {
        request.response.statusCode = 404;
      } else {
        request.response.add(bytes);
      }
      await request.response.close();
    });
    final bad = artifact(sha: 'wrong');
    await expectLater(
      download(bad),
      throwsA(problem(Problem.verificationFailed)),
    );
    expect(await File('${store.file(bad).path}.download').exists(), false);
    await expectLater(
      download(artifact(route: '/missing')),
      throwsA(problem(Problem.downloadFailed)),
    );
    expect(store.has(bad), false);
  });

  test(
    'leaves a shared projector until the last quantization is removed',
    () async {
      final a = catalog[0], b = catalog[1];
      for (final item in [a.weights, b.weights, a.projector!]) {
        await store.file(item).create();
      }
      expect(store.vision(a), true);
      await store.remove(a);
      expect(store.has(a.weights), false);
      expect(store.vision(b), true);
      await store.remove(b);
      expect(store.vision(b), false);
      expect(
        store.vision(catalog.firstWhere((m) => m.id == 'e2bLite')),
        true,
      );
    },
  );
}
