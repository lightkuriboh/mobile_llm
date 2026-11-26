import 'package:flutter/material.dart';

import '../data/chat_store.dart';

Future<Profile?> editProfile(
  BuildContext context,
  Profile initial,
  String title, {
  Profile defaults = const Profile(),
}) => showDialog<Profile>(
  context: context,
  builder: (_) => _Editor(initial, title, defaults),
);

class _Editor extends StatefulWidget {
  const _Editor(this.profile, this.title, this.defaults);
  final Profile profile, defaults;
  final String title;
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  final form = GlobalKey<FormState>();
  late final p = widget.profile;
  List<String> values(Profile p) => [
    p.prompt,
    '${p.temperature}',
    '${p.topP}',
    '${p.topK}',
    '${p.window}',
    '${p.output}',
    p.seed?.toString() ?? '',
  ];
  late final fields = values(p)
      .map((s) => TextEditingController(text: s))
      .toList();
  late String backend = p.backend;
  final names = [
    'System prompt',
    'Temperature',
    'Top p',
    'Top k',
    'Context window',
    'Output limit',
    'Seed (optional)',
  ];
  @override
  void dispose() {
    for (final f in fields) {
      f.dispose();
    }
    super.dispose();
  }

  String? validate(int i, String s) {
    if (i == 0 || (i == 6 && s.isEmpty)) return null;
    final n = i < 3 ? double.tryParse(s) : int.tryParse(s);
    final bounds = [
      (0, 0),
      (0, 2),
      (0, 1),
      (1, 256),
      (1024, 16384),
      (1, 4096),
      (0, 2147483647),
    ][i];
    if (n == null || !n.isFinite || n < bounds.$1 || n > bounds.$2) {
      return 'Enter a value from ${bounds.$1} to ${bounds.$2}';
    }
    if (i == 5 && n + 128 >= (int.tryParse(fields[4].text) ?? 0)) {
      return 'Leave room for the prompt';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: Form(
      key: form,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < fields.length; i++)
              TextFormField(
                controller: fields[i],
                decoration: InputDecoration(labelText: names[i]),
                maxLines: i == 0 ? 3 : 1,
                keyboardType: i == 0
                    ? TextInputType.multiline
                    : const TextInputType.numberWithOptions(decimal: true),
                validator: (s) => validate(i, s ?? ''),
              ),
            DropdownButtonFormField(
              key: ValueKey(backend),
              initialValue: backend,
              decoration: const InputDecoration(labelText: 'Compute backend'),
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
          setState(() => backend = defaults.backend);
        },
        child: const Text('Use defaults'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () {
          if (!form.currentState!.validate()) return;
          Navigator.pop(
            context,
            Profile(
              prompt: fields[0].text,
              temperature: double.parse(fields[1].text),
              topP: double.parse(fields[2].text),
              topK: int.parse(fields[3].text),
              window: int.parse(fields[4].text),
              output: int.parse(fields[5].text),
              seed: int.tryParse(fields[6].text),
              backend: backend,
            ),
          );
        },
        child: const Text('Save'),
      ),
    ],
  );
}
