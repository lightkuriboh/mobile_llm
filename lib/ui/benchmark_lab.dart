import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../inference/metrics.dart';
import '../inference/runtime.dart';
import '../l10n/app_localizations.dart';
import '../security/proprietary_vault.dart';
import 'localized_problem.dart';

enum BenchmarkSuite {
  textThroughput,
  speculativeAb,
  loraAb,
  kvQuantAb,
  threadSweep,
  jsonAdherence,
}

class BenchmarkResultRow {
  const BenchmarkResultRow({
    required this.label,
    required this.elapsedMs,
    required this.ttftMs,
    required this.tokensPerSecond,
    required this.outputPreview,
    this.cachedPromptTokens,
    this.acceptanceRate,
    this.peakRssMb,
    this.backend,
    this.thermalStatus,
    this.batteryTempC,
    this.validationTag,
  });

  final String label;
  final double elapsedMs;
  final double? ttftMs;
  final double? tokensPerSecond;
  final String outputPreview;
  final int? cachedPromptTokens;
  final double? acceptanceRate;
  final double? peakRssMb;
  final String? backend;
  final String? thermalStatus;
  final double? batteryTempC;
  final String? validationTag;

  Map<String, Object?> toJson() => {
    'label': label,
    'elapsedMs': elapsedMs,
    'ttftMs': ttftMs,
    'tokensPerSecond': tokensPerSecond,
    'cachedPromptTokens': cachedPromptTokens,
    'acceptanceRatePct': acceptanceRate,
    'peakRssMb': peakRssMb,
    'backend': backend,
    if (thermalStatus != null) 'thermalStatus': thermalStatus,
    if (batteryTempC != null) 'batteryTempC': batteryTempC,
    if (validationTag != null) 'validation': validationTag,
    'outputPreview': outputPreview,
  };
}

class BenchmarkLabView extends StatefulWidget {
  const BenchmarkLabView({
    super.key,
    required this.files,
    required this.runtime,
    required this.vault,
    this.initialModel,
  });

  final ArtifactStore files;
  final ChatRuntime runtime;
  final ProprietaryVaultService vault;
  final ChatModel? initialModel;

  @override
  State<BenchmarkLabView> createState() => _BenchmarkLabViewState();
}

class _BenchmarkLabViewState extends State<BenchmarkLabView> {
  ChatModel? _selectedModel;
  BenchmarkSuite _suite = BenchmarkSuite.textThroughput;
  bool _running = false;
  bool _cancelled = false;
  String? _status;
  String? _error;
  final List<BenchmarkResultRow> _results = [];
  DeviceHardwareInfo? _hardware;
  AttestationReport? _attestation;

  @override
  void initState() {
    super.initState();
    final ready = widget.files.allModels.where(widget.files.ready).toList();
    _selectedModel =
        widget.initialModel != null && widget.files.ready(widget.initialModel!)
        ? widget.initialModel
        : ready.firstOrNull;
    _loadDiagnostics();
  }

  Future<void> _loadDiagnostics() async {
    final hw = await widget.vault.hardwareInfo();
    AttestationReport? att;
    try {
      att = await widget.vault.attest();
    } catch (_) {
      // Optional on host tests.
    }
    if (mounted) {
      setState(() {
        _hardware = hw;
        _attestation = att;
      });
    }
  }

  Future<BenchmarkResultRow> _measureTurn({
    required ChatModel model,
    required Profile profile,
    required String label,
    required List<Exchange> history,
    required String prompt,
    bool validateJson = false,
  }) async {
    final watch = Stopwatch()..start();
    double? ttftMs;
    final buffer = StringBuffer();
    await for (final delta in widget.runtime.answer(
      model,
      profile,
      history,
      prompt,
      null,
    )) {
      if (delta.trim().isNotEmpty) {
        ttftMs ??= watch.elapsedMicroseconds / 1000;
      }
      buffer.write(delta);
    }
    watch.stop();
    final rt = widget.runtime;
    final metrics = rt is MeasuredRuntime
        ? (rt as MeasuredRuntime).lastMetrics
        : null;
    final mem = await widget.vault.memoryStats();
    final raw = buffer.toString().trim();
    String? validation;
    if (validateJson) {
      try {
        final decoded = jsonDecode(raw);
        validation = decoded is Map || decoded is List
            ? 'JSON: VALID'
            : 'JSON: SCALAR';
      } catch (_) {
        validation = 'JSON: INVALID';
      }
    }
    return BenchmarkResultRow(
      label: label,
      elapsedMs: watch.elapsedMicroseconds / 1000,
      ttftMs: ttftMs,
      tokensPerSecond: metrics?.tokensPerSecond,
      cachedPromptTokens: metrics?.cachedPromptTokens,
      acceptanceRate: metrics?.acceptanceRate,
      peakRssMb: metrics?.peakRssMb ?? mem?.peakRssMb,
      backend: metrics?.backend ?? profile.backend,
      thermalStatus: metrics?.thermalStatus ?? mem?.thermalStatus,
      batteryTempC: metrics?.batteryTempC ?? mem?.batteryTempC,
      validationTag: validation,
      outputPreview: raw.length > 96 ? '${raw.substring(0, 96)}…' : raw,
    );
  }

  Future<void> _stop() async {
    _cancelled = true;
    await widget.runtime.stop();
  }

  Future<void> _run() async {
    final model = _selectedModel;
    if (model == null || _running) return;
    setState(() {
      _running = true;
      _cancelled = false;
      _error = null;
      _results.clear();
      _status = 'Running ${_suite.name}…';
    });
    const benchPrompt =
        'Explain KV caching in transformer decoding in three concise sentences.';
    const followPrompt =
        'Now list two hardware bottlenecks of mobile LLM inference in one short sentence each.';
    const jsonPrompt =
        'Return a JSON object with keys "topic", "bottlenecks" (array of 2 short strings), and "quantized" (boolean true) describing mobile LLM inference.';
    try {
      switch (_suite) {
        case BenchmarkSuite.textThroughput:
          const base = Profile(
            temperature: 0,
            seed: 42,
            output: 96,
            window: 2048,
          );
          setState(() => _status = 'Run 1/2 (Cold / Turn 1)…');
          final r1 = await _measureTurn(
            model: model,
            profile: base,
            label: 'Turn 1 (Cold)',
            history: const [],
            prompt: benchPrompt,
          );
          if (!mounted) return;
          setState(() {
            _results.add(r1);
            _status = 'Run 2/2 (Warm KV Reuse / Turn 2)…';
          });
          final r2 = await _measureTurn(
            model: model,
            profile: base,
            label: 'Turn 2 (Warm KV)',
            history: [
              (
                question: benchPrompt,
                image: null,
                audio: null,
                answer: r1.outputPreview,
              ),
            ],
            prompt: followPrompt,
          );
          if (mounted) setState(() => _results.add(r2));

        case BenchmarkSuite.speculativeAb:
          const off = Profile(
            temperature: 0,
            seed: 42,
            output: 96,
            speculativeDecoding: false,
            speculativeMode: 'off',
          );
          final drafters = model.supportsExternalDrafter
              ? await widget.files.drafters(model)
              : const <DraftModel>[];
          final specMode = model.supportsMtp
              ? 'on'
              : (drafters.isNotEmpty ? 'draft' : 'ngram');
          final on = off.copyWith(
            speculativeDecoding: true,
            speculativeMode: specMode,
            draftModelId: drafters.firstOrNull?.id,
          );
          setState(() => _status = 'A/B 1/2: Baseline (Speculative OFF)…');
          final baseline = await _measureTurn(
            model: model,
            profile: off,
            label: 'Baseline (OFF)',
            history: const [],
            prompt: benchPrompt,
          );
          if (!mounted) return;
          setState(() {
            _results.add(baseline);
            _status = 'A/B 2/2: Speculative ($specMode)…';
          });
          final spec = await _measureTurn(
            model: model,
            profile: on,
            label: 'Speculative ($specMode)',
            history: const [],
            prompt: benchPrompt,
          );
          if (mounted) setState(() => _results.add(spec));

        case BenchmarkSuite.loraAb:
          final adapters = model.supportsLora
              ? await widget.files.adapters(model)
              : const <LoraAdapter>[];
          const base = Profile(temperature: 0, seed: 42, output: 96);
          setState(() => _status = 'A/B 1/2: Base weights…');
          final rBase = await _measureTurn(
            model: model,
            profile: base,
            label: 'Base weights',
            history: const [],
            prompt: benchPrompt,
          );
          if (!mounted) return;
          setState(() => _results.add(rBase));
          if (adapters.isNotEmpty) {
            final adapter = adapters.first;
            setState(() => _status = 'A/B 2/2: Hot-swap LoRA (${adapter.label})…');
            final rLora = await _measureTurn(
              model: model,
              profile: base.copyWith(loraId: adapter.id),
              label: 'LoRA (${adapter.label})',
              history: const [],
              prompt: benchPrompt,
            );
            if (mounted) setState(() => _results.add(rLora));
          }

        case BenchmarkSuite.kvQuantAb:
          const base = Profile(temperature: 0, seed: 42, output: 64, window: 2048);
          for (final (i, kv) in const ['f16', 'q8_0', 'q4_0'].indexed) {
            if (_cancelled) break;
            setState(() => _status = 'KV ${i + 1}/3: ${kv.toUpperCase()}…');
            final row = await _measureTurn(
              model: model,
              profile: base.copyWith(kvCacheType: kv),
              label: 'KV ${kv.toUpperCase()}',
              history: const [],
              prompt: benchPrompt,
            );
            if (!mounted) return;
            setState(() => _results.add(row));
          }

        case BenchmarkSuite.threadSweep:
          const base = Profile(temperature: 0, seed: 42, output: 64, window: 2048);
          final maxCores = (_hardware?.cpuCores ?? 0) > 0
              ? _hardware!.cpuCores
              : Platform.numberOfProcessors;
          final threadList = [
            for (final t in const [1, 2, 4, 6, 8])
              if (t <= maxCores) t,
            0,
          ];
          for (final (i, t) in threadList.indexed) {
            if (_cancelled) break;
            final name = t == 0 ? 'Auto' : '$t threads';
            setState(
              () => _status = 'Threads ${i + 1}/${threadList.length}: $name…',
            );
            final row = await _measureTurn(
              model: model,
              profile: base.copyWith(threads: t),
              label: 'CPU $name',
              history: const [],
              prompt: benchPrompt,
            );
            if (!mounted) return;
            setState(() => _results.add(row));
          }

        case BenchmarkSuite.jsonAdherence:
          const base = Profile(
            temperature: 0,
            seed: 42,
            output: 96,
            window: 2048,
            jsonMode: true,
          );
          setState(() => _status = 'Validating grammar-constrained JSON output…');
          final row = await _measureTurn(
            model: model,
            profile: base,
            label: 'Structured JSON',
            history: const [],
            prompt: jsonPrompt,
            validateJson: true,
          );
          if (mounted) setState(() => _results.add(row));
      }
      if (mounted) setState(() => _status = 'Completed');
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = localizedException(AppLocalizations.of(context), e),
        );
      }
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  String _formatMarkdown() {
    final buf = StringBuffer()
      ..writeln('### Pocket Chat Benchmark — ${_selectedModel?.label ?? ''} (${_suite.name})')
      ..writeln()
      ..writeln('| Case | Backend | Total (ms) | TTFT (ms) | Decode (tok/s) | KV Hit | Acc (%) | Peak RSS (MB) | Thermal | Check |')
      ..writeln('| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |');
    for (final r in _results) {
      final thermal = [
        if (r.thermalStatus != null) r.thermalStatus!,
        if (r.batteryTempC != null) '${r.batteryTempC!.toStringAsFixed(1)}°C',
      ].join(' ');
      buf.writeln(
        '| ${r.label} '
        '| ${(r.backend ?? '-').toUpperCase()} '
        '| ${r.elapsedMs.toStringAsFixed(0)} '
        '| ${r.ttftMs?.toStringAsFixed(0) ?? '-'} '
        '| ${r.tokensPerSecond?.toStringAsFixed(2) ?? '-'} '
        '| ${r.cachedPromptTokens ?? '-'} '
        '| ${r.acceptanceRate?.toStringAsFixed(1) ?? '-'} '
        '| ${r.peakRssMb?.toStringAsFixed(0) ?? '-'} '
        '| ${thermal.isEmpty ? '-' : thermal} '
        '| ${r.validationTag ?? '-'} |',
      );
    }
    return buf.toString();
  }

  Future<void> _copyJson() async {
    final payload = {
      'model': _selectedModel?.id,
      'engine': _selectedModel?.engine.name,
      'suite': _suite.name,
      'hardware': _hardware == null
          ? null
          : {
              'model': _hardware!.model,
              'soc': _hardware!.soc,
              'abis': _hardware!.abis,
              'sdkInt': _hardware!.sdkInt,
              'cpuCores': _hardware!.cpuCores,
              'vulkanVersion': _hardware!.vulkanVersion,
              'totalRamMb': _hardware!.totalRamMb,
              if (_hardware!.thermalStatus != null)
                'thermalStatus': _hardware!.thermalStatus,
              if (_hardware!.batteryTempC != null)
                'batteryTempC': _hardware!.batteryTempC,
            },
      'attestation': _attestation?.toJson(),
      'results': [for (final r in _results) r.toJson()],
    };
    await Clipboard.setData(
      ClipboardData(text: const JsonEncoder.withIndent('  ').convert(payload)),
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).copiedReport)),
      );
    }
  }

  Future<void> _copyMarkdown() async {
    await Clipboard.setData(ClipboardData(text: _formatMarkdown()));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context).copiedReport)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final installed = widget.files.allModels.where(widget.files.ready).toList();
    double? speedup;
    if (_results.length == 2 &&
        _results[0].tokensPerSecond != null &&
        _results[1].tokensPerSecond != null &&
        _results[0].tokensPerSecond! > 0) {
      speedup = _results[1].tokensPerSecond! / _results[0].tokensPerSecond!;
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(strings.benchmarkLab),
        actions: [
          if (_results.isNotEmpty) ...[
            IconButton(
              tooltip: strings.exportMarkdown,
              icon: const Icon(Icons.table_chart_outlined),
              onPressed: _copyMarkdown,
            ),
            IconButton(
              tooltip: strings.exportJson,
              icon: const Icon(Icons.copy_all_outlined),
              onPressed: _copyJson,
            ),
          ],
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DropdownButtonFormField<ChatModel>(
                    initialValue: installed.contains(_selectedModel)
                        ? _selectedModel
                        : installed.firstOrNull,
                    isExpanded: true,
                    decoration: InputDecoration(labelText: strings.modelsTab),
                    items: [
                      for (final m in installed)
                        DropdownMenuItem(
                          value: m,
                          child: Text(
                            '${m.engine.label} · ${m.label}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _running
                        ? null
                        : (v) => setState(() => _selectedModel = v),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<BenchmarkSuite>(
                    initialValue: _suite,
                    isExpanded: true,
                    decoration: InputDecoration(labelText: strings.benchmarkLab),
                    items: [
                      DropdownMenuItem(
                        value: BenchmarkSuite.textThroughput,
                        child: Text(strings.textThroughputBench),
                      ),
                      DropdownMenuItem(
                        value: BenchmarkSuite.speculativeAb,
                        child: Text(strings.speculativeAbBench),
                      ),
                      DropdownMenuItem(
                        value: BenchmarkSuite.loraAb,
                        child: Text(strings.loraAbBench),
                      ),
                      DropdownMenuItem(
                        value: BenchmarkSuite.kvQuantAb,
                        child: Text(strings.kvQuantBench),
                      ),
                      DropdownMenuItem(
                        value: BenchmarkSuite.threadSweep,
                        child: Text(strings.threadSweepBench),
                      ),
                      DropdownMenuItem(
                        value: BenchmarkSuite.jsonAdherence,
                        child: Text(strings.jsonModeBench),
                      ),
                    ],
                    onChanged: _running
                        ? null
                        : (v) => setState(() => _suite = v!),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      FilledButton.icon(
                        onPressed: _running || _selectedModel == null
                            ? null
                            : _run,
                        icon: const Icon(Icons.play_arrow),
                        label: Text(strings.runBenchmark),
                      ),
                      if (_running) ...[
                        const SizedBox(width: 12),
                        const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 8),
                        TextButton(
                          onPressed: _stop,
                          child: Text(strings.stop),
                        ),
                      ],
                    ],
                  ),
                  if (_status != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(_status!),
                    ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (speedup != null)
            Card(
              color: Theme.of(context).colorScheme.primaryContainer,
              child: ListTile(
                leading: const Icon(Icons.bolt),
                title: Text('Decode Ratio: ${speedup.toStringAsFixed(2)}x'),
                subtitle: Text(
                  '${_results[0].label}: ${_results[0].tokensPerSecond!.toStringAsFixed(2)} tok/s → '
                  '${_results[1].label}: ${_results[1].tokensPerSecond!.toStringAsFixed(2)} tok/s',
                ),
              ),
            ),
          for (final r in _results)
            Card(
              child: ListTile(
                title: Text(r.label),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      [
                        if (r.backend != null) r.backend!.toUpperCase(),
                        'Total ${r.elapsedMs.toStringAsFixed(0)} ms',
                        if (r.ttftMs != null)
                          'TTFT ${r.ttftMs!.toStringAsFixed(0)} ms',
                        if (r.tokensPerSecond != null)
                          '${r.tokensPerSecond!.toStringAsFixed(2)} tok/s',
                        if (r.cachedPromptTokens != null &&
                            r.cachedPromptTokens! > 0)
                          'KV ${r.cachedPromptTokens}',
                        if (r.acceptanceRate != null)
                          'Acc ${r.acceptanceRate!.toStringAsFixed(1)}%',
                        if (r.peakRssMb != null)
                          'RSS ${r.peakRssMb!.toStringAsFixed(0)} MB',
                        if (r.batteryTempC != null)
                          '${r.batteryTempC!.toStringAsFixed(1)}°C',
                        if (r.thermalStatus != null) r.thermalStatus!,
                        if (r.validationTag != null) r.validationTag!,
                      ].join(' · '),
                    ),
                    if (r.outputPreview.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          r.outputPreview,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    strings.deviceDiagnostics,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 6),
                  if (_hardware case final hw?) ...[
                    Text('Device: ${hw.model} (${hw.soc})'),
                    Text(
                      'Android API ${hw.sdkInt} · Cores: ${hw.cpuCores > 0 ? hw.cpuCores : "?"} · ABIs: ${hw.abis.join(', ')}',
                    ),
                    Text(
                      'RAM: ${hw.availableRamMb.toStringAsFixed(0)} / ${hw.totalRamMb.toStringAsFixed(0)} MB · Vulkan: ${hw.vulkanVersion}',
                    ),
                    if (hw.thermalStatus != null || hw.batteryTempC != null)
                      Text(
                        'Thermal: ${hw.thermalStatus ?? "UNKNOWN"}'
                        '${hw.batteryTempC != null ? " (${hw.batteryTempC!.toStringAsFixed(1)}°C)" : ""}',
                      ),
                  ],
                  if (_attestation case final att?) ...[
                    const Divider(),
                    Text(
                      'Keystore Attestation: ${att.securityLevel} (hardware=${att.hardwareBacked})',
                    ),
                    Text(
                      'Boot: ${att.verifiedBootState} (locked=${att.deviceLocked}) · Chain: ${att.certificateChainLength}',
                    ),
                    Text(
                      'Debuggable: ${att.isDebuggable} · Emulator: ${att.isEmulator} · Roots: ${att.rootIndicators.length}',
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
