import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../l10n/app_localizations.dart';
import 'localized_problem.dart';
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
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(localizedException(AppLocalizations.of(context), e)),
          ),
        );
      }
    }
  }

  Widget artifact(BuildContext context, Artifact a, String label) {
    final strings = AppLocalizations.of(context);
    final ready = files.has(a);
    final size = NumberFormat(
      '0.00',
      strings.localeName,
    ).format(a.bytes / 1073741824);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(label),
      subtitle: Text('$size GiB${ready ? " · ${strings.installed}" : ""}'),
      trailing: ready
          ? const Icon(Icons.check_circle_outline)
          : Wrap(
              children: [
                IconButton(
                  tooltip: strings.importArtifact(label.toLowerCase()),
                  icon: const Icon(Icons.folder_open_outlined),
                  onPressed: files.current == null
                      ? () => act(
                          context,
                          () => files.install(a, download: false),
                        )
                      : null,
                ),
                IconButton(
                  tooltip: strings.downloadArtifact(label.toLowerCase()),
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
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final factoryProfile = Profile(prompt: strings.defaultPrompt);
    return ListenableBuilder(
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
                      onPressed: () => act(context, files.cancel),
                      child: Text(strings.cancelTransfer),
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
                    Text(
                      m.label,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    Text(
                      m.isLiteRt
                          ? strings.instructionTuned
                          : 'HauhauCS Aggressive · GGUF',
                    ),
                    artifact(context, m.weights, strings.weights),
                    if (m.projector case final p?)
                      artifact(context, p, strings.imageProjector),
                    Wrap(
                      spacing: 6,
                      children: [
                        FilledButton.tonal(
                          onPressed:
                              files.has(m.weights) && files.current == null
                              ? () => act(context, () => choose(m))
                              : null,
                          child: Text(strings.newChat),
                        ),
                        TextButton(
                          onPressed: () => act(context, () async {
                            final defaults =
                                await db.savedDefaults(m.id) ?? factoryProfile;
                            if (!context.mounted) return;
                            final value = await editProfile(
                              context,
                              defaults,
                              strings.modelDefaults,
                              defaults: factoryProfile,
                            );
                            if (value != null) {
                              await db.saveDefaults(m.id, value);
                            }
                          }),
                          child: Text(strings.defaults),
                        ),
                        if (files.current == null &&
                            (files.has(m.weights) ||
                                (m.projector != null &&
                                    files.has(m.projector!))))
                          IconButton(
                            tooltip: strings.removeModel,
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
}
