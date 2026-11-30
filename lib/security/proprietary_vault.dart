import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';

import '../application/app_problem.dart';
import '../data/catalog.dart';

/// Attestation enforcement policy applied ONLY to proprietary sideloaded models.
enum AttestationPolicy {
  /// Requires hardware-backed TEE/StrongBox keystore attestation, locked
  /// verified boot, non-debuggable build, and matching signing certificate.
  strictHardware('strictHardware'),

  /// Requires Android Keystore device binding, valid ECDSA manifest signature,
  /// and chunk integrity checks. Flags software/emulator posture in reports.
  standardDevice('standardDevice'),

  /// Verifies manifest signature and integrity and records full attestation
  /// posture without blocking evaluation on emulators or dev builds.
  auditOnly('auditOnly');

  const AttestationPolicy(this.wireValue);
  final String wireValue;

  static AttestationPolicy fromWire(String? raw) => values.firstWhere(
    (value) => value.wireValue == raw,
    orElse: () => AttestationPolicy.standardDevice,
  );
}

/// Hardware & app integrity attestation snapshot collected via Android Keystore.
class AttestationReport {
  const AttestationReport({
    required this.securityLevel,
    required this.verifiedBootState,
    required this.deviceLocked,
    required this.isDebuggable,
    required this.isEmulator,
    required this.rootIndicators,
    required this.appSigningCertSha256,
    required this.certificateChainLength,
    required this.leafCertSha256,
    required this.challengeNonce,
    required this.hardwareBacked,
    required this.timestampMs,
  });

  final String securityLevel;
  final String verifiedBootState;
  final bool deviceLocked;
  final bool isDebuggable;
  final bool isEmulator;
  final List<String> rootIndicators;
  final String appSigningCertSha256;
  final int certificateChainLength;
  final String leafCertSha256;
  final String challengeNonce;
  final bool hardwareBacked;
  final int timestampMs;

  bool satisfies(AttestationPolicy policy, {String? expectedSigningCert}) {
    if (expectedSigningCert != null &&
        expectedSigningCert.isNotEmpty &&
        expectedSigningCert.toLowerCase() !=
            appSigningCertSha256.toLowerCase()) {
      return false;
    }
    return switch (policy) {
      AttestationPolicy.auditOnly => true,
      AttestationPolicy.standardDevice =>
        rootIndicators.isEmpty && certificateChainLength > 0,
      AttestationPolicy.strictHardware =>
        hardwareBacked &&
            deviceLocked &&
            verifiedBootState == 'VERIFIED' &&
            !isDebuggable &&
            !isEmulator &&
            rootIndicators.isEmpty &&
            certificateChainLength >= 2,
    };
  }

  List<String> violationsFor(
    AttestationPolicy policy, {
    String? expectedSigningCert,
  }) {
    final reasons = <String>[];
    if (expectedSigningCert != null &&
        expectedSigningCert.isNotEmpty &&
        expectedSigningCert.toLowerCase() !=
            appSigningCertSha256.toLowerCase()) {
      reasons.add('Signing certificate mismatch');
    }
    if (policy == AttestationPolicy.auditOnly) return reasons;
    if (rootIndicators.isNotEmpty) {
      reasons.add('Root indicators detected: ${rootIndicators.join(', ')}');
    }
    if (certificateChainLength <= 0) {
      reasons.add('No Android Keystore attestation chain available');
    }
    if (policy == AttestationPolicy.strictHardware) {
      if (!hardwareBacked) {
        reasons.add('Keystore security level is $securityLevel (need TEE/StrongBox)');
      }
      if (!deviceLocked || verifiedBootState != 'VERIFIED') {
        reasons.add(
          'Verified boot is $verifiedBootState (locked=$deviceLocked)',
        );
      }
      if (isDebuggable) reasons.add('Application is debuggable');
      if (isEmulator) reasons.add('Running inside an emulator');
    }
    return reasons;
  }

  factory AttestationReport.fromMap(Map<Object?, Object?> raw) =>
      AttestationReport(
        securityLevel: (raw['securityLevel'] as String?) ?? 'UNAVAILABLE',
        verifiedBootState: (raw['verifiedBootState'] as String?) ?? 'UNKNOWN',
        deviceLocked: raw['deviceLocked'] == true,
        isDebuggable: raw['isDebuggable'] == true,
        isEmulator: raw['isEmulator'] == true,
        rootIndicators: ((raw['rootIndicators'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(),
        appSigningCertSha256: (raw['appSigningCertSha256'] as String?) ?? '',
        certificateChainLength:
            (raw['certificateChainLength'] as num?)?.toInt() ?? 0,
        leafCertSha256: (raw['leafCertSha256'] as String?) ?? '',
        challengeNonce: (raw['challengeNonce'] as String?) ?? '',
        hardwareBacked: raw['hardwareBacked'] == true,
        timestampMs:
            (raw['timestampMs'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch,
      );

  Map<String, Object?> toJson() => {
    'securityLevel': securityLevel,
    'verifiedBootState': verifiedBootState,
    'deviceLocked': deviceLocked,
    'isDebuggable': isDebuggable,
    'isEmulator': isEmulator,
    'rootIndicators': rootIndicators,
    'appSigningCertSha256': appSigningCertSha256,
    'certificateChainLength': certificateChainLength,
    'leafCertSha256': leafCertSha256,
    'challengeNonce': challengeNonce,
    'hardwareBacked': hardwareBacked,
    'timestampMs': timestampMs,
  };
}

/// Ephemeral unlinked FD handle returned when decrypting a proprietary model
/// into RAM/tmpfs for zero-plaintext-on-disk inference.
class EphemeralModelHandle {
  const EphemeralModelHandle({
    required this.handleId,
    required this.fd,
    required this.procPath,
    required this.size,
    required this.attestation,
    this.decryptMs,
  });

  final String handleId;
  final int fd;
  final String procPath;
  final int size;
  final AttestationReport attestation;
  final double? decryptMs;
}

/// Live process memory, thermal posture, and host hardware capabilities reported by Android.
class DeviceMemoryStats {
  const DeviceMemoryStats({
    required this.rssMb,
    required this.peakRssMb,
    required this.availableRamMb,
    required this.totalRamMb,
    this.thermalStatus,
    this.batteryTempC,
  });

  final double rssMb;
  final double peakRssMb;
  final double availableRamMb;
  final double totalRamMb;
  final String? thermalStatus;
  final double? batteryTempC;
}

class DeviceHardwareInfo {
  const DeviceHardwareInfo({
    required this.model,
    required this.soc,
    required this.abis,
    required this.sdkInt,
    required this.totalRamMb,
    required this.availableRamMb,
    required this.vulkanVersion,
    required this.isEmulator,
    this.cpuCores = 0,
    this.thermalStatus,
    this.batteryTempC,
  });

  final String model;
  final String soc;
  final List<String> abis;
  final int sdkInt;
  final int cpuCores;
  final double totalRamMb;
  final double availableRamMb;
  final String vulkanVersion;
  final bool isEmulator;
  final String? thermalStatus;
  final double? batteryTempC;

  factory DeviceHardwareInfo.fromMap(Map<Object?, Object?> raw) =>
      DeviceHardwareInfo(
        model: (raw['model'] as String?) ?? 'Unknown',
        soc: (raw['soc'] as String?) ?? 'Unknown',
        abis: ((raw['abis'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(),
        sdkInt: (raw['sdkInt'] as num?)?.toInt() ?? 0,
        cpuCores: (raw['cpuCores'] as num?)?.toInt() ?? 0,
        totalRamMb: (raw['totalRamMb'] as num?)?.toDouble() ?? 0,
        availableRamMb: (raw['availableRamMb'] as num?)?.toDouble() ?? 0,
        vulkanVersion: (raw['vulkanVersion'] as String?) ?? 'Unavailable',
        isEmulator: raw['isEmulator'] == true,
        thermalStatus: raw['thermalStatus'] as String?,
        batteryTempC: (raw['batteryTempC'] as num?)?.toDouble(),
      );
}

/// Manages hardware-backed attestation, obfuscated `.pmllm` vault imports,
/// ephemeral zero-plaintext-on-disk FD opens, and process memory diagnostics.
class ProprietaryVaultService {
  const ProprietaryVaultService({MethodChannel? channel})
    : _channel = channel ?? defaultChannel;

  static const defaultChannel = MethodChannel('pocket/vault');
  final MethodChannel _channel;

  static String generateNonce() {
    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256));
    return base64UrlEncode(bytes);
  }

  Future<AttestationReport> attest({String? challengeNonce}) async {
    final nonce = challengeNonce ?? generateNonce();
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>('attest', {
        'nonce': nonce,
      });
      if (raw == null) {
        throw const AppProblem(
          Problem.attestationFailed,
          'Empty attestation response',
        );
      }
      return AttestationReport.fromMap(raw);
    } on PlatformException catch (error) {
      throw AppProblem(
        Problem.attestationFailed,
        error.message ?? error.code,
      );
    }
  }

  /// Imports a signed, obfuscated `.pmllm` proprietary model container,
  /// verifies its publisher signature & attestation policy, and re-wraps its
  /// DEK inside Android Keystore hardware-bound storage.
  Future<ChatModel> importProprietary({
    required String uri,
    String? passphrase,
    AttestationPolicy? policyOverride,
  }) async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'importProprietary',
        {
          'uri': uri,
          if (passphrase != null && passphrase.isNotEmpty)
            'passphrase': passphrase,
          if (policyOverride != null) 'policyOverride': policyOverride.wireValue,
        },
      );
      if (raw == null) {
        throw const AppProblem(Problem.proprietaryInvalid);
      }
      final id = raw['id'] as String;
      final label = (raw['label'] as String?) ?? id;
      final formatName = (raw['format'] as String?) ?? 'gguf';
      final familyName = (raw['family'] as String?) ?? 'general';
      final vaultFile = raw['vaultFile'] as String;
      final sha = (raw['plainSha256'] as String?) ?? '';
      final size = (raw['plainBytes'] as num?)?.toInt() ?? 0;
      final policy = (raw['policy'] as String?) ?? 'standardDevice';
      final format =
          ModelFormat.values.asNameMap()[formatName] ?? ModelFormat.gguf;
      final family = ModelFamily.fromArchitecture(familyName);
      return ChatModel(
        id,
        label,
        Artifact(vaultFile, sha, size),
        family: family,
        format: format,
        embeddedVision: raw['embeddedVision'] == true,
        embeddedAudio: raw['embeddedAudio'] == true,
        supportsMtp: raw['supportsMtp'] == true,
        isCustom: true,
        isProprietary: true,
        edition: 'Proprietary Vault · $policy',
        proprietaryPolicy: policy,
      );
    } on PlatformException catch (error) {
      final code = Problem.fromCode(error.code) ?? Problem.proprietaryInvalid;
      throw AppProblem(code, error.message);
    }
  }

  /// Verifies live attestation + manifest signature and decrypts/de-obfuscates
  /// the proprietary model directly into an unlinked anonymous FD (`memfd_create`
  /// or unlinked O_TMPFILE) so no plaintext weights ever persist on disk.
  Future<EphemeralModelHandle> openEphemeral(
    String modelId, {
    String? policyOverride,
  }) async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'openEphemeral',
        {
          'modelId': modelId,
          'nonce': generateNonce(),
          'policyOverride': ?policyOverride,
        },
      );
      if (raw == null) {
        throw const AppProblem(Problem.proprietaryInvalid);
      }
      return EphemeralModelHandle(
        handleId: raw['handleId'] as String,
        fd: (raw['fd'] as num).toInt(),
        procPath: raw['procPath'] as String,
        size: (raw['size'] as num).toInt(),
        decryptMs: (raw['decryptMs'] as num?)?.toDouble(),
        attestation: AttestationReport.fromMap(
          (raw['attestation'] as Map<Object?, Object?>?) ?? const {},
        ),
      );
    } on PlatformException catch (error) {
      final code = Problem.fromCode(error.code) ?? Problem.attestationFailed;
      throw AppProblem(code, error.message);
    }
  }

  Future<void> closeEphemeral(String handleId) async {
    try {
      await _channel.invokeMethod<void>('closeEphemeral', {
        'handleId': handleId,
      });
    } on PlatformException {
      // Best-effort cleanup on unload.
    } on MissingPluginException {
      // Unit-test or unsupported host.
    }
  }

  Future<void> removeProprietary(String modelId) async {
    try {
      await _channel.invokeMethod<void>('removeProprietary', {
        'modelId': modelId,
      });
    } on MissingPluginException {
      // Unit-test or unsupported host.
    }
  }

  Future<DeviceMemoryStats?> memoryStats() async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'memoryStats',
      );
      if (raw == null) return null;
      return DeviceMemoryStats(
        rssMb: (raw['rssMb'] as num?)?.toDouble() ?? 0,
        peakRssMb: (raw['peakRssMb'] as num?)?.toDouble() ?? 0,
        availableRamMb: (raw['availableRamMb'] as num?)?.toDouble() ?? 0,
        totalRamMb: (raw['totalRamMb'] as num?)?.toDouble() ?? 0,
        thermalStatus: raw['thermalStatus'] as String?,
        batteryTempC: (raw['batteryTempC'] as num?)?.toDouble(),
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<DeviceHardwareInfo?> hardwareInfo() async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'hardwareInfo',
      );
      if (raw == null) return null;
      return DeviceHardwareInfo.fromMap(raw);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
