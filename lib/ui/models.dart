import 'package:flutter/material.dart';

import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import 'settings.dart';

class ModelsView extends StatelessWidget {
  const ModelsView({
    super.key,
    required this.files,
    required this.db,
    required this.choose,
    required this.remove,
  });
  final ArtifactStore files;
  final ChatStore db;
  final Future<void> Function(ChatModel) choose, remove;
  Future<void> act(BuildContext context, Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  Widget artifact(BuildContext context, Artifact a, String label) {
    final ready = files.has(a);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(label),
      subtitle: Text(
        '${(a.bytes / 1073741824).toStringAsFixed(2)} GiB${ready ? " · Installed" : ""}',
      ),
      trailing: ready
          ? const Icon(Icons.check_circle_outline)
          : Wrap(
              children: [
                IconButton(
                  tooltip: 'Import $label',
                  icon: const Icon(Icons.folder_open_outlined),
                  onPressed: files.current == null
                      ? () => act(
                          context,
                          () => files.install(a, download: false),
                        )
                      : null,
                ),
                IconButton(
                  tooltip: 'Download $label',
                  icon: const Icon(Icons.download_outlined),
                  onPressed: files.current == null
                      ? () =>
                            act(context, () => files.install(a, download: true))
                      : null,
                ),
              ],
            ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: files,
    builder: (context, _) => ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
      children: [
        if (files.current case final a?)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                children: [
                  Text(a.name),
                  LinearProgressIndicator(value: files.progress),
                  TextButton(
                    onPressed: files.cancel,
                    child: const Text('Cancel transfer'),
                  ),
                ],
              ),
            ),
          ),
        for (final m in catalog)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(m.label, style: Theme.of(context).textTheme.titleMedium),
                  Text(
                    m.isLiteRt
                        ? 'Instruction tuned · LiteRT-LM'
                        : 'HauhauCS Aggressive · GGUF',
                  ),
                  artifact(context, m.weights, 'Weights'),
                  if (m.projector case final p?)
                    artifact(context, p, 'Image projector'),
                  Wrap(
                    spacing: 6,
                    children: [
                      FilledButton.tonal(
                        onPressed: files.has(m.weights) && files.current == null
                            ? () => act(context, () => choose(m))
                            : null,
                        child: const Text('New chat'),
                      ),
                      TextButton(
                        onPressed: () => act(context, () async {
                          final defaults = await db.defaults(m.id);
                          if (!context.mounted) return;
                          final value = await editProfile(
                            context,
                            defaults,
                            'Model defaults',
                          );
                          if (value != null) await db.saveDefaults(m.id, value);
                        }),
                        child: const Text('Defaults'),
                      ),
                      if (files.current == null &&
                          (files.has(m.weights) ||
                              (m.projector != null && files.has(m.projector!))))
                        IconButton(
                          tooltip: 'Remove model',
                          onPressed: () => act(context, () => remove(m)),
                          icon: const Icon(Icons.delete_outline),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    ),
  );
}
