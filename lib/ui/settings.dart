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
  List<LoraAdapter>? adapters,
}) => showDialog<Profile>(
  context: context,
  builder: (_) =>
      _Editor(initial, title, defaults, execuTorch, supportsMtp, adapters),
);

class _Editor extends StatefulWidget {
  const _Editor(
    this.profile,
    this.title,
    this.defaults,
    this.execuTorch,
    this.supportsMtp,
    this.adapters,
  );
  final bool execuTorch, supportsMtp;
  final List<LoraAdapter>? adapters;
  final Profile profile, defaults;
  final String title;
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  final form = GlobalKey<FormState>();
  late final p = widget.profile;
  AppLocalizations get strings => AppLocalizations.of(context);
  NumberFormat get decimal => NumberFormat('0.0########', strings.localeName);
  List<String> values(Profile profile) => [
    profile.prompt,
    decimal.format(profile.temperature),
    decimal.format(profile.topP),
    '${profile.topK}',
    '${profile.window}',
    '${profile.output}',
    profile.seed?.toString() ?? '',
  ];
  late final fields = values(p)
      .map((s) => TextEditingController(text: s))
      .toList();
  late String backend = p.backend;
  late bool speculativeDecoding = p.speculativeDecoding;
  late String loraId = p.loraId ?? '';

  double? parseDecimal(String value) =>
      double.tryParse(value.trim().replaceAll(',', '.'));
  @override
  void dispose() {
    for (final f in fields) {
      f.dispose();
    }
    super.dispose();
  }

  String? validate(int i, String s) {
    if (i == 0 || (i == 6 && s.isEmpty)) return null;
    final n = i < 3 ? parseDecimal(s) : int.tryParse(s.trim());
    final bounds = [
      (0, 0),
      (0, widget.execuTorch ? 1 : 2),
      (0, 1),
      (1, 256),
      (1024, 16384),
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
              if (widget.supportsMtp)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(strings.mtpTitle),
                  subtitle: Text(strings.mtpSettingHint),
                  value: speculativeDecoding,
                  onChanged: (enabled) =>
                      setState(() => speculativeDecoding = enabled),
                ),
              if (adapters != null)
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
              if (!widget.execuTorch)
                DropdownButtonFormField(
                  key: ValueKey(backend),
                  initialValue: backend,
                  decoration: InputDecoration(labelText: strings.backend),
                  items: [
                    for (final b in ['cpu', 'gpu'])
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
              loraId = defaults.loraId ?? '';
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
                backend: widget.execuTorch ? 'cpu' : backend,
                speculativeDecoding: widget.supportsMtp && speculativeDecoding,
                loraId: adapters != null && loraId.isNotEmpty ? loraId : null,
              ),
            );
          },
          child: Text(strings.save),
        ),
      ],
    );
  }
}
