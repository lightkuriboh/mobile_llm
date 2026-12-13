import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../application/app_log.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../inference/system_health.dart';
import '../l10n/app_localizations.dart';
import 'localized_problem.dart';

/// Post-inference system health overtime visualizer.
///
/// Renders RAM occupied, Device RAM left, and CPU / GPU / Google Pixel TPU
/// utilization curves from recorded history data (never running heavy charts
/// during active generation).
class SystemHealthView extends StatefulWidget {
  const SystemHealthView.forChat({
    super.key,
    required this.store,
    required this.chatId,
    required this.title,
    this.models = catalog,
  }) : initialTurns = null;

  const SystemHealthView.forTurns({
    super.key,
    required List<ChatHealthTurn> turns,
    required this.title,
    this.models = catalog,
  }) : store = null,
       chatId = null,
       initialTurns = turns;

  final ChatStore? store;
  final int? chatId;
  final List<ChatHealthTurn>? initialTurns;
  final String title;
  final List<ChatModel> models;

  @override
  State<SystemHealthView> createState() => _SystemHealthViewState();
}

class _SystemHealthViewState extends State<SystemHealthView> {
  late final Future<List<ChatHealthTurn>> _turnsFuture =
      widget.initialTurns != null
      ? Future.value(widget.initialTurns)
      : widget.store!.chatHealthHistory(widget.chatId!);

  /// `null` means combined timeline across all turns in this chat.
  int? _selectedTurnIndex;
  List<ChatHealthTurn>? _cachedTurnsSource;
  int? _cachedTurnSelection;
  ({
    List<HealthSample> samples,
    List<HealthSample?> segmented,
    HealthSummary? summary,
    double ramMax,
  })? _cachedDerived;

  String _modelLabel(String id) =>
      widget.models.where((m) => m.id == id).firstOrNull?.label ?? id;

  ({
    List<HealthSample> samples,
    List<HealthSample?> segmented,
    HealthSummary? summary,
    double ramMax,
  }) _derive(List<ChatHealthTurn> turns) {
    if (identical(_cachedTurnsSource, turns) &&
        _cachedTurnSelection == _selectedTurnIndex &&
        _cachedDerived != null) {
      return _cachedDerived!;
    }
    final samples = <HealthSample>[];
    final segmented = <HealthSample?>[];
    if (_selectedTurnIndex != null &&
        _selectedTurnIndex! >= 0 &&
        _selectedTurnIndex! < turns.length) {
      final list = turns[_selectedTurnIndex!].run.healthSamples;
      samples.addAll(list);
      segmented.addAll(list);
    } else {
      var offsetMs = 0;
      for (final turn in turns) {
        final list = turn.run.healthSamples;
        if (list.isEmpty) continue;
        if (segmented.isNotEmpty) {
          // Break polyline segments between separate turns rather than drawing
          // an artificial bridge across idle gaps.
          segmented.add(null);
        }
        for (final s in list) {
          final shifted = HealthSample(
            tMs: offsetMs + s.tMs,
            appRssMb: s.appRssMb,
            peakRssMb: s.peakRssMb,
            deviceUsedRamMb: s.deviceUsedRamMb,
            deviceAvailRamMb: s.deviceAvailRamMb,
            deviceTotalRamMb: s.deviceTotalRamMb,
            cpuPercent: s.cpuPercent,
            gpuPercent: s.gpuPercent,
            tpuPercent: s.tpuPercent,
            isGooglePixel: s.isGooglePixel,
            pixelTpuDetected: s.pixelTpuDetected,
            thermalStatus: s.thermalStatus,
            batteryTempC: s.batteryTempC,
          );
          samples.add(shifted);
          segmented.add(shifted);
        }
        offsetMs += math.max(list.last.tMs, 500) + 500;
      }
    }
    final summary = HealthSummary.of(samples);
    final ramMax = summary == null
        ? 100.0
        : math.max(
            summary.deviceTotalRamMb ?? 0,
            math.max(
              summary.peakAppRssMb * 1.2,
              samples
                      .map((s) => s.deviceAvailRamMb ?? 0)
                      .fold<double>(0, math.max) *
                  1.15,
            ),
          );
    _cachedTurnsSource = turns;
    _cachedTurnSelection = _selectedTurnIndex;
    return _cachedDerived = (
      samples: samples,
      segmented: segmented,
      summary: summary,
      ramMax: math.max(ramMax, 100.0),
    );
  }

  Future<void> _copyJson(List<ChatHealthTurn> turns) async {
    final payload = [
      for (final t in turns)
        {
          'turnId': t.turnId,
          'question': t.question,
          'model': t.run.model,
          'engine': t.run.engine,
          'backend': t.run.metrics.backend,
          'elapsedMs': t.run.elapsedMs,
          'tokensPerSecond': t.run.metrics.tokensPerSecond,
          'samples': [for (final s in t.run.healthSamples) s.toJson()],
        },
    ];
    await Clipboard.setData(
      ClipboardData(text: const JsonEncoder.withIndent('  ').convert(payload)),
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).copiedReport)),
      );
    }
  }

  String _fmtRam(double? mb) {
    if (mb == null) return '—';
    return mb >= 1024
        ? '${(mb / 1024).toStringAsFixed(2)} GB'
        : '${mb.toStringAsFixed(0)} MB';
  }

  String _fmtPct(double? value) =>
      value == null ? 'N/A' : '${value.toStringAsFixed(1)}%';

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(strings.systemHealth),
        actions: [
          FutureBuilder<List<ChatHealthTurn>>(
            future: _turnsFuture,
            builder: (context, snap) {
              final data = snap.data
                  ?.where((t) => t.run.healthSamples.isNotEmpty)
                  .toList();
              if (data == null || data.isEmpty) return const SizedBox.shrink();
              return IconButton(
                tooltip: strings.exportJson,
                icon: const Icon(Icons.copy_outlined),
                onPressed: () => _copyJson(data),
              );
            },
          ),
        ],
      ),
      body: FutureBuilder<List<ChatHealthTurn>>(
        future: _turnsFuture,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            appLog(
              'health_view',
              'Failed loading system health history',
              error: snapshot.error,
              stackTrace: snapshot.stackTrace,
            );
            return Center(
              child: Text(localizedException(strings, snapshot.error!)),
            );
          }
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final turns = snapshot.requireData
              .where((t) => t.run.healthSamples.isNotEmpty)
              .toList();
          if (turns.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  strings.noHealthData,
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }
          final derived = _derive(turns);
          final samples = derived.samples;
          final segmented = derived.segmented;
          final summary = derived.summary;
          if (summary == null) {
            return Center(child: Text(strings.noHealthData));
          }
          final showPixelTpu =
              summary.isGooglePixel ||
              summary.pixelTpuDetected ||
              summary.hasTpu;
          final selectedTurn = turns.length == 1
              ? turns.single
              : (_selectedTurnIndex != null &&
                      _selectedTurnIndex! < turns.length
                  ? turns[_selectedTurnIndex!]
                  : null);

          final ramMax = derived.ramMax;

          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                widget.title,
                style: Theme.of(context).textTheme.titleMedium,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 8),
              if (turns.length > 1)
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: Text(strings.allTurns),
                          selected: _selectedTurnIndex == null,
                          onSelected: (_) =>
                              setState(() => _selectedTurnIndex = null),
                        ),
                      ),
                      for (var i = 0; i < turns.length; i++)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(strings.turnLabel(i + 1)),
                            selected: _selectedTurnIndex == i,
                            onSelected: (_) =>
                                setState(() => _selectedTurnIndex = i),
                          ),
                        ),
                    ],
                  ),
                ),
              if (selectedTurn != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    [
                      _modelLabel(selectedTurn.run.model),
                      if (selectedTurn.run.metrics.backend != null)
                        selectedTurn.run.metrics.backend!.toUpperCase(),
                      if (selectedTurn.run.metrics.tokensPerSecond != null)
                        '${selectedTurn.run.metrics.tokensPerSecond!.toStringAsFixed(1)} tok/s',
                      '${(selectedTurn.run.elapsedMs / 1000).toStringAsFixed(1)} s',
                    ].join(' · '),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              LayoutBuilder(
                builder: (context, constraints) {
                  final tileWidth = constraints.maxWidth >= 340
                      ? math.min(180.0, (constraints.maxWidth - 8) / 2)
                      : constraints.maxWidth;
                  return Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _MetricTile(
                        width: tileWidth,
                        label: strings.appRamUsed,
                        value: _fmtRam(summary.peakAppRssMb),
                        detail: 'Avg ${_fmtRam(summary.avgAppRssMb)}',
                        accent: colors.primary,
                      ),
                      _MetricTile(
                        width: tileWidth,
                        label: strings.deviceRamFree,
                        value: _fmtRam(summary.minDeviceAvailRamMb),
                        detail: summary.deviceTotalRamMb != null
                            ? 'Total ${_fmtRam(summary.deviceTotalRamMb)}'
                            : '—',
                        accent: Colors.blue,
                      ),
                      _MetricTile(
                        width: tileWidth,
                        label: 'CPU',
                        value: _fmtPct(summary.peakCpuPercent),
                        detail: 'Avg ${_fmtPct(summary.avgCpuPercent)}',
                        accent: Colors.teal,
                      ),
                      _MetricTile(
                        width: tileWidth,
                        label: 'GPU',
                        value: _fmtPct(summary.peakGpuPercent),
                        detail: summary.hasGpu
                            ? 'Avg ${_fmtPct(summary.avgGpuPercent)}'
                            : strings.unavailableMetric,
                        accent: Colors.deepPurple,
                      ),
                      if (showPixelTpu)
                        _MetricTile(
                          width: tileWidth,
                          label: strings.pixelTpuLabel,
                          value: _fmtPct(summary.peakTpuPercent),
                          detail: summary.hasTpu
                              ? 'Avg ${_fmtPct(summary.avgTpuPercent)}'
                              : strings.unavailableMetric,
                          accent: Colors.deepOrange,
                        ),
                      if (summary.peakTempC != null ||
                          summary.lastThermalStatus != null)
                        _MetricTile(
                          width: tileWidth,
                          label: 'Thermal',
                          value: summary.peakTempC != null
                              ? '${summary.peakTempC!.toStringAsFixed(1)}°C'
                              : (summary.lastThermalStatus ?? '—'),
                          detail: summary.lastThermalStatus ?? '',
                          accent: Colors.amber.shade800,
                        ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 16),
              _ChartCard(
                title: strings.memoryOverTime,
                series: [
                  _ChartSeries(
                    label: strings.appRamUsed,
                    color: colors.primary,
                    fill: true,
                    points: [
                      for (final s in segmented)
                        s == null ? null : (s.tMs / 1000.0, s.appRssMb),
                    ],
                  ),
                  if (samples.any((s) => s.deviceAvailRamMb != null))
                    _ChartSeries(
                      label: strings.deviceRamFree,
                      color: Colors.blue,
                      points: [
                        for (final s in segmented)
                          if (s == null)
                            null
                          else if (s.deviceAvailRamMb != null)
                            (s.tMs / 1000.0, s.deviceAvailRamMb!),
                      ],
                    ),
                ],
                maxY: ramMax,
                yUnit: 'MB',
              ),
              const SizedBox(height: 12),
              _ChartCard(
                title: strings.computeOverTime,
                series: [
                  _ChartSeries(
                    label: 'CPU %',
                    color: Colors.teal,
                    fill: true,
                    points: [
                      for (final s in segmented)
                        if (s == null)
                          null
                        else if (s.cpuPercent != null)
                          (s.tMs / 1000.0, s.cpuPercent!),
                    ],
                  ),
                  if (summary.hasGpu)
                    _ChartSeries(
                      label: 'GPU %',
                      color: Colors.deepPurple,
                      points: [
                        for (final s in segmented)
                          if (s == null)
                            null
                          else if (s.gpuPercent != null)
                            (s.tMs / 1000.0, s.gpuPercent!),
                      ],
                    ),
                  if (summary.hasTpu)
                    _ChartSeries(
                      label: '${strings.pixelTpuLabel} %',
                      color: Colors.deepOrange,
                      points: [
                        for (final s in segmented)
                          if (s == null)
                            null
                          else if (s.tpuPercent != null)
                            (s.tMs / 1000.0, s.tpuPercent!),
                      ],
                    ),
                ],
                maxY: 100,
                yUnit: '%',
                footer: (!summary.hasGpu || (showPixelTpu && !summary.hasTpu))
                    ? strings.sensorRestrictedNote
                    : null,
              ),
            ],
          );
        },
      ),
    );
  }
}

class _MetricTile extends StatelessWidget {
  const _MetricTile({
    required this.width,
    required this.label,
    required this.value,
    required this.detail,
    required this.accent,
  });

  final double width;
  final String label, value, detail;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.labelMedium,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                value,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                detail,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChartSeries {
  const _ChartSeries({
    required this.label,
    required this.color,
    required this.points,
    this.fill = false,
  });

  final String label;
  final Color color;
  final List<(double x, double y)?> points;
  final bool fill;
}

class _ChartCard extends StatelessWidget {
  const _ChartCard({
    required this.title,
    required this.series,
    required this.maxY,
    required this.yUnit,
    this.footer,
  });

  final String title;
  final List<_ChartSeries> series;
  final double maxY;
  final String yUnit;
  final String? footer;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                for (final s in series)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 10,
                        height: 3,
                        color: s.color,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        s.label,
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: 170,
              width: double.infinity,
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _OvertimeChartPainter(
                    series: series,
                    maxY: maxY,
                    yUnit: yUnit,
                    gridColor: colors.outlineVariant,
                    labelColor: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ),
            if (footer != null) ...[
              const SizedBox(height: 8),
              Text(
                footer!,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _OvertimeChartPainter extends CustomPainter {
  const _OvertimeChartPainter({
    required this.series,
    required this.maxY,
    required this.yUnit,
    required this.gridColor,
    required this.labelColor,
  });

  final List<_ChartSeries> series;
  final double maxY;
  final String yUnit;
  final Color gridColor;
  final Color labelColor;

  @override
  void paint(Canvas canvas, Size size) {
    const leftPad = 44.0;
    const rightPad = 10.0;
    const topPad = 8.0;
    const bottomPad = 22.0;
    final chartW = math.max(1.0, size.width - leftPad - rightPad);
    final chartH = math.max(1.0, size.height - topPad - bottomPad);

    var maxX = 1.0;
    for (final s in series) {
      for (final p in s.points) {
        if (p != null && p.$1 > maxX) maxX = p.$1;
      }
    }

    final gridPaint = Paint()
      ..color = gridColor.withValues(alpha: 0.45)
      ..strokeWidth = 1;
    final textStyle = TextStyle(color: labelColor, fontSize: 10);

    // Horizontal grid lines + Y labels (0%, 50%, 100%).
    for (final frac in [0.0, 0.5, 1.0]) {
      final y = topPad + chartH * (1 - frac);
      canvas.drawLine(
        Offset(leftPad, y),
        Offset(leftPad + chartW, y),
        gridPaint,
      );
      final value = maxY * frac;
      final labelText = yUnit == '%'
          ? '${value.round()}%'
          : value >= 1024
          ? '${(value / 1024).toStringAsFixed(1)}G'
          : '${value.round()}M';
      final tp = TextPainter(
        text: TextSpan(text: labelText, style: textStyle),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(leftPad - tp.width - 6, y - tp.height / 2));
      tp.dispose();
    }

    // X-axis start/mid/end time labels.
    for (final frac in [0.0, 0.5, 1.0]) {
      final x = leftPad + chartW * frac;
      final secs = maxX * frac;
      final tp = TextPainter(
        text: TextSpan(text: '${secs.toStringAsFixed(1)}s', style: textStyle),
        textDirection: TextDirection.ltr,
      )..layout();
      final maxDx = math.max(0.0, size.width - tp.width);
      final dx = (x - tp.width / 2).clamp(0.0, maxDx);
      tp.paint(canvas, Offset(dx, topPad + chartH + 5));
      tp.dispose();
    }

    for (final s in series) {
      if (s.points.isEmpty) continue;
      final stroke = Paint()
        ..color = s.color
        ..strokeWidth = 2
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      final dotPaint = Paint()..color = s.color;
      final fillPaint = s.fill
          ? (Paint()..color = s.color.withValues(alpha: 0.14))
          : null;

      // Split on null gaps (e.g., between distinct chat turns) so no fake
      // diagonal line bridges separate turns.
      var segment = <(double, double)>[];
      void flushSegment() {
        if (segment.isEmpty) return;
        if (segment.length == 1) {
          final p = segment.first;
          final x = leftPad + (p.$1 / maxX).clamp(0.0, 1.0) * chartW;
          final y = topPad + (1 - (p.$2 / maxY).clamp(0.0, 1.0)) * chartH;
          canvas.drawCircle(Offset(x, y), 3.5, dotPaint);
        } else {
          final linePath = Path();
          final fillPath = s.fill ? Path() : null;
          for (var i = 0; i < segment.length; i++) {
            final p = segment[i];
            final x = leftPad + (p.$1 / maxX).clamp(0.0, 1.0) * chartW;
            final y = topPad + (1 - (p.$2 / maxY).clamp(0.0, 1.0)) * chartH;
            if (i == 0) {
              linePath.moveTo(x, y);
              fillPath?.moveTo(x, topPad + chartH);
              fillPath?.lineTo(x, y);
            } else {
              linePath.lineTo(x, y);
              fillPath?.lineTo(x, y);
            }
          }
          if (fillPath != null && fillPaint != null) {
            final last = segment.last;
            final lastX = leftPad + (last.$1 / maxX).clamp(0.0, 1.0) * chartW;
            fillPath.lineTo(lastX, topPad + chartH);
            fillPath.close();
            canvas.drawPath(fillPath, fillPaint);
          }
          canvas.drawPath(linePath, stroke);
        }
        segment = [];
      }

      for (final p in s.points) {
        if (p == null) {
          flushSegment();
        } else {
          segment.add(p);
        }
      }
      flushSegment();
    }
  }

  @override
  bool shouldRepaint(covariant _OvertimeChartPainter oldDelegate) =>
      oldDelegate.series != series ||
      oldDelegate.maxY != maxY ||
      oldDelegate.yUnit != yUnit ||
      oldDelegate.gridColor != gridColor ||
      oldDelegate.labelColor != labelColor;
}
