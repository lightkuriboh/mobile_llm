import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/security/proprietary_vault.dart';

List<int> _ggufFile({
  String architecture = 'smollm',
  String type = 'model',
  String? name = 'SmolLM Test',
  bool hasAudio = false,
}) {
  final builder = BytesBuilder()..add(ascii.encode('GGUF'));
  void u(int v, int size) {
    final b = ByteData(8)..setUint64(0, v, Endian.little);
    builder.add(b.buffer.asUint8List(0, size));
  }

  void str(String s) {
    final bytes = utf8.encode(s);
    u(bytes.length, 8);
    builder.add(bytes);
  }

  final stringKv = <String, String>{
    'general.architecture': architecture,
    'general.type': type,
    'general.name': ?name,
  };
  final totalKv = stringKv.length + (hasAudio ? 1 : 0);
  u(3, 4);
  u(1, 8);
  u(totalKv, 8);
  for (final e in stringKv.entries) {
    str(e.key);
    u(8, 4); // GGUF string type
    str(e.value);
  }
  if (hasAudio) {
    str('clip.has_audio_encoder');
    u(7, 4); // GGUF bool type
    builder.addByte(1);
  }
  return builder.takeBytes();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(
      ProprietaryVaultService.defaultChannel,
      null,
    );
    messenger.setMockMethodCallHandler(ArtifactStore.channel, null);
  });

  test('AttestationReport evaluates strictHardware, standardDevice and auditOnly policies', () {
    const hwReport = AttestationReport(
      securityLevel: 'STRONGBOX',
      verifiedBootState: 'VERIFIED',
      deviceLocked: true,
      isDebuggable: false,
      isEmulator: false,
      rootIndicators: [],
      appSigningCertSha256: 'abc123',
      certificateChainLength: 3,
      leafCertSha256: 'leaf',
      challengeNonce: 'nonce',
      hardwareBacked: true,
      timestampMs: 1000,
    );
    expect(hwReport.satisfies(AttestationPolicy.strictHardware), true);
    expect(
      hwReport.satisfies(
        AttestationPolicy.strictHardware,
        expectedSigningCert: 'ABC123',
      ),
      true,
    );
    expect(
      hwReport.satisfies(
        AttestationPolicy.strictHardware,
        expectedSigningCert: 'deadbeef',
      ),
      false,
    );
    expect(hwReport.violationsFor(AttestationPolicy.strictHardware), isEmpty);

    const emuReport = AttestationReport(
      securityLevel: 'SOFTWARE',
      verifiedBootState: 'UNVERIFIED',
      deviceLocked: false,
      isDebuggable: true,
      isEmulator: true,
      rootIndicators: [],
      appSigningCertSha256: 'abc123',
      certificateChainLength: 2,
      leafCertSha256: 'leaf',
      challengeNonce: 'nonce',
      hardwareBacked: false,
      timestampMs: 1000,
    );
    expect(emuReport.satisfies(AttestationPolicy.standardDevice), true);
    expect(emuReport.satisfies(AttestationPolicy.strictHardware), false);
    expect(
      emuReport.violationsFor(AttestationPolicy.strictHardware).length,
      greaterThanOrEqualTo(3),
    );
    expect(emuReport.satisfies(AttestationPolicy.auditOnly), true);
    expect(
      AttestationPolicy.fromWire('strictHardware'),
      AttestationPolicy.strictHardware,
    );
    expect(
      AttestationPolicy.fromWire('unknown'),
      AttestationPolicy.standardDevice,
    );
    expect(emuReport.toJson()['securityLevel'], 'SOFTWARE');
  });

  test('ProprietaryVaultService handles attest, import, open/close ephemeral, memory and hardware info', () async {
    const vault = ProprietaryVaultService();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(ProprietaryVaultService.defaultChannel, (
      call,
    ) async {
      calls.add(call.method);
      return switch (call.method) {
        'attest' => {
          'securityLevel': 'TEE',
          'verifiedBootState': 'VERIFIED',
          'deviceLocked': true,
          'isDebuggable': false,
          'isEmulator': false,
          'rootIndicators': <String>[],
          'appSigningCertSha256': 'cert1',
          'certificateChainLength': 3,
          'leafCertSha256': 'leaf1',
          'challengeNonce': (call.arguments as Map)['nonce'],
          'hardwareBacked': true,
          'timestampMs': 42,
        },
        'importProprietary' => {
          'id': 'prop_v1',
          'label': 'Secret Model',
          'format': 'gguf',
          'family': 'gemma4',
          'vaultFile': '/vault/prop_v1.pmllm',
          'plainSha256': 'deadbeef',
          'plainBytes': 4096,
          'policy': 'standardDevice',
          'embeddedVision': true,
          'embeddedAudio': false,
          'supportsMtp': true,
        },
        'openEphemeral' => {
          'handleId': 'h1',
          'fd': 15,
          'procPath': '/proc/self/fd/15',
          'size': 4096,
          'attestation': {'securityLevel': 'TEE', 'hardwareBacked': true},
        },
        'memoryStats' => {
          'rssMb': 250.5,
          'peakRssMb': 380.2,
          'availableRamMb': 2048.0,
          'totalRamMb': 8192.0,
        },
        'hardwareInfo' => {
          'model': 'Pixel Test',
          'soc': 'Tensor G5',
          'abis': ['arm64-v8a'],
          'sdkInt': 37,
          'totalRamMb': 8192.0,
          'availableRamMb': 4096.0,
          'vulkanVersion': '1.3.0',
          'isEmulator': false,
        },
        _ => null,
      };
    });

    final report = await vault.attest();
    expect(report.securityLevel, 'TEE');
    expect(report.hardwareBacked, true);

    final model = await vault.importProprietary(
      uri: 'content://test/model.pmllm',
      passphrase: 'secret',
      policyOverride: AttestationPolicy.standardDevice,
    );
    expect(model.isProprietary, true);
    expect(model.family, ModelFamily.gemma4);
    expect(model.supportsMtp, true);
    final roundTripped = ChatModel.fromJson(model.toJson());
    expect(roundTripped.id, model.id);
    expect(roundTripped.isProprietary, true);

    final handle = await vault.openEphemeral('prop_v1', policyOverride: 'auditOnly');
    expect(handle.fd, 15);
    expect(handle.procPath, '/proc/self/fd/15');
    await vault.closeEphemeral(handle.handleId);
    await vault.removeProprietary('prop_v1');

    final mem = await vault.memoryStats();
    expect(mem?.peakRssMb, 380.2);
    final hw = await vault.hardwareInfo();
    expect(hw?.soc, 'Tensor G5');
    expect(calls, containsAll(['attest', 'importProprietary', 'openEphemeral', 'closeEphemeral', 'removeProprietary']));
  });

  test('ArtifactStore imports custom GGUF models, projectors, drafters, LiteRT LoRAs and proprietary models', () async {
    final root = await Directory.systemTemp.createTemp('custom-artifacts-test');
    addTearDown(() => root.delete(recursive: true));
    final store = ArtifactStore(root);
    addTearDown(store.dispose);

    final modelBytes = _ggufFile(architecture: 'smollm', name: 'SmolLM2 135M');
    final projBytes = _ggufFile(
      architecture: 'clip',
      type: 'mmproj',
      name: 'Gemma Audio Proj',
      hasAudio: true,
    );
    final draftBytes = _ggufFile(architecture: 'smollm', name: 'Smol Drafter');
    final liteLoraBytes = List<int>.filled(64, 7);

    List<int> nextBytes = modelBytes;
    messenger.setMockMethodCallHandler(ArtifactStore.channel, (call) async {
      if (call.method == 'pick') return 'content://provider/item';
      if (call.method == 'copyAdapter') {
        final args = call.arguments as Map;
        await File(args['destination'] as String).writeAsBytes(nextBytes);
        return sha256.convert(nextBytes).toString();
      }
      return null;
    });

    // 1. Custom GGUF model auto-inspects architecture and name.
    final custom = (await store.importCustomModel(
      format: ModelFormat.gguf,
      displayName: '',
    ))!;
    expect(custom.label, 'SmolLM2 135M');
    expect(custom.family, ModelFamily.smollm);
    expect(store.ready(custom), true);
    expect(store.findModel(custom.id)?.label, 'SmolLM2 135M');

    // 2. Custom projector with audio encoder updates audio capability.
    nextBytes = projBytes;
    final withProj = (await store.importCustomProjector(custom))!;
    expect(store.vision(withProj), true);
    expect(store.audio(withProj), true);

    // 3. GGUF Drafter import & removal.
    nextBytes = draftBytes;
    await store.importDrafter(withProj);
    final drafters = await store.drafters(withProj);
    expect(drafters.single.label, 'Smol Drafter');
    expect(store.drafterFile(withProj, drafters.single.id)?.existsSync(), true);
    await store.removeDrafter(withProj, drafters.single.id);
    expect(await store.drafters(withProj), isEmpty);

    // 4. LiteRT-LM LoRA adapter import & removal.
    final lite = catalog.firstWhere((m) => m.id == 'e2bLite');
    nextBytes = liteLoraBytes;
    await store.importAdapter(lite, customLabel: 'Domain LiteRT LoRA');
    final liteAdapters = await store.adapters(lite);
    expect(liteAdapters.single.label, 'Domain LiteRT LoRA');
    await store.removeAdapter(lite, liteAdapters.single.id);
    expect(await store.adapters(lite), isEmpty);

    // 5. Remove custom model cleans up files and list.
    await store.remove(withProj);
    expect(store.findModel(custom.id), isNull);
  });
}
