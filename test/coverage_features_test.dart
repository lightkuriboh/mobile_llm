import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/application/app_problem.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/engine_runtime.dart';
import 'package:mobile_llm_app/inference/metrics.dart';
import 'package:mobile_llm_app/inference/runtime.dart';
import 'package:mobile_llm_app/l10n/app_localizations.dart';
import 'package:mobile_llm_app/main.dart';
import 'package:mobile_llm_app/security/proprietary_vault.dart';
import 'package:mobile_llm_app/speech/speech_service.dart';
import 'package:mobile_llm_app/ui/localized_problem.dart';
import 'package:mobile_llm_app/ui/models.dart';
import 'package:mobile_llm_app/ui/settings.dart';

/// Builds a minimal valid GGUF v3 file with given metadata strings/bools.
Uint8List buildGgufBytes({
  required String architecture,
  String? name,
  String? type,
  String? adapterType,
  bool hasVision = false,
  bool hasAudio = false,
}) {
  final kv = <(String, int, Object)>[
    ('general.architecture', 8, architecture),
    if (name != null) ('general.name', 8, name),
    if (type != null) ('general.type', 8, type),
    if (adapterType != null) ('adapter.type', 8, adapterType),
    if (hasVision) ('clip.has_vision_encoder', 7, true),
    if (hasAudio) ('clip.has_audio_encoder', 7, true),
  ];
  final out = BytesBuilder();
  void u32(int v) =>
      out.add((ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List());
  void u64(int v) =>
      out.add((ByteData(8)..setUint64(0, v, Endian.little)).buffer.asUint8List());
  void str(String s) {
    final b = s.codeUnits;
    u64(b.length);
    out.add(b);
  }

  out.add([0x47, 0x47, 0x55, 0x46]); // GGUF
  u32(3); // version 3
  u64(1); // tensor count = 1
  u64(kv.length);
  for (final (k, t, v) in kv) {
    str(k);
    u32(t);
    if (t == 8) {
      str(v as String);
    } else if (t == 7) {
      out.add([(v as bool) ? 1 : 0]);
    }
  }
  return out.toBytes();
}

class RichFakeRuntime implements ChatRuntime, MeasuredRuntime {
  @override
  RuntimeMetrics? lastMetrics;
  Profile? lastProfile;
  String? lastAudio;
  bool failNext = false;

  @override
  Stream<String> answer(
    ChatModel model,
    Profile profile,
    List<Exchange> history,
    String text,
    String? image, {
    String? audio,
  }) async* {
    lastProfile = profile;
    lastAudio = audio;
    if (failNext) {
      failNext = false;
      throw const AppProblem(Problem.promptTooLong, 'mock detail');
    }
    lastMetrics = RuntimeMetrics(
      backend: profile.backend,
      inputTokens: 40,
      cachedPromptTokens: 16,
      outputTokens: 12,
      prefillMs: 14,
      engineTtftMs: 22,
      tokensPerSecond: 38.4,
      speculativeMode: profile.effectiveSpeculativeMode,
      draftTokens: profile.isSpeculativeActive ? 10 : null,
      acceptedDraftTokens: profile.isSpeculativeActive ? 8 : null,
      loraId: profile.loraId,
      peakRssMb: 290.0,
    );
    yield 'Hello from ${model.label}. ';
    yield 'Second sentence!';
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> release() async {}
}

Future<void> settleIo(WidgetTester tester, {int rounds = 8}) async {
  await tester.runAsync(() async {
    for (var i = 0; i < rounds; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await tester.pump();
    }
  });
  await tester.pumpAndSettle();
}

Future<void> tapIo(WidgetTester tester, Finder finder) async {
  await tester.runAsync(() => tester.tap(finder));
  await settleIo(tester);
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(ArtifactStore.channel, null);
    messenger.setMockMethodCallHandler(SpeechService.defaultChannel, null);
    messenger.setMockMethodCallHandler(
      ProprietaryVaultService.defaultChannel,
      null,
    );
  });

  test('Catalog, AppProblem, LocalizedProblem, and Metrics cover all branches', () {
    expect(ModelFamily.fromArchitecture('gemma4'), ModelFamily.gemma4);
    expect(ModelFamily.fromArchitecture('gemma3'), ModelFamily.gemma3);
    expect(ModelFamily.fromArchitecture('qwen35'), ModelFamily.qwen35);
    expect(ModelFamily.fromArchitecture('qwen2'), ModelFamily.qwen3);
    expect(ModelFamily.fromArchitecture('smollm'), ModelFamily.smollm);
    expect(ModelFamily.fromArchitecture('phi3'), ModelFamily.phi);
    expect(ModelFamily.fromArchitecture('llama'), ModelFamily.llama3);
    expect(ModelFamily.fromArchitecture('unknown'), ModelFamily.general);

    final liteModel = catalog.firstWhere(
      (m) => m.format == ModelFormat.liteRtLm,
    );
    expect(qwen3.supportsGpu, true);
    expect(liteModel.supportsGpu, true);
    expect(qwen25Onnx.supportsGpu, false);
    expect(qwen3ExecuTorch.supportsGpu, false);

    final fullModel = ChatModel(
      'full_custom',
      'Full Custom',
      const Artifact('custom/w.gguf', 'sha1', 123),
      family: ModelFamily.gemma4,
      format: ModelFormat.gguf,
      projector: const Artifact('custom/p.gguf', 'sha2', 45),
      tokenizer: const Artifact('custom/t.json', 'sha3', 67),
      embeddedVision: true,
      embeddedAudio: true,
      hasAudioProjector: true,
      supportsMtp: true,
      isCustom: true,
      isProprietary: true,
      edition: 'Lab',
      huggingFaceRepo: 'org/repo',
      proprietaryPolicy: 'strictHardware',
    );
    final roundTrip = ChatModel.fromJson(fullModel.toJson());
    expect(roundTrip.id, 'full_custom');
    expect(roundTrip.projector?.name, 'custom/p.gguf');
    expect(roundTrip.tokenizer?.name, 'custom/t.json');
    expect(roundTrip.proprietaryPolicy, 'strictHardware');
    expect(roundTrip.huggingFaceRepo, 'org/repo');

    const pWithDetail = AppProblem(Problem.attestationFailed, 'boot unlocked');
    expect(pWithDetail.toString(), 'attestationFailed: boot unlocked');
    expect(const AppProblem(Problem.emptyAnswer).toString(), 'emptyAnswer');

    final l10n = lookupAppLocalizations(const Locale('en'));
    for (final prob in Problem.values) {
      expect(
        localizedProblem(l10n, prob, model: 'Qwen3'),
        isNotEmpty,
      );
    }
    expect(localizedException(l10n, pWithDetail), contains('boot unlocked'));
    expect(localizedException(l10n, StateError('boom')), isNotEmpty);

    // InferenceMeasure reads for all new metrics.
    final run = InferenceRun(
      model: qwen3.id,
      engine: 'llamaCpp',
      preferredBackend: 'cpu',
      startedAt: DateTime(2026, 12, 1),
      status: 'complete',
      elapsedMs: 100,
      ttftMs: 20,
      speculativeMode: 'draft',
      loraId: 'lora1',
      metrics: const RuntimeMetrics(
        backend: 'cpu',
        inputTokens: 50,
        cachedPromptTokens: 25,
        outputTokens: 10,
        prefillMs: 12,
        engineTtftMs: 15,
        tokensPerSecond: 30,
        draftTokens: 10,
        acceptedDraftTokens: 7,
        peakRssMb: 250,
      ),
    );
    expect(InferenceMeasure.cachedPrompt.read(run), 25);
    expect(InferenceMeasure.acceptanceRate.read(run), 70.0);
    expect(InferenceMeasure.peakRss.read(run), 250);
    expect(InferenceMeasure.elapsed.read(run), 100);
    expect(InferenceMeasure.ttft.read(run), 20);
    expect(InferenceMeasure.output.read(run), 10);
    expect(MtpFilter.enabled.includes(run), true);
    expect(MtpFilter.disabled.includes(run), false);
    expect(MtpFilter.all.includes(run), true);
    expect(InferenceRun.csvHeader, contains('peak_rss_mb'));
  });

  test('ArtifactStore inspects GGUF, imports custom/projector/drafter/proprietary & LiteRT LoRA', () async {
    final root = await Directory.systemTemp.createTemp('artifacts-new');
    addTearDown(() => root.delete(recursive: true));
    final files = ArtifactStore(root);
    addTearDown(files.dispose);

    // GGUF inspection branches: invalid magic, bad version, valid model, valid projector.
    final badFile = File('${root.path}/bad.bin')..writeAsBytesSync([1, 2, 3, 4]);
    await expectLater(
      ArtifactStore.inspectGguf(badFile),
      throwsA(isA<FormatException>()),
    );
    final v2File = File('${root.path}/v2.gguf')
      ..writeAsBytesSync([
        0x47, 0x47, 0x55, 0x46, // GGUF
        2, 0, 0, 0, // v2
        1, 0, 0, 0, 0, 0, 0, 0,
      ]);
    await expectLater(
      ArtifactStore.inspectGguf(v2File),
      throwsA(isA<FormatException>()),
    );

    final modelBytes = buildGgufBytes(
      architecture: 'smollm',
      name: 'SmolLM2 360M',
    );
    final draftBytes = buildGgufBytes(
      architecture: 'smollm',
      name: 'SmolLM2 135M Draft',
    );
    final projBytes = buildGgufBytes(
      architecture: 'clip',
      type: 'mmproj',
      hasVision: true,
      hasAudio: true,
    );
    final adapterBytes = buildGgufBytes(
      architecture: 'qwen3',
      type: 'adapter',
      adapterType: 'lora',
    );

    late Uint8List payloadToCopy;
    messenger.setMockMethodCallHandler(ArtifactStore.channel, (call) async {
      if (call.method == 'pick') return 'content://mock/file';
      if (call.method == 'copyAdapter') {
        final dest = File((call.arguments as Map)['destination'] as String);
        await dest.parent.create(recursive: true);
        await dest.writeAsBytes(payloadToCopy);
        return sha256.convert(payloadToCopy).toString();
      }
      return null;
    });

    // Import custom GGUF model.
    payloadToCopy = modelBytes;
    final custom = await files.importCustomModel(
      format: ModelFormat.gguf,
      displayName: '',
    );
    expect(custom, isNotNull);
    expect(custom!.label, 'SmolLM2 360M');
    expect(custom.family, ModelFamily.smollm);
    expect(files.ready(custom), true);
    expect(files.findModel(custom.id), custom);
    expect(files.findModel('missing_id'), isNull);

    // Reject adapter passed as custom model.
    payloadToCopy = adapterBytes;
    await expectLater(
      files.importCustomModel(format: ModelFormat.gguf, displayName: 'Bad'),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.invalidWeightFile),
      ),
    );

    // Import custom LiteRT-LM model (auto display name).
    payloadToCopy = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
    final customLite = await files.importCustomModel(
      format: ModelFormat.liteRtLm,
      displayName: '',
      supportsMtp: true,
    );
    expect(customLite!.format, ModelFormat.liteRtLm);
    expect(customLite.supportsMtp, true);

    // Import custom projector onto custom GGUF model.
    payloadToCopy = projBytes;
    final withProj = await files.importCustomProjector(custom);
    expect(withProj!.projector, isNotNull);
    expect(withProj.hasAudioProjector, true);
    expect(files.vision(withProj), true);
    expect(files.audio(withProj), true);

    // Reject non-projector GGUF passed to importCustomProjector.
    payloadToCopy = modelBytes;
    await expectLater(
      files.importCustomProjector(custom),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.invalidWeightFile),
      ),
    );

    // Import & remove drafter GGUF.
    payloadToCopy = draftBytes;
    await files.importDrafter(qwen3);
    final drafts = await files.drafters(qwen3);
    expect(drafts, hasLength(1));
    expect(files.drafterFile(qwen3, drafts.single.id)?.existsSync(), true);
    await files.removeDrafter(qwen3, drafts.single.id);
    expect(await files.drafters(qwen3), isEmpty);

    // Reject LoRA adapter imported as drafter.
    payloadToCopy = adapterBytes;
    await expectLater(
      files.importDrafter(qwen3),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.invalidDrafter),
      ),
    );

    // Import LiteRT-LM TFLite LoRA adapter!
    final liteModel = catalog.firstWhere(
      (m) => m.format == ModelFormat.liteRtLm,
    );
    payloadToCopy = Uint8List.fromList([
      0, 0, 0, 0, 0x54, 0x46, 0x4C, 0x33,
      1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12,
    ]); // TFL3 (>= 16 bytes)
    await files.importAdapter(liteModel);
    final liteAdapters = await files.adapters(liteModel);
    expect(liteAdapters, hasLength(1));
    await files.removeAdapter(liteModel, liteAdapters.single.id);

    // Import proprietary .pmllm model via vault channel.
    final vaultFile = File('${root.path}/vault/prop_1.pmllm')
      ..createSync(recursive: true)
      ..writeAsBytesSync([9, 9, 9]);
    messenger.setMockMethodCallHandler(ProprietaryVaultService.defaultChannel, (
      call,
    ) async {
      if (call.method == 'importProprietary') {
        return {
          'id': 'prop_1',
          'label': 'Secret 135M',
          'format': 'gguf',
          'family': 'smollm',
          'policy': 'standardDevice',
          'vaultFile': vaultFile.path,
          'plainSha256': 'a' * 64,
          'plainBytes': 1024,
          'embeddedVision': false,
          'embeddedAudio': false,
          'supportsMtp': false,
        };
      }
      return null;
    });
    final prop = await files.importProprietaryModel(
      passphrase: 'pw',
      policyOverride: AttestationPolicy.standardDevice,
    );
    expect(prop, isNotNull);
    expect(prop!.isProprietary, true);
    expect(files.ready(prop), true);
    expect(files.customModels.any((m) => m.id == 'prop_1'), true);
    files.removeCustomModelEntry('prop_1');
    expect(files.findModel('prop_1'), isNull);
  });

  test('SpeechService and ProprietaryVaultService cover error and fallback paths', () async {
    final dir = await Directory.systemTemp.createTemp('speech-err');
    addTearDown(() => dir.delete(recursive: true));
    final speech = SpeechService(mediaDirectory: dir);
    addTearDown(speech.dispose);

    // MissingPluginException fallback on status/stop/cancel/play/speak.
    final missingStatus = await speech.status();
    expect(missingStatus['ttsAvailable'], false);
    await speech.stopSpeaking();
    await speech.stopPlayback();
    await speech.playFile('/tmp/none.wav');
    await speech.speak('Hello', localeTag: 'en-US');

    // Platform callbacks: ttsState, playbackState, sttError.
    await messenger.handlePlatformMessage(
      SpeechService.defaultChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('ttsState', 'speaking'),
      ),
      (_) {},
    );
    expect(speech.speaking, true);
    await messenger.handlePlatformMessage(
      SpeechService.defaultChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('playbackState', 'playing'),
      ),
      (_) {},
    );
    expect(speech.playingClip, true);
    await messenger.handlePlatformMessage(
      SpeechService.defaultChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('playbackState', 'idle'),
      ),
      (_) {},
    );
    expect(speech.playingClip, false);
    await messenger.handlePlatformMessage(
      SpeechService.defaultChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('sttError', '7'),
      ),
      (_) {},
    );
    expect(speech.dictating, false);

    // PlatformException paths.
    messenger.setMockMethodCallHandler(SpeechService.defaultChannel, (call) async {
      if (call.method == 'status') throw PlatformException(code: 'err');
      if (call.method == 'startRecording') return null;
      if (call.method == 'stopRecording') throw PlatformException(code: 'io');
      if (call.method == 'cancelRecording') throw PlatformException(code: 'io');
      if (call.method == 'startDictation') {
        throw PlatformException(code: 'micPermissionDenied');
      }
      if (call.method == 'speak') throw PlatformException(code: 'tts');
      if (call.method == 'playFile') throw PlatformException(code: 'io');
      return null;
    });
    expect((await speech.status())['ttsAvailable'], false);
    await speech.startRecording();
    await speech.cancelRecording();
    expect(speech.recording, false);
    await speech.startRecording();
    await expectLater(
      speech.stopRecording(),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.speechUnavailable),
      ),
    );
    await expectLater(
      speech.startDictation(localeTag: 'en-US', onResult: (_, _) {}),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.micPermissionDenied),
      ),
    );
    await expectLater(
      speech.speak('Hi', localeTag: 'en-US'),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.speechUnavailable),
      ),
    );
    await expectLater(
      speech.playFile('/tmp/a.wav'),
      throwsA(
        isA<AppProblem>().having(
          (e) => e.code,
          'code',
          Problem.speechUnavailable,
        ),
      ),
    );
    expect(speech.playingClip, false);
    speech.setAutoSpeak(false);

    // Vault MissingPluginException fallbacks.
    const vault = ProprietaryVaultService();
    expect(await vault.memoryStats(), isNull);
    expect(await vault.hardwareInfo(), isNull);
    await vault.closeEphemeral('h1');
    await vault.removeProprietary('x');
    expect(
      const EphemeralModelHandle(
        handleId: 'h1',
        fd: 7,
        procPath: '/proc/self/fd/7',
        size: 10,
        attestation: AttestationReport(
          securityLevel: 'SOFTWARE',
          verifiedBootState: 'UNVERIFIED',
          deviceLocked: false,
          isDebuggable: false,
          isEmulator: false,
          rootIndicators: [],
          appSigningCertSha256: 'abc',
          certificateChainLength: 1,
          leafCertSha256: 'leaf',
          challengeNonce: 'n',
          hardwareBacked: false,
          timestampMs: 1,
        ),
      ).procPath,
      '/proc/self/fd/7',
    );
  });

  testWidgets('ModelsView exercises filters, custom/proprietary import, attestation, drafters & speech', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('models-ui-test');
    addTearDown(() => root.deleteSync(recursive: true));
    final db = ChatStore(NativeDatabase.memory());
    addTearDown(() => tester.runAsync(db.close));
    final files = ArtifactStore(root);
    addTearDown(files.dispose);
    final speech = SpeechService(mediaDirectory: root);
    addTearDown(speech.dispose);
    files.file(qwen3.weights).createSync(recursive: true);

    final modelBytes = buildGgufBytes(architecture: 'smollm', name: 'Smol 360M');
    final draftBytes = buildGgufBytes(architecture: 'smollm', name: 'Smol 135M');
    final vaultFile = File('${root.path}/vault/p1.pmllm')
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);
    late Uint8List pickPayload;

    messenger.setMockMethodCallHandler(ArtifactStore.channel, (call) async {
      if (call.method == 'pick') return 'content://picked';
      if (call.method == 'copyAdapter') {
        final dest = File((call.arguments as Map)['destination'] as String);
        dest.parent.createSync(recursive: true);
        dest.writeAsBytesSync(pickPayload);
        return sha256.convert(pickPayload).toString();
      }
      return null;
    });
    messenger.setMockMethodCallHandler(ProprietaryVaultService.defaultChannel, (
      call,
    ) async {
      if (call.method == 'attest') {
        return {
          'securityLevel': 'SOFTWARE',
          'verifiedBootState': 'UNVERIFIED',
          'deviceLocked': false,
          'isDebuggable': true,
          'isEmulator': true,
          'rootIndicators': <String>[],
          'appSigningCertSha256': '0123456789abcdef0123456789abcdef',
          'certificateChainLength': 2,
          'leafCertSha256': 'leaf',
          'challengeNonce': (call.arguments as Map?)?['nonce'] ?? 'n',
          'hardwareBacked': false,
          'timestampMs': 1,
        };
      }
      if (call.method == 'importProprietary') {
        return {
          'id': 'p1',
          'label': 'Vaulted 135M',
          'format': 'gguf',
          'family': 'smollm',
          'policy': 'standardDevice',
          'vaultFile': vaultFile.path,
          'plainSha256': 'b' * 64,
          'plainBytes': 2048,
          'embeddedVision': false,
          'embeddedAudio': false,
          'supportsMtp': false,
        };
      }
      return null;
    });

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ModelsView(
            files: files,
            db: db,
            speech: speech,
            choose: (_) async {},
            remove: (_) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Device attestation dialog.
    await tester.tap(find.text('Device attestation'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Security level: SOFTWARE'), findsOneWidget);
    expect(find.textContaining('strictHardware policy: FAIL'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    // 2. Add custom model dialog.
    pickPayload = modelBytes;
    await tapIo(tester, find.text('Add custom model'));
    await tester.enterText(find.byType(TextFormField).first, 'My Custom Smol');
    await tester.pump();
    await tapIo(tester, find.text('Import weights'));
    expect(files.customModels.any((m) => m.label == 'My Custom Smol'), true);

    // 3. Import proprietary (.pmllm) dialog.
    await tapIo(tester, find.text('Import proprietary (.pmllm)'));
    await tapIo(tester, find.text('Import proprietary (.pmllm)').last);
    expect(files.customModels.any((m) => m.label == 'Vaulted 135M'), true);

    // 4. Filter chips: Custom & Vault, Speech, Catalog, All.
    await tapIo(tester, find.text('Custom & Vault'));
    expect(find.text('Vaulted 135M'), findsOneWidget);

    await tapIo(tester, find.text('Speech'));
    expect(find.text('Voice replies (TTS)'), findsOneWidget);
    await tapIo(tester, find.text('Hands-free voice (auto-send)'));
    expect(speech.handsFreeVoice, true);
    expect(speech.autoSpeak, true);
    await tapIo(tester, find.text('Voice replies (TTS)'));
    expect(speech.autoSpeak, false);
    expect(speech.handsFreeVoice, false);

    await tapIo(tester, find.text('Catalog'));

    // 5. Manage Draft / MTP models dialog on first GGUF catalog model.
    pickPayload = draftBytes;
    await tester.scrollUntilVisible(find.text('Draft / MTP models').first, 200);
    await tapIo(tester, find.text('Draft / MTP models').first);
    await tapIo(tester, find.text('Import drafter'));
    await settleIo(tester);
    expect(find.text('Smol 135M'), findsOneWidget);
    await tapIo(tester, find.byTooltip('Remove').first);
    await tapIo(tester, find.text('Remove').last);
    await settleIo(tester);
    await tapIo(tester, find.text('Done'));
  });

  testWidgets('PocketChat exercises quick controls, telemetry pill, voice/audio, settings & BenchmarkLab', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final root = Directory.systemTemp.createTempSync('chat-hub-test');
    final db = ChatStore(NativeDatabase.memory());
    final files = ArtifactStore(root);
    final runtime = RichFakeRuntime();
    final speech = SpeechService(mediaDirectory: root);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(db.close);
      speech.dispose();
      files.dispose();
      root.deleteSync(recursive: true);
    });

    // Install Qwen3 + Gemma 4 E2B LiteRT (audio-capable) + one LoRA + one drafter.
    final liteModel = catalog.firstWhere((m) => m.id == 'e2bLite');
    files.file(qwen3.weights).createSync(recursive: true);
    files.file(liteModel.weights).createSync(recursive: true);
    final loraDir = Directory('${root.path}/adapters/${qwen3.id}')
      ..createSync(recursive: true);
    File('${loraDir.path}/${'a' * 64}.gguf').writeAsBytesSync([1, 2, 3]);
    final draftDir = Directory('${root.path}/drafters/${qwen3.id}')
      ..createSync(recursive: true);
    File('${draftDir.path}/${'b' * 64}.gguf').writeAsBytesSync([1, 2, 3]);

    final spoken = <String>[];
    String? recordedPath;
    messenger.setMockMethodCallHandler(SpeechService.defaultChannel, (call) async {
      if (call.method == 'speak') {
        spoken.add((call.arguments as Map)['text'] as String);
      } else if (call.method == 'startRecording') {
        recordedPath = (call.arguments as Map)['path'] as String;
        File(recordedPath!).writeAsBytesSync(List<int>.filled(64, 0));
      } else if (call.method == 'stopRecording') {
        return recordedPath;
      }
      return null;
    });

    await tester.runAsync(
      () => tester.pumpWidget(
        PocketChat(
          db: db,
          files: files,
          root: root,
          runtime: runtime,
          speech: speech,
          saveLanguage: (_) async {},
        ),
      ),
    );
    await settleIo(tester);

    // Switch to Qwen3 via engine menu so LoRA + Spec quick controls show.
    await tapIo(tester, find.byTooltip('Switch inference engine'));
    await tapIo(tester, find.textContaining('Qwen3 0.6B').last);

    // Quick control strip: toggle JSON mode, toggle Voice replies, cycle Spec chip, swap LoRA chip.
    await tapIo(tester, find.text('JSON'));
    await tapIo(tester, find.text('Voice replies (TTS)'));
    expect(speech.autoSpeak, true);

    await tapIo(tester, find.textContaining('Spec: off'));
    expect(find.textContaining('Spec: ngram'), findsOneWidget);

    await tapIo(tester, find.textContaining('LoRA: No adapter'));
    await tapIo(tester, find.textContaining('aaaaaaa').last);

    // Send a prompt -> verify streaming TTS spoke sentences + telemetry pill + Speak button!
    await tester.enterText(find.byType(TextField), 'Test prompt');
    await tester.pump();
    await tapIo(tester, find.byTooltip('Send'));
    expect(find.textContaining('Hello from Qwen3'), findsOneWidget);
    expect(find.textContaining('38.4 tok/s'), findsOneWidget);
    expect(spoken, isNotEmpty);

    // Tap Speak reply button.
    await tapIo(tester, find.byTooltip('Speak reply'));

    // Tap Dictate mic button -> receive final dictation transcript.
    // Indeterminate progress indicator animates while listening, so pump instead of pumpAndSettle.
    await tester.runAsync(() => tester.tap(find.byTooltip('Dictate (offline STT)')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Listening…'), findsOneWidget);
    await messenger.handlePlatformMessage(
      SpeechService.defaultChannel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('sttFinal', 'Dictated question'),
      ),
      (_) {},
    );
    await settleIo(tester, rounds: 3);
    expect(find.text('Dictated question'), findsOneWidget);

    // Switch to Gemma 4 E2B LiteRT -> test direct audio recording & send!
    await tapIo(tester, find.byTooltip('Switch inference engine'));
    await tapIo(tester, find.textContaining('Gemma 4 E2B-IT').last);
    await tapIo(tester, find.byTooltip('Record direct audio'));
    await tester.runAsync(() async {
      await tester.tap(find.text('Record direct audio').last);
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
    });
    expect(find.text('Recording audio…'), findsOneWidget);
    await tapIo(tester, find.text('Stop'));
    expect(find.text('Audio attached'), findsOneWidget);
    await tapIo(tester, find.byTooltip('Play audio'));
    await tapIo(tester, find.byTooltip('Send'));
    expect(runtime.lastAudio, isNotNull);
    expect(find.text('Play audio'), findsOneWidget);

    // Open Chat settings and save.
    await tapIo(tester, find.byTooltip('Chat settings'));
    await tapIo(tester, find.text('Save'));

    // Open Benchmark Lab from AppBar speed button and run LoRA A/B suite!
    await tapIo(tester, find.byTooltip('Benchmark lab'));
    await tapIo(tester, find.text('Text throughput'));
    await tapIo(tester, find.text('LoRA hot-swap A/B').last);
    await tapIo(tester, find.text('Run benchmark'));
    expect(find.text('Base weights'), findsOneWidget);
  });

  test('EngineRuntime enriches peakRssMb and delegates ONNX + ExecuTorch', () async {
    final root = await Directory.systemTemp.createTemp('engine-rt');
    addTearDown(() => root.delete(recursive: true));
    final files = ArtifactStore(root);
    addTearDown(files.dispose);
    messenger.setMockMethodCallHandler(ProprietaryVaultService.defaultChannel, (
      call,
    ) async {
      if (call.method == 'memoryStats') {
        return {
          'rssMb': 120.0,
          'peakRssMb': 345.0,
          'availableRamMb': 2000.0,
          'totalRamMb': 4000.0,
        };
      }
      return null;
    });
    final fake = RichFakeRuntime();
    final rt = EngineRuntime(
      {
        InferenceEngine.llamaCpp: fake,
        InferenceEngine.liteRtLm: fake,
        InferenceEngine.execuTorch: fake,
        InferenceEngine.onnx: fake,
      },
      vault: files.vault,
    );
    final out = await rt
        .answer(qwen25Onnx, const Profile(), const [], 'Hi', null)
        .join();
    expect(out, contains('Qwen2.5'));
    expect(rt.lastMetrics?.peakRssMb, 120.0);
    await rt.stop();
    await rt.release();
  });

  testWidgets('editProfile adjusts speculative, draft, LoRA scale, KV cache, Flash Attention & DRY', (
    tester,
  ) async {
    Profile? saved;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () async {
                saved = await editProfile(
                  context,
                  const Profile(loraId: 'lora1', speculativeMode: 'draft'),
                  'Chat settings',
                  defaults: const Profile(),
                  supportsLlamaSpeculative: true,
                  supportsLlamaTuning: true,
                  adapters: const [
                    (id: 'lora1', label: 'Adapter 1'),
                    (id: 'lora2', label: 'Adapter 2'),
                  ],
                  drafters: const [(id: 'd1', label: 'Draft 1', bytes: 1024)],
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    // Change speculative mode, pick drafter, change KV cache, toggle Flash Attention.
    await tester.ensureVisible(find.text('Draft model'));
    await tester.tap(find.text('Draft model'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Draft model').last);
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('None (self-speculative / bundled)'));
    await tester.tap(find.text('None (self-speculative / bundled)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Draft 1').last);
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Adapter 2'));
    await tester.tap(find.text('Adapter 2'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('F16 (default)'));
    await tester.tap(find.text('F16 (default)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Q8_0 (50% KV RAM)').last);
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('CPU threads'));
    await tester.tap(find.text('Auto').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('4 threads').last);
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Prompt batch size'));
    await tester.tap(find.text('Auto').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('512').last);
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Flash attention'));
    await tester.tap(find.text('Flash attention'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Structured JSON mode'));
    await tester.tap(find.text('Structured JSON mode'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(saved, isNotNull);
    expect(saved!.draftModelId, 'd1');
    expect(saved!.kvCacheType, 'q8_0');
    expect(saved!.flashAttention, false);
    expect(saved!.threads, 4);
    expect(saved!.batchSize, 512);
    expect(saved!.jsonMode, true);
    expect(saved!.extraLoras, {'lora2': 0.7});
    final decoded = Profile.decode(saved!.encode());
    expect(decoded.threads, 4);
    expect(decoded.batchSize, 512);
    expect(decoded.jsonMode, true);
    expect(decoded.extraLoras, {'lora2': 0.7});
  });

  test('SpeechService neural STT/TTS, ProprietaryVault errors, and createNativeRuntime', () async {
    final root = await Directory.systemTemp.createTemp('neural-speech-test');
    addTearDown(() => root.delete(recursive: true));
    final files = ArtifactStore(root);
    addTearDown(files.dispose);

    // Exercise createNativeRuntime factory.
    final nativeRt = createNativeRuntime(files);
    await nativeRt.release();

    // Exercise neural STT/TTS paths on SpeechService via fakes.
    String? recorded;
    var playedPcm = false;
    messenger.setMockMethodCallHandler(SpeechService.defaultChannel, (call) async {
      if (call.method == 'startRecording') {
        recorded = (call.arguments as Map)['path'] as String;
        File(recorded!).writeAsBytesSync(List<int>.filled(100, 1));
      } else if (call.method == 'stopRecording') {
        return recorded;
      } else if (call.method == 'playPcm') {
        playedPcm = true;
      }
      return null;
    });

    final fakeStt = _FakeNeuralStt();
    final fakeTts = _FakeNeuralTts();
    final speech = SpeechService(
      mediaDirectory: root,
      neuralStt: fakeStt,
      neuralTts: fakeTts,
    );
    addTearDown(speech.dispose);
    speech.neuralSttInstalled = true;
    speech.neuralTtsInstalled = true;
    speech.sttBackend = SpeechBackendKind.neuralLiteRt;
    speech.ttsBackend = SpeechBackendKind.neuralLiteRt;

    // Neural STT dictation round-trip.
    String? finalText;
    await speech.startDictation(
      localeTag: 'en-US',
      onResult: (t, fin) {
        if (fin) finalText = t;
      },
    );
    expect(speech.dictating, true);
    expect(speech.recording, true);
    final res = await speech.stopDictation(language: 'en');
    expect(res, 'neural transcript');
    expect(finalText, 'neural transcript');

    // System stopDictation branch.
    speech.sttBackend = SpeechBackendKind.systemOffline;
    await speech.startDictation(localeTag: 'en-US', onResult: (_, _) {});
    await speech.stopDictation();
    expect(speech.dictating, false);

    // Neural TTS synthesis -> playPcm, then fallback on error.
    await speech.speak('Hello neural voice', localeTag: 'en-US');
    expect(playedPcm, true);
    fakeTts.fail = true;
    await speech.speak('Fallback voice', localeTag: 'en-US');

    // Streaming complete with autoSpeak off clears buffer cleanly.
    speech.setAutoSpeak(false);
    speech.onStreamingDelta('ignored', localeTag: 'en-US');
    speech.onStreamingComplete(localeTag: 'en-US');

    // PlatformException generic error mappings on startRecording & startDictation.
    messenger.setMockMethodCallHandler(SpeechService.defaultChannel, (call) async {
      throw PlatformException(code: 'genericErr', message: 'hardware busy');
    });
    await expectLater(
      speech.startRecording(),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.speechUnavailable),
      ),
    );
    await expectLater(
      speech.startDictation(localeTag: 'en-US', onResult: (_, _) {}),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.speechUnavailable),
      ),
    );

    // ProprietaryVaultService error mapping + AttestationReport.toJson().
    messenger.setMockMethodCallHandler(ProprietaryVaultService.defaultChannel, (
      call,
    ) async {
      throw PlatformException(code: 'attestationFailed', message: 'unlocked');
    });
    const vault = ProprietaryVaultService();
    await expectLater(
      vault.attest(),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.attestationFailed),
      ),
    );
    await expectLater(
      vault.importProprietary(uri: 'content://x'),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.attestationFailed),
      ),
    );
    await expectLater(
      vault.openEphemeral('m1'),
      throwsA(
        isA<AppProblem>().having((e) => e.code, 'code', Problem.attestationFailed),
      ),
    );
    const report = AttestationReport(
      securityLevel: 'STRONGBOX',
      verifiedBootState: 'VERIFIED',
      deviceLocked: true,
      isDebuggable: false,
      isEmulator: false,
      rootIndicators: [],
      appSigningCertSha256: 'abc',
      certificateChainLength: 3,
      leafCertSha256: 'leaf',
      challengeNonce: 'nonce',
      hardwareBacked: true,
      timestampMs: 123,
    );
    expect(report.toJson()['securityLevel'], 'STRONGBOX');
  });

  testWidgets('PocketChat attaches WAV audio, handles error detail, removes audio & renders unknown model', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final root = Directory.systemTemp.createTempSync('chat-extra-test');
    final db = ChatStore(
      NativeDatabase.memory(),
      mediaDirectory: '${root.path}/media',
    );
    final files = ArtifactStore(root);
    final runtime = RichFakeRuntime();
    final speech = SpeechService(mediaDirectory: root);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(db.close);
      speech.dispose();
      files.dispose();
      root.deleteSync(recursive: true);
    });

    final liteModel = catalog.firstWhere((m) => m.id == 'e2bLite');
    files.file(liteModel.weights).createSync(recursive: true);
    // Seed an older chat referencing a deleted custom model to test _resolveModel fallback.
    await tester.runAsync(() async {
      final (_, att) = await db.begin(
        null,
        'deleted_custom_id',
        const Profile(),
        'Old Q',
        null,
      );
      await db.finish(att, 'Old A', 'complete');
    });

    messenger.setMockMethodCallHandler(ArtifactStore.channel, (call) async {
      if (call.method == 'pick') return 'content://audio.wav';
      if (call.method == 'copyAdapter') {
        final dest = File((call.arguments as Map)['destination'] as String);
        dest.parent.createSync(recursive: true);
        dest.writeAsBytesSync(List<int>.filled(64, 0));
        return 'a' * 64;
      }
      return null;
    });

    await tester.runAsync(
      () => tester.pumpWidget(
        PocketChat(
          db: db,
          files: files,
          root: root,
          runtime: runtime,
          speech: speech,
          saveLanguage: (_) async {},
        ),
      ),
    );
    await settleIo(tester);

    // History tab shows fallback label for deleted custom model.
    await tapIo(tester, find.text('History'));
    expect(find.text('deleted_custom_id'), findsOneWidget);

    // Switch back to Chat with e2bLite, attach WAV via popup menu, then remove it.
    await tapIo(tester, find.text('Models'));
    await tester.scrollUntilVisible(find.text('Gemma 4 E2B-IT · LiteRT'), 200);
    final e2bCard = find.ancestor(
      of: find.text('Gemma 4 E2B-IT · LiteRT'),
      matching: find.byType(Card),
    );
    final newChatBtn = find.descendant(
      of: e2bCard,
      matching: find.text('New chat'),
    );
    await tester.ensureVisible(newChatBtn);
    await tester.pumpAndSettle();
    await tapIo(tester, newChatBtn);
    await tapIo(tester, find.byTooltip('Record direct audio'));
    await tapIo(tester, find.text('Attach WAV audio').last);
    expect(find.text('Audio attached'), findsOneWidget);
    await tapIo(tester, find.byTooltip('Remove audio'));
    expect(find.text('Audio attached'), findsNothing);

    // Trigger runtime error with diagnostic detail and verify it displays cleanly.
    runtime.failNext = true;
    await tester.enterText(find.byType(TextField), 'Trigger error');
    await tester.pump();
    await tapIo(tester, find.byTooltip('Send'));
    expect(find.text('mock detail'), findsOneWidget);
  });
}

class _FakeNeuralStt implements edge.SpeechRecognizer {
  @override
  Future<String> transcribe(Uint8List pcmBytes, {String? language}) async =>
      'neural transcript';

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeNeuralTts implements edge.SpeechSynthesizer {
  bool fail = false;
  @override
  int get sampleRate => 22050;

  @override
  Future<Uint8List> synthesize(String text, {int speakerId = 0, double speed = 1.0}) async {
    if (fail) throw StateError('tts failed');
    return Uint8List.fromList([0, 1, 2, 3]);
  }

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
