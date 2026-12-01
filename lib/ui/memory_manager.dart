import 'package:flutter/material.dart';

import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../inference/runtime.dart';
import '../inference/system_health.dart';
import '../l10n/app_localizations.dart';

String _formatMb(double mb) => mb >= 1024
    ? '${(mb / 1024).toStringAsFixed(2)} GB'
    : '${mb.toStringAsFixed(0)} MB';

/// Displays which LLM is currently resident in RAM along with live App RAM
/// occupied, Device RAM left, and quick Unload / Refresh actions.
class ResidentModelCard extends StatefulWidget {
  const ResidentModelCard({
    super.key,
    required this.runtime,
    required this.busy,
    required this.onUnload,
    this.onManage,
    this.healthService = const SystemHealthService(),
  });

  final ResidentModelRuntime runtime;
  final bool busy;
  final Future<void> Function() onUnload;
  final VoidCallback? onManage;
  final SystemHealthService healthService;

  @override
  State<ResidentModelCard> createState() => _ResidentModelCardState();
}

class _ResidentModelCardState extends State<ResidentModelCard> {
  HealthSample? _ram;

  @override
  void initState() {
    super.initState();
    widget.runtime.residentModel.addListener(_onResidentChange);
    _refreshRam();
  }

  @override
  void didUpdateWidget(covariant ResidentModelCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.runtime != widget.runtime) {
      oldWidget.runtime.residentModel.removeListener(_onResidentChange);
      widget.runtime.residentModel.addListener(_onResidentChange);
      _refreshRam();
    }
  }

  @override
  void dispose() {
    widget.runtime.residentModel.removeListener(_onResidentChange);
    super.dispose();
  }

  void _onResidentChange() {
    _refreshRam();
  }

  Future<void> _refreshRam() async {
    final sample = await widget.healthService.snapshot();
    if (mounted) setState(() => _ram = sample);
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final colors = Theme.of(context).colorScheme;
    return ValueListenableBuilder<ResidentModelInfo?>(
      valueListenable: widget.runtime.residentModel,
      builder: (context, info, _) {
        final statusLabel = switch (info?.status) {
          ResidentModelStatus.loading => strings.loadingInRam,
          ResidentModelStatus.generating => strings.generating,
          ResidentModelStatus.loaded => strings.loadedInRam,
          null => strings.noModelInRam,
        };
        final dotColor = switch (info?.status) {
          ResidentModelStatus.loaded => Colors.green,
          ResidentModelStatus.generating => colors.primary,
          ResidentModelStatus.loading => Colors.amber,
          null => colors.outline,
        };
        final canUnload =
            info != null &&
            !widget.busy &&
            info.status == ResidentModelStatus.loaded;

        return Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.circle, size: 10, color: dotColor),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        info == null
                            ? strings.noModelInRam
                            : '${strings.memoryManager}: ${info.modelLabel}',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: strings.memoryManager,
                      icon: const Icon(Icons.refresh, size: 18),
                      onPressed: _refreshRam,
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                if (info != null)
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      Chip(
                        visualDensity: VisualDensity.compact,
                        label: Text(statusLabel),
                      ),
                      Chip(
                        visualDensity: VisualDensity.compact,
                        label: Text(
                          '${info.engine.label} · ${info.backend.toUpperCase()}',
                        ),
                      ),
                      if (info.kvCacheType != null)
                        Chip(
                          visualDensity: VisualDensity.compact,
                          label: Text('KV ${info.kvCacheType!.toUpperCase()}'),
                        ),
                      if (info.contextWindow != null)
                        Chip(
                          visualDensity: VisualDensity.compact,
                          label: Text('Ctx ${info.contextWindow}'),
                        ),
                      if (info.activeLoras.isNotEmpty)
                        Chip(
                          visualDensity: VisualDensity.compact,
                          label: Text('LoRA ×${info.activeLoras.length}'),
                        ),
                    ],
                  )
                else
                  Text(
                    strings.activeInRamHint,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                if (_ram case final ram?) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${strings.appRamUsed}: ${_formatMb(ram.appRssMb)}',
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                      ),
                      if (ram.deviceAvailRamMb != null)
                        Text(
                          '${strings.deviceRamFree}: ${_formatMb(ram.deviceAvailRamMb!)}'
                          '${ram.deviceTotalRamMb != null ? ' / ${_formatMb(ram.deviceTotalRamMb!)}' : ''}',
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                    ],
                  ),
                  if (ram.deviceTotalRamMb != null && ram.deviceTotalRamMb! > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: LinearProgressIndicator(
                        value:
                            ((ram.deviceTotalRamMb! -
                                        (ram.deviceAvailRamMb ?? 0)) /
                                    ram.deviceTotalRamMb!)
                                .clamp(0.0, 1.0),
                      ),
                    ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    if (info != null)
                      OutlinedButton.icon(
                        onPressed: canUnload ? widget.onUnload : null,
                        icon: const Icon(Icons.stop_circle_outlined, size: 18),
                        label: Text(strings.unloadFromRam),
                      ),
                    if (widget.onManage != null)
                      FilledButton.tonalIcon(
                        onPressed: widget.busy ? null : widget.onManage,
                        icon: const Icon(Icons.memory, size: 18),
                        label: Text(strings.switchInRam),
                      ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Opens a bottom sheet letting the user inspect the model currently resident
/// in RAM, unload it to free memory, or start/switch another installed model.
Future<void> showMemoryManagerSheet(
  BuildContext context, {
  required ResidentModelRuntime runtime,
  required ArtifactStore files,
  required bool busy,
  required Future<void> Function(ChatModel model) onLoadModel,
  required Future<void> Function() onUnload,
  SystemHealthService healthService = const SystemHealthService(),
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) {
      final strings = AppLocalizations.of(sheetContext);
      final installed = files.allModels.where(files.ready).toList();
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: ValueListenableBuilder<ResidentModelInfo?>(
            valueListenable: runtime.residentModel,
            builder: (context, active, _) {
              final loading = active?.status == ResidentModelStatus.loading;
              final generating =
                  busy || active?.status == ResidentModelStatus.generating;
              return SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      strings.memoryManager,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      strings.activeInRamHint,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 10),
                    ResidentModelCard(
                      runtime: runtime,
                      busy: generating,
                      onUnload: onUnload,
                      healthService: healthService,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      strings.otherInstalledModels,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 6),
                    if (installed.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Text(strings.modelRequired),
                      )
                    else
                      for (final candidate in installed)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            active?.modelId == candidate.id
                                ? Icons.check_circle
                                : Icons.memory_outlined,
                            color: active?.modelId == candidate.id
                                ? Colors.green
                                : null,
                          ),
                          title: Text(candidate.label),
                          subtitle: Text(
                            [candidate.engine.label, candidate.edition]
                                .nonNulls
                                .join(' · '),
                          ),
                          trailing: active?.modelId == candidate.id
                              ? OutlinedButton(
                                  onPressed: generating || loading
                                      ? null
                                      : onUnload,
                                  child: Text(strings.unloadFromRam),
                                )
                              : FilledButton.tonal(
                                  onPressed: generating || loading
                                      ? null
                                      : () => onLoadModel(candidate),
                                  child: Text(
                                    active == null
                                        ? strings.loadIntoRam
                                        : strings.switchInRam,
                                  ),
                                ),
                        ),
                  ],
                ),
              );
            },
          ),
        ),
      );
    },
  );
}
