import 'dart:math' as math;

import 'system_health.dart';

class RuntimeMetrics {
  const RuntimeMetrics({
    this.backend,
    this.inputTokens,
    this.cachedPromptTokens,
    this.outputTokens,
    this.prefillMs,
    this.engineTtftMs,
    this.tokensPerSecond,
    this.speculativeMode,
    this.draftTokens,
    this.acceptedDraftTokens,
    this.loraId,
    this.peakRssMb,
    this.thermalStatus,
    this.batteryTempC,
  });

  final String? backend;
  final int? inputTokens, cachedPromptTokens, outputTokens;
  final double? prefillMs, engineTtftMs, tokensPerSecond;
  final String? speculativeMode;
  final int? draftTokens, acceptedDraftTokens;
  final String? loraId;
  final double? peakRssMb;
  final String? thermalStatus;
  final double? batteryTempC;

  double? get acceptanceRate {
    final drafted = draftTokens;
    final accepted = acceptedDraftTokens;
    if (drafted == null || accepted == null || drafted <= 0) return null;
    return (accepted / drafted) * 100;
  }

  RuntimeMetrics copyWith({
    String? backend,
    int? inputTokens,
    int? cachedPromptTokens,
    int? outputTokens,
    double? prefillMs,
    double? engineTtftMs,
    double? tokensPerSecond,
    String? speculativeMode,
    int? draftTokens,
    int? acceptedDraftTokens,
    String? loraId,
    double? peakRssMb,
    String? thermalStatus,
    double? batteryTempC,
  }) => RuntimeMetrics(
    backend: backend ?? this.backend,
    inputTokens: inputTokens ?? this.inputTokens,
    cachedPromptTokens: cachedPromptTokens ?? this.cachedPromptTokens,
    outputTokens: outputTokens ?? this.outputTokens,
    prefillMs: prefillMs ?? this.prefillMs,
    engineTtftMs: engineTtftMs ?? this.engineTtftMs,
    tokensPerSecond: tokensPerSecond ?? this.tokensPerSecond,
    speculativeMode: speculativeMode ?? this.speculativeMode,
    draftTokens: draftTokens ?? this.draftTokens,
    acceptedDraftTokens: acceptedDraftTokens ?? this.acceptedDraftTokens,
    loraId: loraId ?? this.loraId,
    peakRssMb: peakRssMb ?? this.peakRssMb,
    thermalStatus: thermalStatus ?? this.thermalStatus,
    batteryTempC: batteryTempC ?? this.batteryTempC,
  );
}

abstract interface class MeasuredRuntime {
  RuntimeMetrics? get lastMetrics;
}

class InferenceRun {
  const InferenceRun({
    required this.model,
    required this.engine,
    required this.preferredBackend,
    required this.startedAt,
    required this.status,
    required this.elapsedMs,
    this.ttftMs,
    this.mtpRequested,
    this.speculativeMode,
    this.loraId,
    this.metrics = const RuntimeMetrics(),
    this.healthSamples = const [],
  });

  final String model, engine, preferredBackend, status;
  final DateTime startedAt;
  final double elapsedMs;
  final double? ttftMs;
  final bool? mtpRequested;
  final String? speculativeMode;
  final String? loraId;
  final RuntimeMetrics metrics;
  final List<HealthSample> healthSamples;

  Map<String, Object?> toJson() => {
    'model': model,
    'engine': engine,
    'preferredBackend': preferredBackend,
    'backend': metrics.backend,
    'startedAt': startedAt.toIso8601String(),
    'status': status,
    'elapsedMs': elapsedMs,
    'ttftMs': ttftMs,
    'engineTtftMs': metrics.engineTtftMs,
    'prefillMs': metrics.prefillMs,
    'tokensPerSecond': metrics.tokensPerSecond,
    'inputTokens': metrics.inputTokens,
    'cachedPromptTokens': metrics.cachedPromptTokens,
    'outputTokens': metrics.outputTokens,
    'mtpRequested': mtpRequested,
    'speculativeMode': speculativeMode ?? metrics.speculativeMode,
    'draftTokens': metrics.draftTokens,
    'acceptedDraftTokens': metrics.acceptedDraftTokens,
    'acceptanceRatePct': metrics.acceptanceRate,
    'loraId': loraId ?? metrics.loraId,
    'peakRssMb': metrics.peakRssMb,
    if (metrics.thermalStatus != null) 'thermalStatus': metrics.thermalStatus,
    if (metrics.batteryTempC != null) 'batteryTempC': metrics.batteryTempC,
    if (healthSamples.isNotEmpty)
      'healthSamples': [for (final s in healthSamples) s.toJson()],
  };

  static const csvHeader =
      'started_at,model,engine,preferred_backend,backend,status,elapsed_ms,'
      'ttft_ms,engine_ttft_ms,prefill_ms,tokens_per_second,input_tokens,'
      'cached_prompt_tokens,output_tokens,mtp_requested,speculative_mode,'
      'draft_tokens,accepted_draft_tokens,acceptance_rate_pct,lora_id,peak_rss_mb,'
      'thermal_status,battery_temp_c';

  String toCsvRow() {
    String cell(Object? value) {
      if (value == null) return '';
      var text = value.toString();
      if (text.isNotEmpty &&
          const {'=', '+', '-', '@', '\t', '\r'}.contains(text[0]) &&
          num.tryParse(text) == null) {
        text = "'$text";
      }
      if (text.contains(',') ||
          text.contains('"') ||
          text.contains('\n') ||
          text.contains('\r')) {
        return '"${text.replaceAll('"', '""')}"';
      }
      return text;
    }

    return [
      startedAt.toIso8601String(),
      model,
      engine,
      preferredBackend,
      metrics.backend,
      status,
      elapsedMs.toStringAsFixed(2),
      ttftMs?.toStringAsFixed(2),
      metrics.engineTtftMs?.toStringAsFixed(2),
      metrics.prefillMs?.toStringAsFixed(2),
      metrics.tokensPerSecond?.toStringAsFixed(2),
      metrics.inputTokens,
      metrics.cachedPromptTokens,
      metrics.outputTokens,
      mtpRequested,
      speculativeMode ?? metrics.speculativeMode,
      metrics.draftTokens,
      metrics.acceptedDraftTokens,
      metrics.acceptanceRate?.toStringAsFixed(1),
      loraId ?? metrics.loraId,
      metrics.peakRssMb?.toStringAsFixed(1),
      metrics.thermalStatus,
      metrics.batteryTempC?.toStringAsFixed(1),
    ].map(cell).join(',');
  }
}

enum InferenceMeasure {
  elapsed,
  ttft,
  engineTtft,
  prefill,
  tokensPerSecond,
  input,
  cachedPrompt,
  output,
  acceptanceRate,
  peakRss;

  num? read(InferenceRun run) => switch (this) {
    elapsed => run.elapsedMs,
    ttft => run.ttftMs,
    engineTtft => run.metrics.engineTtftMs,
    prefill => run.metrics.prefillMs,
    tokensPerSecond => run.metrics.tokensPerSecond,
    input => run.metrics.inputTokens,
    cachedPrompt => run.metrics.cachedPromptTokens,
    output => run.metrics.outputTokens,
    acceptanceRate => run.metrics.acceptanceRate,
    peakRss => run.metrics.peakRssMb,
  };
}

class MetricSummary {
  const MetricSummary(
    this.count,
    this.mean,
    this.std,
    this.median,
    this.p90,
    this.p95,
  );
  final int count;
  final double mean, std, median, p90, p95;

  static MetricSummary? of(Iterable<num?> measurements) {
    final values =
        measurements.nonNulls
            .where((value) => value.isFinite && value >= 0)
            .map((value) => value.toDouble())
            .toList()
          ..sort();
    if (values.isEmpty) return null;
    var count = 0;
    var mean = 0.0;
    var squaredDeviation = 0.0;
    for (final value in values) {
      count++;
      final difference = value - mean;
      mean += difference / count;
      squaredDeviation += difference * (value - mean);
    }

    double percentile(double percentile) {
      final index = (count - 1) * percentile;
      final lower = values[index.floor()];
      return lower + (values[index.ceil()] - lower) * (index - index.floor());
    }

    return MetricSummary(
      count,
      mean,
      math.sqrt(math.max(0, squaredDeviation / count)),
      percentile(.5),
      percentile(.9),
      percentile(.95),
    );
  }
}

enum MtpFilter {
  all,
  enabled,
  disabled;

  bool includes(InferenceRun run) {
    final active =
        run.mtpRequested ??
        switch (run.speculativeMode ?? run.metrics.speculativeMode) {
          null || '' || 'off' => null,
          _ => true,
        };
    return switch (this) {
      all => true,
      enabled => active == true,
      disabled => run.mtpRequested == false ||
          (run.mtpRequested == null &&
              (run.speculativeMode ?? run.metrics.speculativeMode) == 'off'),
    };
  }
}

enum StatsGroup {
  overall,
  model,
  engine,
  backend;

  Map<String, List<InferenceRun>> group(Iterable<InferenceRun> runs) {
    final groups = <String, List<InferenceRun>>{};
    for (final run in runs) {
      if (run.status != 'complete') continue;
      final name = switch (this) {
        overall => '',
        model => run.model,
        engine => run.engine,
        backend => run.metrics.backend ?? '',
      };
      (groups[name] ??= []).add(run);
    }
    return groups;
  }
}
