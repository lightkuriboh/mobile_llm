import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../application/app_log.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../inference/metrics.dart';
import '../l10n/app_localizations.dart';
import 'localized_problem.dart';
import 'system_health_view.dart';

class InferenceStatsView extends StatefulWidget {
  const InferenceStatsView({
    super.key,
    required this.store,
    this.models = catalog,
  });
  final ChatStore store;
  final List<ChatModel> models;

  @override
  State<InferenceStatsView> createState() => _InferenceStatsViewState();
}

class _InferenceStatsViewState extends State<InferenceStatsView> {
  late final runs = widget.store.inferenceRuns();
  StatsGroup? group;
  MtpFilter mtpFilter = MtpFilter.all;

  String? _fmtLocale;
  NumberFormat? _numberFmt;
  DateFormat? _dateFmt;

  List<InferenceRun>? _cachedSource;
  MtpFilter? _cachedFilter;
  StatsGroup? _cachedGroup;
  List<InferenceRun> _cachedFiltered = const [];
  Map<String, List<InferenceRun>>? _cachedGroups;
  Map<String, Map<InferenceMeasure, MetricSummary?>> _cachedSummaries =
      const {};

  static const _maxPrettyJsonChars = 250000;

  void _ensureFormatters(String locale) {
    if (_fmtLocale == locale && _numberFmt != null && _dateFmt != null) return;
    _fmtLocale = locale;
    _numberFmt = NumberFormat('0.##', locale);
    _dateFmt = DateFormat.yMMMd(locale).add_jm();
  }

  void _ensureDerived(List<InferenceRun> source) {
    if (identical(_cachedSource, source) &&
        _cachedFilter == mtpFilter &&
        _cachedGroup == group) {
      return;
    }
    _cachedSource = source;
    _cachedFilter = mtpFilter;
    _cachedGroup = group;
    _cachedFiltered = source.where(mtpFilter.includes).toList();
    _cachedGroups = group?.group(_cachedFiltered);
    if (_cachedGroups case final groups?) {
      _cachedSummaries = {
        for (final entry in groups.entries)
          entry.key: {
            for (final measure in InferenceMeasure.values)
              measure: MetricSummary.of(entry.value.map(measure.read)),
          },
      };
    } else {
      _cachedSummaries = const {};
    }
  }

  String _shortLora(String id) {
    final plus = id.indexOf('+');
    if (plus > 0) {
      final base = id.substring(0, plus);
      final suffix = id.substring(plus);
      return '${base.substring(0, base.length.clamp(0, 8))}$suffix';
    }
    return id.substring(0, id.length.clamp(0, 8));
  }

  String modelLabel(String id) =>
      widget.models.where((model) => model.id == id).firstOrNull?.label ?? id;
  String engineLabel(String id) =>
      InferenceEngine.values.asNameMap()[id]?.label ?? id;

  Future<void> _export(List<InferenceRun> data, {required bool csv}) async {
    final strings = AppLocalizations.of(context);
    final filtered = data.where(mtpFilter.includes).toList();
    String text;
    if (csv) {
      text = [
        InferenceRun.csvHeader,
        for (final r in filtered) r.toCsvRow(),
      ].join('\n');
    } else {
      final rawJson = [for (final r in filtered) r.toJson()];
      final compact = jsonEncode(rawJson);
      text = compact.length > _maxPrettyJsonChars
          ? compact
          : const JsonEncoder.withIndent('  ').convert(rawJson);
    }
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(strings.copiedReport)));
      }
    } catch (error, stackTrace) {
      appLog(
        'stats',
        'Clipboard export failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(localizedException(strings, error))),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    _ensureFormatters(strings.localeName);
    final number = _numberFmt!;
    final date = _dateFmt!;
    String amount(num? value) => value == null ? '—' : number.format(value);
    String label(InferenceMeasure measure) => switch (measure) {
      InferenceMeasure.elapsed => strings.totalTime,
      InferenceMeasure.ttft => strings.firstTextTime,
      InferenceMeasure.engineTtft => strings.engineFirstToken,
      InferenceMeasure.prefill => strings.prefill,
      InferenceMeasure.tokensPerSecond => strings.tokensPerSecond,
      InferenceMeasure.input => strings.inputTokens,
      InferenceMeasure.cachedPrompt => strings.cachedPromptTokens,
      InferenceMeasure.output => strings.outputTokens,
      InferenceMeasure.acceptanceRate => strings.draftAcceptance,
      InferenceMeasure.peakRss => strings.peakRssMb,
    };
    String groupLabel(StatsGroup? value) => switch (value) {
      null => strings.statsAttempts,
      StatsGroup.overall => strings.statsOverview,
      StatsGroup.model => strings.statsByModel,
      StatsGroup.engine => strings.statsByEngine,
      StatsGroup.backend => strings.statsByBackend,
    };

    String mtpLabel(MtpFilter mode) => switch (mode) {
      MtpFilter.all => strings.mtpAllRuns,
      MtpFilter.enabled => strings.mtpRequestedOn,
      MtpFilter.disabled => strings.mtpRequestedOff,
    };

    return Scaffold(
      appBar: AppBar(
        title: Text(strings.inferenceStats),
        actions: [
          FutureBuilder(
            future: runs,
            builder: (context, snap) {
              final list = snap.data?.where(mtpFilter.includes).toList();
              if (list == null || list.isEmpty) return const SizedBox.shrink();
              return PopupMenuButton<String>(
                tooltip: strings.exportJson,
                icon: const Icon(Icons.download_outlined),
                onSelected: (fmt) => _export(list, csv: fmt == 'csv'),
                itemBuilder: (_) => [
                  PopupMenuItem(value: 'json', child: Text(strings.exportJson)),
                  PopupMenuItem(value: 'csv', child: Text(strings.exportCsv)),
                ],
              );
            },
          ),
        ],
      ),
      body: FutureBuilder(
        future: runs,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            appLog(
              'stats',
              'Failed loading inference stats',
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
          _ensureDerived(snapshot.requireData);
          final data = _cachedFiltered;
          final selectedGroup = group;
          final groups = _cachedGroups;
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: DropdownButton<StatsGroup?>(
                  value: selectedGroup,
                  isExpanded: true,
                  onChanged: (value) => setState(() => group = value),
                  items: [
                    for (final value in [null, ...StatsGroup.values])
                      DropdownMenuItem(
                        value: value,
                        child: Text(groupLabel(value)),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: DropdownButton<MtpFilter>(
                  value: mtpFilter,
                  isExpanded: true,
                  onChanged: (value) => setState(() => mtpFilter = value!),
                  items: [
                    for (final value in MtpFilter.values)
                      DropdownMenuItem(
                        value: value,
                        child: Text(mtpLabel(value)),
                      ),
                  ],
                ),
              ),
              Expanded(
                child: data.isEmpty || groups?.isEmpty == true
                    ? Center(child: Text(strings.noInferenceStats))
                    : selectedGroup == null
                    ? ListView.builder(
                        itemCount: data.length,
                        itemBuilder: (_, index) {
                          final run = data[index];
                          final specLabel =
                              run.speculativeMode ??
                              run.metrics.speculativeMode;
                          return ExpansionTile(
                            title: Text(modelLabel(run.model)),
                            subtitle: Text(
                              [
                                engineLabel(run.engine),
                                run.metrics.backend?.toUpperCase() ??
                                    strings.unavailableMetric,
                                if (specLabel != null &&
                                    specLabel.isNotEmpty &&
                                    specLabel != 'off')
                                  'SPEC:$specLabel'
                                else if (run.mtpRequested case final enabled?)
                                  mtpLabel(
                                    enabled
                                        ? MtpFilter.enabled
                                        : MtpFilter.disabled,
                                  ),
                                if (run.loraId != null)
                                  'LoRA:${_shortLora(run.loraId!)}',
                                date.format(run.startedAt),
                              ].join(' · '),
                            ),
                            children: [
                              ListTile(
                                title: Text(switch (run.status) {
                                  'complete' => strings.statsComplete,
                                  'stopped' => strings.stopped,
                                  _ => strings.statsFailed,
                                }),
                                subtitle: Text(
                                  strings.requestedBackend(
                                    run.preferredBackend.toUpperCase(),
                                  ),
                                ),
                              ),
                              for (final measure in InferenceMeasure.values)
                                ListTile(
                                  dense: true,
                                  title: Text(label(measure)),
                                  trailing: Text(amount(measure.read(run))),
                                ),
                              if (run.healthSamples.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(
                                    left: 16,
                                    right: 16,
                                    bottom: 12,
                                  ),
                                  child: Align(
                                    alignment: Alignment.centerLeft,
                                    child: OutlinedButton.icon(
                                      icon: const Icon(
                                        Icons.monitor_heart_outlined,
                                        size: 18,
                                      ),
                                      label: Text(strings.viewSystemHealth),
                                      onPressed: () {
                                        Navigator.of(context).push(
                                          MaterialPageRoute<void>(
                                            builder: (_) =>
                                                SystemHealthView.forTurns(
                                                  title: modelLabel(run.model),
                                                  models: widget.models,
                                                  turns: [
                                                    (
                                                      turnId: 0,
                                                      question: modelLabel(
                                                        run.model,
                                                      ),
                                                      run: run,
                                                    ),
                                                  ],
                                                ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                                ),
                            ],
                          );
                        },
                      )
                    : ListView(
                        padding: const EdgeInsets.all(12),
                        children: [
                          Text(strings.statsSummaryNote),
                          for (final entry in groups!.entries)
                            Card(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ListTile(
                                    title: Text(switch (selectedGroup) {
                                      StatsGroup.overall =>
                                        strings.statsOverview,
                                      StatsGroup.model => modelLabel(entry.key),
                                      StatsGroup.engine => engineLabel(
                                        entry.key,
                                      ),
                                      StatsGroup.backend =>
                                        entry.key.isEmpty
                                            ? strings.unavailableMetric
                                            : entry.key.toUpperCase(),
                                    }),
                                    subtitle: Text(
                                      strings.completedRuns(entry.value.length),
                                    ),
                                  ),
                                  SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: DataTable(
                                      columns: [
                                        DataColumn(
                                          label: Text(strings.statsMetric),
                                        ),
                                        DataColumn(
                                          label: Text(strings.statsSamples),
                                          numeric: true,
                                        ),
                                        DataColumn(
                                          label: Text(strings.statsMean),
                                          numeric: true,
                                        ),
                                        DataColumn(
                                          label: Text(strings.statsStd),
                                          numeric: true,
                                        ),
                                        DataColumn(
                                          label: Text(strings.statsMedian),
                                          numeric: true,
                                        ),
                                        const DataColumn(
                                          label: Text('P90'),
                                          numeric: true,
                                        ),
                                        const DataColumn(
                                          label: Text('P95'),
                                          numeric: true,
                                        ),
                                      ],
                                      rows: [
                                        for (final measure
                                            in InferenceMeasure.values)
                                          _summaryRow(
                                            label(measure),
                                            _cachedSummaries[entry
                                                .key]?[measure],
                                            amount,
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
              ),
            ],
          );
        },
      ),
    );
  }

  DataRow _summaryRow(
    String name,
    MetricSummary? summary,
    String Function(num?) amount,
  ) => DataRow(
    cells: [
      DataCell(Text(name)),
      for (final value in [
        summary?.count ?? 0,
        summary?.mean,
        summary?.std,
        summary?.median,
        summary?.p90,
        summary?.p95,
      ])
        DataCell(Text(amount(value))),
    ],
  );
}
