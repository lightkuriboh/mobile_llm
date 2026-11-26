import 'dart:math' as math;

class RuntimeMetrics {
  const RuntimeMetrics({
    this.backend,
    this.inputTokens,
    this.outputTokens,
    this.prefillMs,
    this.engineTtftMs,
    this.tokensPerSecond,
  });

  final String? backend;
  final int? inputTokens, outputTokens;
  final double? prefillMs, engineTtftMs, tokensPerSecond;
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
    this.metrics = const RuntimeMetrics(),
  });

  final String model, engine, preferredBackend, status;
  final DateTime startedAt;
  final double elapsedMs;
  final double? ttftMs;
  final bool? mtpRequested;
  final RuntimeMetrics metrics;
}

enum InferenceMeasure {
  elapsed,
  ttft,
  engineTtft,
  prefill,
  tokensPerSecond,
  input,
  output;

  num? read(InferenceRun run) => switch (this) {
    elapsed => run.elapsedMs,
    ttft => run.ttftMs,
    engineTtft => run.metrics.engineTtftMs,
    prefill => run.metrics.prefillMs,
    tokensPerSecond => run.metrics.tokensPerSecond,
    input => run.metrics.inputTokens,
    output => run.metrics.outputTokens,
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

  bool includes(InferenceRun run) => switch (this) {
    all => true,
    enabled => run.mtpRequested == true,
    disabled => run.mtpRequested == false,
  };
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
