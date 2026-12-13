import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../data/artifacts.dart';
import '../data/chat_store.dart';
import '../l10n/app_localizations.dart';

Future<Profile?> editProfile(
  BuildContext context,
  Profile initial,
  String title, {
  Profile defaults = const Profile(),
  bool execuTorch = false,
  bool supportsMtp = false,
  bool supportsLlamaSpeculative = false,
  bool supportsNpu = false,
  bool supportsLlamaTuning = false,
  List<LoraAdapter>? adapters,
  List<DraftModel>? drafters,
}) => showDialog<Profile>(
  context: context,
  builder: (_) => _Editor(
    initial,
    title,
    defaults,
    execuTorch,
    supportsMtp,
    supportsLlamaSpeculative,
    supportsNpu,
    supportsLlamaTuning,
    adapters,
    drafters,
  ),
);

class _Editor extends StatefulWidget {
  const _Editor(
    this.profile,
    this.title,
    this.defaults,
    this.execuTorch,
    this.supportsMtp,
    this.supportsLlamaSpeculative,
    this.supportsNpu,
    this.supportsLlamaTuning,
    this.adapters,
    this.drafters,
  );
  final bool execuTorch, supportsMtp, supportsLlamaSpeculative, supportsNpu;
  final bool supportsLlamaTuning;
  final List<LoraAdapter>? adapters;
  final List<DraftModel>? drafters;
  final Profile profile, defaults;
  final String title;
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  final form = GlobalKey<FormState>();
  late final p = widget.profile;
  AppLocalizations get strings => AppLocalizations.of(context);
  NumberFormat? _decimal;
  String? _decimalLocale;
  NumberFormat get decimal {
    final locale = strings.localeName;
    if (_decimal == null || _decimalLocale != locale) {
      _decimalLocale = locale;
      _decimal = NumberFormat('0.0########', locale);
    }
    return _decimal!;
  }

  List<String> values(Profile profile) => [
    profile.prompt,
    decimal.format(profile.temperature),
    decimal.format(profile.topP),
    '${profile.topK}',
    '${profile.window}',
    '${profile.output}',
    profile.seed?.toString() ?? '',
  ];
  List<TextEditingController>? _fields;
  List<TextEditingController> get fields => _fields ??= values(p)
      .map((s) => TextEditingController(text: s))
      .toList();
  late String backend = p.backend;
  late bool speculativeDecoding = p.speculativeDecoding;
  late String speculativeMode = p.effectiveSpeculativeMode;
  late String draftModelId = p.draftModelId ?? '';
  late int draftMax = p.draftMax.clamp(1, 16);
  late String loraId = p.loraId ?? '';
  late double loraScale = p.loraScale.clamp(0.0, 2.0);
  late String kvCacheType = p.kvCacheType;
  late bool flashAttention = p.flashAttention;
  late double dryMultiplier = p.dryMultiplier.clamp(0.0, 2.0);
  late bool enableThinking = p.enableThinking;
  late int threads = p.threads;
  late int batchSize = p.batchSize;
  late bool jsonMode = p.jsonMode;
  late Map<String, double> extraLoras = Map<String, double>.from(p.extraLoras);

  double? parseDecimal(String value) =>
      double.tryParse(value.trim().replaceAll(',', '.'));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _fields ??= values(p).map((s) => TextEditingController(text: s)).toList();
  }

  @override
  void dispose() {
    if (_fields case final list?) {
      for (final f in list) {
        f.dispose();
      }
    }
    super.dispose();
  }

  String? validate(int i, String s) {
    if (i == 0 || (i == 6 && s.trim().isEmpty)) return null;
    final n = i < 3 ? parseDecimal(s) : int.tryParse(s.trim());
    final bounds = [
      (0, 0),
      (0, widget.execuTorch ? 1 : 2),
      (0, 1),
      (1, 256),
      (1024, 32768),
      (1, 4096),
      (0, 2147483647),
    ][i];
    if (n == null || !n.isFinite || n < bounds.$1 || n > bounds.$2) {
      return strings.numberBounds('${bounds.$1}', '${bounds.$2}');
    }
    if (i == 5 && n + 128 >= (int.tryParse(fields[4].text.trim()) ?? 0)) {
      return strings.leavePromptRoom;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final names = [
      strings.systemPrompt,
      strings.temperature,
      strings.topP,
      strings.topK,
      strings.contextWindow,
      strings.outputLimit,
      strings.seed,
    ];
    final adapters = widget.adapters;
    final drafters = widget.drafters;
    final backendOptions = [
      'cpu',
      'gpu',
      if (widget.supportsNpu) 'npu',
    ];
    final currentBackend = backendOptions.contains(backend) ? backend : 'cpu';

    final llamaModes = ['off', 'ngram', 'draft', 'mtp'];
    final currentLlamaMode = llamaModes.contains(speculativeMode)
        ? speculativeMode
        : (speculativeMode == 'on' ? 'ngram' : 'off');

    return AlertDialog(
      title: Text(widget.title),
      content: Form(
        key: form,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < fields.length; i++)
                if (!widget.execuTorch || const [0, 1, 4, 5].contains(i))
                  TextFormField(
                    controller: fields[i],
                    decoration: InputDecoration(labelText: names[i]),
                    maxLines: i == 0 ? 3 : 1,
                    keyboardType: i == 0
                        ? TextInputType.multiline
                        : const TextInputType.numberWithOptions(decimal: true),
                    validator: (s) => validate(i, s ?? ''),
                  ),
              if (widget.supportsMtp && !widget.supportsLlamaSpeculative)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(strings.mtpTitle),
                  subtitle: Text(strings.mtpSettingHint),
                  value: speculativeDecoding,
                  onChanged: (enabled) => setState(() {
                    speculativeDecoding = enabled;
                    speculativeMode = enabled ? 'on' : 'off';
                  }),
                ),
              if (widget.supportsLlamaSpeculative) ...[
                DropdownButtonFormField<String>(
                  key: ValueKey('spec-$currentLlamaMode'),
                  initialValue: currentLlamaMode,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: strings.speculativeMode,
                  ),
                  items: [
                    DropdownMenuItem(value: 'off', child: Text(strings.specOff)),
                    DropdownMenuItem(
                      value: 'ngram',
                      child: Text(strings.specNgram),
                    ),
                    DropdownMenuItem(
                      value: 'draft',
                      child: Text(strings.specDraft),
                    ),
                    DropdownMenuItem(value: 'mtp', child: Text(strings.specMtp)),
                  ],
                  onChanged: (value) => setState(() {
                    speculativeMode = value!;
                    speculativeDecoding = value != 'off';
                  }),
                ),
                if (drafters != null &&
                    (currentLlamaMode == 'draft' || currentLlamaMode == 'mtp'))
                  DropdownButtonFormField<String>(
                    key: ValueKey('draft-$draftModelId'),
                    initialValue:
                        draftModelId.isEmpty ||
                            drafters.any((d) => d.id == draftModelId)
                        ? draftModelId
                        : '',
                    isExpanded: true,
                    decoration: InputDecoration(labelText: strings.draftModel),
                    items: [
                      DropdownMenuItem(
                        value: '',
                        child: Text(strings.noDrafter),
                      ),
                      for (final d in drafters)
                        DropdownMenuItem(
                          value: d.id,
                          child: Text(
                            d.label,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (value) => setState(() => draftModelId = value!),
                  ),
                if (currentLlamaMode != 'off')
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('${strings.draftMaxTokens}: ${draftMax.clamp(1, 16)}'),
                    subtitle: Slider(
                      value: draftMax.clamp(1, 16).toDouble(),
                      min: 1,
                      max: 16,
                      divisions: 15,
                      label: '${draftMax.clamp(1, 16)}',
                      onChanged: (v) => setState(() => draftMax = v.round()),
                    ),
                  ),
              ],
              if (adapters != null) ...[
                DropdownButtonFormField<String>(
                  key: ValueKey(loraId),
                  initialValue: loraId,
                  isExpanded: true,
                  decoration: InputDecoration(labelText: strings.loraAdapter),
                  items: [
                    DropdownMenuItem(value: '', child: Text(strings.noLora)),
                    for (final adapter in adapters)
                      DropdownMenuItem(
                        value: adapter.id,
                        child: Text(
                          adapter.label,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    if (loraId.isNotEmpty &&
                        !adapters.any((a) => a.id == loraId))
                      DropdownMenuItem(
                        value: loraId,
                        child: Text(strings.missingLora),
                      ),
                  ],
                  onChanged: (id) => setState(() => loraId = id!),
                ),
                if (widget.supportsLlamaTuning && loraId.isNotEmpty)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      '${strings.loraScale}: ${loraScale.toStringAsFixed(2)}',
                    ),
                    subtitle: Slider(
                      value: loraScale.clamp(0.0, 2.0),
                      min: 0.0,
                      max: 2.0,
                      divisions: 20,
                      label: loraScale.toStringAsFixed(2),
                      onChanged: (v) => setState(() => loraScale = v),
                    ),
                  ),
                if (widget.supportsLlamaTuning &&
                    loraId.isNotEmpty &&
                    adapters.length > 1) ...[
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      strings.stackedLoras,
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                  ),
                  for (final adapter in adapters)
                    if (adapter.id != loraId)
                      CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          adapter.label,
                          overflow: TextOverflow.ellipsis,
                        ),
                        value: extraLoras.containsKey(adapter.id),
                        onChanged: (checked) => setState(() {
                          if (checked == true) {
                            extraLoras[adapter.id] = 0.7;
                          } else {
                            extraLoras.remove(adapter.id);
                          }
                        }),
                      ),
                ],
              ],
              if (widget.supportsLlamaTuning) ...[
                DropdownButtonFormField<String>(
                  key: ValueKey('kv-$kvCacheType'),
                  initialValue: const ['f16', 'q8_0', 'q4_0'].contains(kvCacheType)
                      ? kvCacheType
                      : 'f16',
                  isExpanded: true,
                  decoration: InputDecoration(labelText: strings.kvCacheType),
                  items: const [
                    DropdownMenuItem(value: 'f16', child: Text('F16 (default)')),
                    DropdownMenuItem(
                      value: 'q8_0',
                      child: Text('Q8_0 (50% KV RAM)'),
                    ),
                    DropdownMenuItem(
                      value: 'q4_0',
                      child: Text('Q4_0 (25% KV RAM)'),
                    ),
                  ],
                  onChanged: (v) => setState(() => kvCacheType = v!),
                ),
                DropdownButtonFormField<int>(
                  key: ValueKey('threads-$threads'),
                  initialValue: const [0, 2, 4, 6, 8].contains(threads)
                      ? threads
                      : 0,
                  isExpanded: true,
                  decoration: InputDecoration(labelText: strings.cpuThreads),
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('Auto')),
                    DropdownMenuItem(value: 2, child: Text('2 threads')),
                    DropdownMenuItem(value: 4, child: Text('4 threads')),
                    DropdownMenuItem(value: 6, child: Text('6 threads')),
                    DropdownMenuItem(value: 8, child: Text('8 threads')),
                  ],
                  onChanged: (v) => setState(() => threads = v!),
                ),
                DropdownButtonFormField<int>(
                  key: ValueKey('batch-$batchSize'),
                  initialValue: const [0, 128, 256, 512, 1024].contains(
                        batchSize,
                      )
                      ? batchSize
                      : 0,
                  isExpanded: true,
                  decoration: InputDecoration(labelText: strings.batchSize),
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('Auto')),
                    DropdownMenuItem(value: 128, child: Text('128')),
                    DropdownMenuItem(value: 256, child: Text('256')),
                    DropdownMenuItem(value: 512, child: Text('512')),
                    DropdownMenuItem(value: 1024, child: Text('1024')),
                  ],
                  onChanged: (v) => setState(() => batchSize = v!),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(strings.flashAttention),
                  value: flashAttention,
                  onChanged: (v) => setState(() => flashAttention = v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(strings.enableThinking),
                  value: enableThinking,
                  onChanged: (v) => setState(() => enableThinking = v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(strings.jsonOutputMode),
                  value: jsonMode,
                  onChanged: (v) => setState(() => jsonMode = v),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '${strings.dryMultiplier}: ${dryMultiplier.toStringAsFixed(2)}',
                  ),
                  subtitle: Slider(
                    value: dryMultiplier.clamp(0.0, 2.0),
                    min: 0.0,
                    max: 2.0,
                    divisions: 20,
                    onChanged: (v) => setState(() => dryMultiplier = v),
                  ),
                ),
              ],
              if (!widget.execuTorch)
                DropdownButtonFormField<String>(
                  key: ValueKey(currentBackend),
                  initialValue: currentBackend,
                  isExpanded: true,
                  decoration: InputDecoration(labelText: strings.backend),
                  items: [
                    for (final b in backendOptions)
                      DropdownMenuItem(value: b, child: Text(b.toUpperCase())),
                  ],
                  onChanged: (b) => setState(() => backend = b!),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            final defaults = widget.defaults;
            final restored = values(defaults);
            for (var i = 0; i < fields.length; i++) {
              fields[i].text = restored[i];
            }
            setState(() {
              backend = defaults.backend;
              speculativeDecoding = defaults.speculativeDecoding;
              speculativeMode = defaults.effectiveSpeculativeMode;
              draftModelId = defaults.draftModelId ?? '';
              draftMax = defaults.draftMax;
              loraId = defaults.loraId ?? '';
              loraScale = defaults.loraScale;
              kvCacheType = defaults.kvCacheType;
              flashAttention = defaults.flashAttention;
              dryMultiplier = defaults.dryMultiplier;
              enableThinking = defaults.enableThinking;
              threads = defaults.threads;
              batchSize = defaults.batchSize;
              jsonMode = defaults.jsonMode;
              extraLoras = Map<String, double>.from(defaults.extraLoras);
            });
          },
          child: Text(strings.useDefaults),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(strings.cancel),
        ),
        FilledButton(
          onPressed: () {
            if (!form.currentState!.validate()) return;
            final validDraftId =
                widget.supportsLlamaSpeculative &&
                    draftModelId.isNotEmpty &&
                    (drafters == null ||
                        drafters.any((d) => d.id == draftModelId))
                ? draftModelId
                : null;
            var effectiveMode = widget.supportsLlamaSpeculative
                ? currentLlamaMode
                : (widget.supportsMtp && speculativeDecoding ? 'on' : 'off');
            if (effectiveMode == 'draft' && validDraftId == null) {
              effectiveMode = 'ngram';
            }
            final normalizedKv = const ['f16', 'q8_0', 'q4_0'].contains(
              kvCacheType,
            )
                ? kvCacheType
                : 'f16';
            final normalizedThreads = const [0, 2, 4, 6, 8].contains(threads)
                ? threads
                : 0;
            final normalizedBatch = const [0, 128, 256, 512, 1024].contains(
              batchSize,
            )
                ? batchSize
                : 0;
            Navigator.pop(
              context,
              Profile(
                prompt: fields[0].text,
                temperature: parseDecimal(fields[1].text)!,
                topP: parseDecimal(fields[2].text)!,
                topK: int.parse(fields[3].text.trim()),
                window: int.parse(fields[4].text.trim()),
                output: int.parse(fields[5].text.trim()),
                seed: int.tryParse(fields[6].text.trim()),
                backend: widget.execuTorch ? 'cpu' : currentBackend,
                speculativeDecoding: effectiveMode != 'off',
                speculativeMode: effectiveMode,
                draftModelId: validDraftId,
                draftMax: draftMax.clamp(1, 16),
                loraId: adapters != null && loraId.isNotEmpty ? loraId : null,
                loraScale: loraScale.clamp(0.0, 2.0),
                kvCacheType: normalizedKv,
                flashAttention: flashAttention,
                dryMultiplier: dryMultiplier.clamp(0.0, 2.0),
                enableThinking: enableThinking,
                threads: normalizedThreads,
                batchSize: normalizedBatch,
                jsonMode: jsonMode,
                extraLoras: adapters != null && loraId.isNotEmpty
                    ? {
                        for (final e in extraLoras.entries)
                          if (e.key != loraId &&
                              adapters.any((a) => a.id == e.key))
                            e.key: e.value,
                      }
                    : const {},
              ),
            );
          },
          child: Text(strings.save),
        ),
      ],
    );
  }
}
