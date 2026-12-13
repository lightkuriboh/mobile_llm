import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../inference/runtime.dart';
import '../inference/system_health.dart';
import '../l10n/app_localizations.dart';
import 'localized_problem.dart';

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
  bool _unloading = false;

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
    // Avoid sampling during active generation so SystemHealthSession CPU deltas
    // are not perturbed.
    if (widget.runtime.residentModel.value?.status ==
        ResidentModelStatus.generating) {
      return;
    }
    _refreshRam();
  }

  Future<void> _refreshRam() async {
    final sample = await widget.healthService.snapshot();
    if (mounted) setState(() => _ram = sample);
  }

  Future<void> _handleUnload() async {
    if (_unloading) return;
    setState(() => _unloading = true);
    try {
      await widget.onUnload();
    } finally {
      if (mounted) {
        setState(() => _unloading = false);
        await _refreshRam();
      }
    }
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
        final loading = info?.status == ResidentModelStatus.loading;
        final generating = info?.status == ResidentModelStatus.generating;
        final canUnload =
            info != null &&
            !widget.busy &&
            !_unloading &&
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
                      tooltip: 'Refresh RAM',
                      icon: const Icon(Icons.refresh, size: 18),
                      onPressed: generating ? null : _refreshRam,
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
                  Wrap(
                    spacing: 12,
                    runSpacing: 4,
                    alignment: WrapAlignment.spaceBetween,
                    children: [
                      Text(
                        '${strings.appRamUsed}: ${_formatMb(ram.appRssMb)}',
                        style: Theme.of(context).textTheme.labelMedium,
                      ),
                      if (ram.deviceAvailRamMb != null)
                        Text(
                          '${strings.deviceRamFree}: ${_formatMb(ram.deviceAvailRamMb!)}'
                          '${ram.deviceTotalRamMb != null ? ' / ${_formatMb(ram.deviceTotalRamMb!)}' : ''}',
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                    ],
                  ),
                  if (ram.deviceTotalRamMb != null &&
                      ram.deviceTotalRamMb! > 0 &&
                      ram.deviceAvailRamMb != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: LinearProgressIndicator(
                        value:
                            ((ram.deviceTotalRamMb! - ram.deviceAvailRamMb!) /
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
                        onPressed: canUnload ? _handleUnload : null,
                        icon: const Icon(Icons.stop_circle_outlined, size: 18),
                        label: Text(strings.unloadFromRam),
                      ),
                    if (widget.onManage != null)
                      FilledButton.tonalIcon(
                        onPressed: widget.busy || loading || generating
                            ? null
                            : widget.onManage,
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
  ValueListenable<bool>? busyListenable,
  required Future<void> Function(ChatModel model) onLoadModel,
  required Future<void> Function() onUnload,
  SystemHealthService healthService = const SystemHealthService(),
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => _MemoryManagerSheetBody(
      runtime: runtime,
      files: files,
      initialBusy: busy,
      busyListenable: busyListenable,
      onLoadModel: onLoadModel,
      onUnload: onUnload,
      healthService: healthService,
    ),
  );
}

class _MemoryManagerSheetBody extends StatefulWidget {
  const _MemoryManagerSheetBody({
    required this.runtime,
    required this.files,
    required this.initialBusy,
    required this.busyListenable,
    required this.onLoadModel,
    required this.onUnload,
    required this.healthService,
  });

  final ResidentModelRuntime runtime;
  final ArtifactStore files;
  final bool initialBusy;
  final ValueListenable<bool>? busyListenable;
  final Future<void> Function(ChatModel model) onLoadModel;
  final Future<void> Function() onUnload;
  final SystemHealthService healthService;

  @override
  State<_MemoryManagerSheetBody> createState() =>
      _MemoryManagerSheetBodyState();
}

class _MemoryManagerSheetBodyState extends State<_MemoryManagerSheetBody> {
  bool _actionBusy = false;
  String? _error;

  Future<void> _runAction(Future<void> Function() action) async {
    if (_actionBusy) return;
    final strings = AppLocalizations.of(context);
    setState(() {
      _actionBusy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) {
        setState(() => _error = localizedException(strings, error));
      }
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final listenables = <Listenable>[
      widget.runtime.residentModel,
      widget.files,
      if (widget.busyListenable != null) widget.busyListenable!,
    ];
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
        child: ListenableBuilder(
          listenable: Listenable.merge(listenables),
          builder: (context, _) {
            final active = widget.runtime.residentModel.value;
            final installed = widget.files.allModels
                .where(widget.files.ready)
                .toList();
            final externalBusy =
                widget.busyListenable?.value ?? widget.initialBusy;
            final loading = active?.status == ResidentModelStatus.loading;
            final generating =
                externalBusy ||
                _actionBusy ||
                active?.status == ResidentModelStatus.generating;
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
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  ResidentModelCard(
                    runtime: widget.runtime,
                    busy: generating,
                    onUnload: () => _runAction(widget.onUnload),
                    healthService: widget.healthService,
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
                                    : () => _runAction(widget.onUnload),
                                child: Text(strings.unloadFromRam),
                              )
                            : FilledButton.tonal(
                                onPressed: generating || loading
                                    ? null
                                    : () => _runAction(
                                        () => widget.onLoadModel(candidate),
                                      ),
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
  }
}
