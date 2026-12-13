import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';

import '../application/app_log.dart';

/// A single lightweight point-in-time system health reading captured during
/// inference without triggering UI redraws.
class HealthSample {
  const HealthSample({
    required this.tMs,
    required this.appRssMb,
    this.peakRssMb,
    this.deviceUsedRamMb,
    this.deviceAvailRamMb,
    this.deviceTotalRamMb,
    this.cpuPercent,
    this.gpuPercent,
    this.tpuPercent,
    this.isGooglePixel = false,
    this.pixelTpuDetected = false,
    this.thermalStatus,
    this.batteryTempC,
  });

  final int tMs;
  final double appRssMb;
  final double? peakRssMb;
  final double? deviceUsedRamMb;
  final double? deviceAvailRamMb;
  final double? deviceTotalRamMb;
  final double? cpuPercent;
  final double? gpuPercent;
  final double? tpuPercent;
  final bool isGooglePixel;
  final bool pixelTpuDetected;
  final String? thermalStatus;
  final double? batteryTempC;

  Map<String, Object?> toJson() => {
    't': tMs,
    'rss': _round1(appRssMb),
    if (peakRssMb != null) 'prss': _round1(peakRssMb!),
    if (deviceUsedRamMb != null) 'used': _round1(deviceUsedRamMb!),
    if (deviceAvailRamMb != null) 'avail': _round1(deviceAvailRamMb!),
    if (deviceTotalRamMb != null) 'tot': _round1(deviceTotalRamMb!),
    if (cpuPercent != null) 'cpu': _round1(cpuPercent!),
    if (gpuPercent != null) 'gpu': _round1(gpuPercent!),
    if (tpuPercent != null) 'tpu': _round1(tpuPercent!),
    if (isGooglePixel) 'px': true,
    if (pixelTpuDetected) 'tpuDet': true,
    if (thermalStatus != null) 'th': thermalStatus,
    if (batteryTempC != null) 'temp': _round1(batteryTempC!),
  };

  factory HealthSample.fromJson(Map<String, dynamic> json) => HealthSample(
    tMs: (json['t'] as num?)?.toInt() ?? 0,
    appRssMb: (json['rss'] as num?)?.toDouble() ?? 0,
    peakRssMb: (json['prss'] as num?)?.toDouble(),
    deviceUsedRamMb: (json['used'] as num?)?.toDouble(),
    deviceAvailRamMb: (json['avail'] as num?)?.toDouble(),
    deviceTotalRamMb: (json['tot'] as num?)?.toDouble(),
    cpuPercent: (json['cpu'] as num?)?.toDouble(),
    gpuPercent: (json['gpu'] as num?)?.toDouble(),
    tpuPercent: (json['tpu'] as num?)?.toDouble(),
    isGooglePixel: json['px'] == true,
    pixelTpuDetected: json['tpuDet'] == true,
    thermalStatus: json['th'] as String?,
    batteryTempC: (json['temp'] as num?)?.toDouble(),
  );

  static double _round1(double v) => (v * 10).roundToDouble() / 10;

  static String encodeList(List<HealthSample> samples) =>
      jsonEncode([for (final s in samples) s.toJson()]);

  static List<HealthSample> decodeList(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final entry in decoded)
          if (entry is Map)
            HealthSample.fromJson(Map<String, dynamic>.from(entry)),
      ];
    } catch (error, stack) {
      appLog('health', 'HealthSample.decodeList failed', error: error, stackTrace: stack);
      return const [];
    }
  }
}

/// Summary aggregates over a sequence of [HealthSample]s.
class HealthSummary {
  const HealthSummary({
    required this.sampleCount,
    required this.durationMs,
    required this.peakAppRssMb,
    required this.avgAppRssMb,
    this.minDeviceAvailRamMb,
    this.deviceTotalRamMb,
    this.avgCpuPercent,
    this.peakCpuPercent,
    this.avgGpuPercent,
    this.peakGpuPercent,
    this.avgTpuPercent,
    this.peakTpuPercent,
    this.peakTempC,
    this.lastThermalStatus,
    this.isGooglePixel = false,
    this.pixelTpuDetected = false,
  });

  final int sampleCount;
  final int durationMs;
  final double peakAppRssMb;
  final double avgAppRssMb;
  final double? minDeviceAvailRamMb;
  final double? deviceTotalRamMb;
  final double? avgCpuPercent;
  final double? peakCpuPercent;
  final double? avgGpuPercent;
  final double? peakGpuPercent;
  final double? avgTpuPercent;
  final double? peakTpuPercent;
  final double? peakTempC;
  final String? lastThermalStatus;
  final bool isGooglePixel;
  final bool pixelTpuDetected;

  bool get hasGpu => peakGpuPercent != null;
  bool get hasTpu => peakTpuPercent != null;

  static HealthSummary? of(List<HealthSample> samples) {
    if (samples.isEmpty) return null;
    var peakRss = 0.0;
    var sumRss = 0.0;
    double? minAvail;
    double? totalRam;
    var cpuSum = 0.0, cpuCount = 0;
    double? cpuPeak;
    var gpuSum = 0.0, gpuCount = 0;
    double? gpuPeak;
    var tpuSum = 0.0, tpuCount = 0;
    double? tpuPeak;
    double? peakTemp;
    String? lastThermal;
    var pixel = false;
    var tpuDet = false;

    for (final s in samples) {
      if (s.appRssMb > peakRss) peakRss = s.appRssMb;
      sumRss += s.appRssMb;
      if (s.deviceAvailRamMb != null) {
        minAvail = minAvail == null
            ? s.deviceAvailRamMb!
            : math.min(minAvail, s.deviceAvailRamMb!);
      }
      if (s.deviceTotalRamMb != null && s.deviceTotalRamMb! > 0) {
        totalRam = s.deviceTotalRamMb;
      }
      if (s.cpuPercent != null) {
        cpuSum += s.cpuPercent!;
        cpuCount++;
        cpuPeak = cpuPeak == null
            ? s.cpuPercent!
            : math.max(cpuPeak, s.cpuPercent!);
      }
      if (s.gpuPercent != null) {
        gpuSum += s.gpuPercent!;
        gpuCount++;
        gpuPeak = gpuPeak == null
            ? s.gpuPercent!
            : math.max(gpuPeak, s.gpuPercent!);
      }
      if (s.tpuPercent != null) {
        tpuSum += s.tpuPercent!;
        tpuCount++;
        tpuPeak = tpuPeak == null
            ? s.tpuPercent!
            : math.max(tpuPeak, s.tpuPercent!);
      }
      if (s.batteryTempC != null) {
        peakTemp = peakTemp == null
            ? s.batteryTempC!
            : math.max(peakTemp, s.batteryTempC!);
      }
      if (s.thermalStatus != null) lastThermal = s.thermalStatus;
      if (s.isGooglePixel) pixel = true;
      if (s.pixelTpuDetected) tpuDet = true;
    }

    final durationMs = math.max(0, samples.last.tMs - samples.first.tMs);
    return HealthSummary(
      sampleCount: samples.length,
      durationMs: durationMs,
      peakAppRssMb: peakRss,
      avgAppRssMb: sumRss / samples.length,
      minDeviceAvailRamMb: minAvail,
      deviceTotalRamMb: totalRam,
      avgCpuPercent: cpuCount > 0 ? cpuSum / cpuCount : null,
      peakCpuPercent: cpuPeak,
      avgGpuPercent: gpuCount > 0 ? gpuSum / gpuCount : null,
      peakGpuPercent: gpuPeak,
      avgTpuPercent: tpuCount > 0 ? tpuSum / tpuCount : null,
      peakTpuPercent: tpuPeak,
      peakTempC: peakTemp,
      lastThermalStatus: lastThermal,
      isGooglePixel: pixel,
      pixelTpuDetected: tpuDet,
    );
  }
}

typedef HealthProbe = Future<Map<Object?, Object?>?> Function();

/// Lightweight background recorder that captures [HealthSample]s periodically
/// ONLY during active inference turns, performing zero UI updates while running.
class SystemHealthService {
  const SystemHealthService({
    this.interval = const Duration(milliseconds: 500),
    this.maxSamples = 600,
    this.probe,
    this.resetBaseline,
  });

  static const channel = MethodChannel('pocket/health');
  final Duration interval;
  final int maxSamples;
  final HealthProbe? probe;
  final Future<void> Function()? resetBaseline;

  Future<HealthSample?> snapshot({int tMs = 0}) async {
    Map<Object?, Object?>? raw;
    try {
      raw = probe != null
          ? await probe!()
          : await channel.invokeMethod<Map<Object?, Object?>>('sample');
    } on MissingPluginException {
      raw = null;
    } catch (error, stack) {
      appLog('health', 'Health snapshot failed', error: error, stackTrace: stack);
      raw = null;
    }
    if (raw == null) {
      final rssMb = ProcessInfo.currentRss / (1024 * 1024);
      return HealthSample(
        tMs: tMs,
        appRssMb: rssMb,
        peakRssMb: rssMb,
      );
    }
    return HealthSample(
      tMs: tMs,
      appRssMb: (raw['appRssMb'] as num?)?.toDouble() ?? 0,
      peakRssMb: (raw['peakRssMb'] as num?)?.toDouble(),
      deviceUsedRamMb: (raw['deviceUsedRamMb'] as num?)?.toDouble(),
      deviceAvailRamMb: (raw['deviceAvailRamMb'] as num?)?.toDouble(),
      deviceTotalRamMb: (raw['deviceTotalRamMb'] as num?)?.toDouble(),
      cpuPercent: (raw['cpuPercent'] as num?)?.toDouble(),
      gpuPercent: (raw['gpuPercent'] as num?)?.toDouble(),
      tpuPercent: (raw['tpuPercent'] as num?)?.toDouble(),
      isGooglePixel: raw['isGooglePixel'] == true,
      pixelTpuDetected: raw['pixelTpuDetected'] == true,
      thermalStatus: raw['thermalStatus'] as String?,
      batteryTempC: (raw['batteryTempC'] as num?)?.toDouble(),
    );
  }

  Future<SystemHealthSession> startSession() async {
    try {
      if (resetBaseline != null) {
        await resetBaseline!();
      } else {
        await channel.invokeMethod<void>('resetBaseline');
      }
    } on MissingPluginException {
      // Host / non-Android fallback.
    } catch (error, stack) {
      appLog('health', 'resetBaseline failed', error: error, stackTrace: stack);
    }
    final session = SystemHealthSession._(this);
    await session._start();
    return session;
  }
}

class SystemHealthSession {
  SystemHealthSession._(this._service);

  final SystemHealthService _service;
  final Stopwatch _watch = Stopwatch();
  final List<HealthSample> _samples = [];
  Timer? _timer;
  Future<void>? _activeCollect;
  Future<List<HealthSample>>? _finishFuture;
  bool _inFlight = false;
  bool _stopped = false;

  Future<void> _start() async {
    _watch.start();
    await _collect();
    if (_stopped) return;
    _timer = Timer.periodic(_service.interval, (_) {
      unawaited(_collect());
    });
  }

  Future<void> _collect() {
    if (_stopped || _inFlight || _samples.length >= _service.maxSamples) {
      return Future<void>.value();
    }
    _inFlight = true;
    final future = () async {
      try {
        final sample = await _service.snapshot(tMs: _watch.elapsedMilliseconds);
        if (sample != null && !_stopped) {
          _samples.add(sample);
        }
      } finally {
        _inFlight = false;
        _activeCollect = null;
      }
    }();
    _activeCollect = future;
    return future;
  }

  Future<List<HealthSample>> finish() {
    if (_finishFuture != null) return _finishFuture!;
    _finishFuture = _doFinish();
    return _finishFuture!;
  }

  Future<List<HealthSample>> _doFinish() async {
    _timer?.cancel();
    _timer = null;
    // Wait for any in-flight sample so we never drop the final peak reading.
    final pending = _activeCollect;
    if (pending != null) {
      await pending;
    } else if (_samples.length < _service.maxSamples) {
      final finalSample = await _service.snapshot(
        tMs: _watch.elapsedMilliseconds,
      );
      if (finalSample != null) {
        _samples.add(finalSample);
      }
    }
    _stopped = true;
    _watch.stop();
    return List.unmodifiable(_samples);
  }
}
