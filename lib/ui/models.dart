import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../data/artifacts.dart';
import '../data/catalog.dart';
import '../data/chat_store.dart';
import '../l10n/app_localizations.dart';
import '../security/proprietary_vault.dart';
import '../speech/speech_service.dart';
import 'localized_problem.dart';
import 'settings.dart';

enum _ModelsFilter { all, catalog, custom, speech }

class ModelsView extends StatefulWidget {
  const ModelsView({
    super.key,
    required this.files,
    required this.db,
    required this.choose,
    required this.remove,
    this.speech,
  });
  final ArtifactStore files;
  final ChatStore db;
  final Future<void> Function(ChatModel) choose, remove;
  final SpeechService? speech;

  @override
  State<ModelsView> createState() => _ModelsViewState();
}

class _ModelsViewState extends State<ModelsView> {
  _ModelsFilter _filter = _ModelsFilter.all;

  ArtifactStore get files => widget.files;
  ChatStore get db => widget.db;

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

  Future<void> showAttestationDialog(BuildContext context) async {
    final strings = AppLocalizations.of(context);
    await showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(strings.deviceAttestation),
        content: FutureBuilder<AttestationReport>(
          future: files.vault.attest(),
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Text(localizedException(strings, snapshot.error!));
            }
            if (!snapshot.hasData) {
              return const SizedBox(
                height: 64,
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final report = snapshot.requireData;
            final strictOk = report.satisfies(AttestationPolicy.strictHardware);
            final standardOk = report.satisfies(
              AttestationPolicy.standardDevice,
            );
            return SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Security level: ${report.securityLevel}'),
                  Text('Hardware backed: ${report.hardwareBacked}'),
                  Text(
                    'Verified boot: ${report.verifiedBootState} (locked=${report.deviceLocked})',
                  ),
                  Text('Certificate chain: ${report.certificateChainLength}'),
                  Text(
                    'Emulator: ${report.isEmulator} · Debuggable: ${report.isDebuggable}',
                  ),
                  Text('Root indicators: ${report.rootIndicators.length}'),
                  if (report.appSigningCertSha256.isNotEmpty)
                    Text(
                      'APK Cert: ${report.appSigningCertSha256.substring(0, report.appSigningCertSha256.length.clamp(0, 16))}…',
                    ),
                  const Divider(),
                  Text('standardDevice policy: ${standardOk ? "PASS" : "FAIL"}'),
                  Text('strictHardware policy: ${strictOk ? "PASS" : "FAIL"}'),
                ],
              ),
            );
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: Text(strings.done),
          ),
        ],
      ),
    );
  }

  Future<void> addCustomModelDialog(BuildContext context) async {
    final strings = AppLocalizations.of(context);
    var name = '';
    var format = ModelFormat.gguf;
    var supportsMtp = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(strings.addCustomModel),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                onChanged: (v) => name = v,
                decoration: InputDecoration(
                  labelText: strings.modelDisplayName,
                ),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<ModelFormat>(
                initialValue: format,
                isExpanded: true,
                decoration: InputDecoration(labelText: strings.modelFormat),
                items: const [
                  DropdownMenuItem(
                    value: ModelFormat.gguf,
                    child: Text('GGUF (llama.cpp)'),
                  ),
                  DropdownMenuItem(
                    value: ModelFormat.liteRtLm,
                    child: Text('LiteRT-LM (.litertlm)'),
                  ),
                  DropdownMenuItem(
                    value: ModelFormat.pte,
                    child: Text('ExecuTorch (.pte)'),
                  ),
                ],
                onChanged: (v) => update(() => format = v!),
              ),
              if (format == ModelFormat.liteRtLm)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(strings.mtpTitle),
                  value: supportsMtp,
                  onChanged: (v) => update(() => supportsMtp = v == true),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(strings.importArtifact(strings.weights.toLowerCase())),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await act(context, () async {
      final created = await files.importCustomModel(
        format: format,
        displayName: name,
        supportsMtp: supportsMtp,
      );
      if (created != null) await db.saveCustomModel(created);
    });
  }

  Future<void> importProprietaryDialog(BuildContext context) async {
    final strings = AppLocalizations.of(context);
    var pass = '';
    var policy = AttestationPolicy.standardDevice;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(strings.importProprietary),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<AttestationPolicy>(
                initialValue: policy,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: strings.attestationPolicy,
                ),
                items: const [
                  DropdownMenuItem(
                    value: AttestationPolicy.standardDevice,
                    child: Text(
                      'Standard Device (Keystore + Signature)',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: AttestationPolicy.strictHardware,
                    child: Text(
                      'Strict Hardware (TEE/StrongBox + Boot)',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: AttestationPolicy.auditOnly,
                    child: Text(
                      'Audit Only (Log Attestation)',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                onChanged: (v) => update(() => policy = v!),
              ),
              const SizedBox(height: 8),
              TextFormField(
                onChanged: (v) => pass = v,
                obscureText: true,
                decoration: InputDecoration(
                  labelText: strings.passphraseOptional,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(strings.importProprietary),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await act(context, () async {
      final created = await files.importProprietaryModel(
        passphrase: pass.isEmpty ? null : pass,
        policyOverride: policy,
      );
      if (created != null) await db.saveCustomModel(created);
    });
  }

  Future<void> manageAdapters(BuildContext context, ChatModel model) =>
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) {
          final strings = AppLocalizations.of(dialog);
          String? importError;
          return StatefulBuilder(
            builder: (context, update) => ListenableBuilder(
              listenable: files,
              builder: (context, _) => PopScope(
                canPop: !files.importingAdapter,
                child: AlertDialog(
                  title: Text(strings.loraAdapters),
                  content: SizedBox(
                    width: 360,
                    child: FutureBuilder(
                      future: files.adapters(model),
                      builder: (context, snapshot) {
                        if (snapshot.hasError) {
                          return Text(
                            localizedException(strings, snapshot.error!),
                          );
                        }
                        final adapters = snapshot.data;
                        return SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(strings.loraImportHint),
                              if (importError != null) Text(importError!),
                              if (adapters == null || files.importingAdapter)
                                const LinearProgressIndicator(),
                              for (final adapter in adapters ?? <LoraAdapter>[])
                                ListTile(
                                  title: Text(adapter.label),
                                  trailing: IconButton(
                                    tooltip: strings.remove,
                                    icon: const Icon(Icons.delete_outline),
                                    onPressed: files.isBusy
                                        ? null
                                        : () => act(dialog, () async {
                                            final confirmed =
                                                await showDialog<bool>(
                                                  context: dialog,
                                                  builder: (confirm) => AlertDialog(
                                                    title: Text(
                                                      strings.removeLoraConfirm,
                                                    ),
                                                    actions: [
                                                      TextButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                              confirm,
                                                              false,
                                                            ),
                                                        child: Text(
                                                          strings.cancel,
                                                        ),
                                                      ),
                                                      FilledButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                              confirm,
                                                              true,
                                                            ),
                                                        child: Text(
                                                          strings.remove,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                );
                                            if (confirmed == true) {
                                              await files.removeAdapter(
                                                model,
                                                adapter.id,
                                              );
                                            }
                                          }),
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                  actions: [
                    if (files.importingAdapter)
                      TextButton(
                        onPressed: () => act(dialog, files.cancel),
                        child: Text(strings.cancelTransfer),
                      ),
                    TextButton(
                      onPressed: files.importingAdapter
                          ? null
                          : () => Navigator.pop(dialog),
                      child: Text(strings.done),
                    ),
                    FilledButton(
                      onPressed: files.isBusy
                          ? null
                          : () async {
                              update(() => importError = null);
                              try {
                                await files.importAdapter(model);
                              } catch (error) {
                                if (context.mounted) {
                                  update(
                                    () => importError = localizedException(
                                      strings,
                                      error,
                                    ),
                                  );
                                }
                              }
                            },
                      child: Text(strings.importLora),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );

  Future<void> manageDrafters(BuildContext context, ChatModel model) =>
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) {
          final strings = AppLocalizations.of(dialog);
          String? importError;
          return StatefulBuilder(
            builder: (context, update) => ListenableBuilder(
              listenable: files,
              builder: (context, _) => PopScope(
                canPop: !files.importingDrafter,
                child: AlertDialog(
                  title: Text(strings.draftModels),
                  content: SizedBox(
                    width: 360,
                    child: FutureBuilder(
                      future: files.drafters(model),
                      builder: (context, snapshot) {
                        if (snapshot.hasError) {
                          return Text(
                            localizedException(strings, snapshot.error!),
                          );
                        }
                        final drafters = snapshot.data;
                        return SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(strings.drafterImportHint),
                              if (importError != null) Text(importError!),
                              if (drafters == null || files.importingDrafter)
                                const LinearProgressIndicator(),
                              for (final d in drafters ?? <DraftModel>[])
                                ListTile(
                                  title: Text(d.label),
                                  subtitle: Text(
                                    '${(d.bytes / 1048576).toStringAsFixed(1)} MiB',
                                  ),
                                  trailing: IconButton(
                                    tooltip: strings.remove,
                                    icon: const Icon(Icons.delete_outline),
                                    onPressed: files.isBusy
                                        ? null
                                        : () => act(dialog, () async {
                                            final confirmed =
                                                await showDialog<bool>(
                                                  context: dialog,
                                                  builder: (confirm) => AlertDialog(
                                                    title: Text(
                                                      strings
                                                          .removeDrafterConfirm,
                                                    ),
                                                    actions: [
                                                      TextButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                              confirm,
                                                              false,
                                                            ),
                                                        child: Text(
                                                          strings.cancel,
                                                        ),
                                                      ),
                                                      FilledButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                              confirm,
                                                              true,
                                                            ),
                                                        child: Text(
                                                          strings.remove,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                );
                                            if (confirmed == true) {
                                              await files.removeDrafter(
                                                model,
                                                d.id,
                                              );
                                            }
                                          }),
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                  actions: [
                    if (files.importingDrafter)
                      TextButton(
                        onPressed: () => act(dialog, files.cancel),
                        child: Text(strings.cancelTransfer),
                      ),
                    TextButton(
                      onPressed: files.importingDrafter
                          ? null
                          : () => Navigator.pop(dialog),
                      child: Text(strings.done),
                    ),
                    FilledButton(
                      onPressed: files.isBusy
                          ? null
                          : () async {
                              update(() => importError = null);
                              try {
                                await files.importDrafter(model);
                              } catch (error) {
                                if (context.mounted) {
                                  update(
                                    () => importError = localizedException(
                                      strings,
                                      error,
                                    ),
                                  );
                                }
                              }
                            },
                      child: Text(strings.importDrafter),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );

  Widget artifact(
    BuildContext context,
    Artifact a,
    String label, {
    ChatModel? onnxModel,
  }) {
    final strings = AppLocalizations.of(context);
    final ready = files.has(a);
    final partial = files.partialBytes(a);
    final enabled = !files.isBusy;
    final decimal = NumberFormat('0.00', strings.localeName);
    final size = a.bytes >= 1073741824
        ? '${decimal.format(a.bytes / 1073741824)} GiB'
        : '${decimal.format(a.bytes / 1048576)} MiB';
    final downloaded = partial >= 1073741824
        ? '${decimal.format(partial / 1073741824)} GiB'
        : '${decimal.format(partial / 1048576)} MiB';
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(label),
      subtitle: Text(
        [
          size,
          if (ready) strings.installed,
          if (partial > 0) strings.partialDownload(downloaded),
        ].join(' · '),
      ),
      trailing: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (ready)
            const Icon(Icons.check_circle_outline)
          else ...[
            if (onnxModel == null)
              IconButton(
                tooltip: strings.importArtifact(label.toLowerCase()),
                icon: const Icon(Icons.folder_open_outlined),
                onPressed: enabled
                    ? () => act(context, () => files.install(a, download: false))
                    : null,
              ),
            if (a.url != null)
              IconButton(
                tooltip: partial > 0
                    ? strings.resumeDownload
                    : strings.downloadArtifact(label.toLowerCase()),
                icon: const Icon(Icons.download_outlined),
                onPressed: enabled
                    ? () => act(context, () => files.install(a, download: true))
                    : null,
              )
            else if (onnxModel?.huggingFaceRepo != null)
              IconButton(
                tooltip: strings.downloadArtifact(label.toLowerCase()),
                icon: const Icon(Icons.download_outlined),
                onPressed: enabled
                    ? () => act(
                        context,
                        () => files.installOnnxFromHuggingFace(onnxModel!),
                      )
                    : null,
              ),
          ],
          if (partial > 0)
            IconButton(
              tooltip: strings.discardDownload,
              icon: const Icon(Icons.delete_outline),
              onPressed: enabled
                  ? () => act(context, () async {
                      final confirmed = await showDialog<bool>(
                        context: context,
                        builder: (dialog) => AlertDialog(
                          title: Text(strings.discardDownloadConfirm),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(dialog, false),
                              child: Text(strings.cancel),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(dialog, true),
                              child: Text(strings.discardDownload),
                            ),
                          ],
                        ),
                      );
                      if (confirmed == true) files.discardPartial(a);
                    })
                  : null,
            ),
        ],
      ),
    );
  }

  Widget _speechSection(BuildContext context, SpeechService speech) {
    final strings = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: speech,
      builder: (context, _) => Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                strings.speechFilter,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 6),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(strings.voiceMode),
                value: speech.autoSpeak,
                onChanged: speech.setAutoSpeak,
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(strings.handsFreeVoice),
                value: speech.handsFreeVoice,
                onChanged: speech.setHandsFreeVoice,
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  '${strings.speechRate}: ${speech.speechRate.toStringAsFixed(2)}x',
                ),
                subtitle: Slider(
                  value: speech.speechRate,
                  min: 0.5,
                  max: 2.0,
                  divisions: 15,
                  onChanged: speech.setSpeechRate,
                ),
              ),
              if (speech.installingSpeechModel)
                LinearProgressIndicator(value: speech.speechInstallProgress),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  OutlinedButton.icon(
                    onPressed: speech.installingSpeechModel
                        ? null
                        : () => act(context, speech.installNeuralStt),
                    icon: Icon(
                      speech.neuralSttInstalled
                          ? Icons.check_circle_outline
                          : Icons.mic_outlined,
                    ),
                    label: Text(strings.installNeuralStt),
                  ),
                  OutlinedButton.icon(
                    onPressed: speech.installingSpeechModel
                        ? null
                        : () => act(context, speech.installNeuralTts),
                    icon: Icon(
                      speech.neuralTtsInstalled
                          ? Icons.check_circle_outline
                          : Icons.record_voice_over_outlined,
                    ),
                    label: Text(strings.installNeuralTts),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppLocalizations.of(context);
    final factoryProfile = Profile(prompt: strings.defaultPrompt);
    return ListenableBuilder(
      listenable: files,
      builder: (context, _) {
        final models = switch (_filter) {
          _ModelsFilter.all => files.allModels,
          _ModelsFilter.catalog => catalog,
          _ModelsFilter.custom => files.customModels,
          _ModelsFilter.speech => const <ChatModel>[],
        };
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                ChoiceChip(
                  label: Text(strings.allFilter),
                  selected: _filter == _ModelsFilter.all,
                  onSelected: (_) => setState(() => _filter = _ModelsFilter.all),
                ),
                ChoiceChip(
                  label: Text(strings.catalogFilter),
                  selected: _filter == _ModelsFilter.catalog,
                  onSelected: (_) =>
                      setState(() => _filter = _ModelsFilter.catalog),
                ),
                ChoiceChip(
                  label: Text(strings.customVaultFilter),
                  selected: _filter == _ModelsFilter.custom,
                  onSelected: (_) =>
                      setState(() => _filter = _ModelsFilter.custom),
                ),
                if (widget.speech != null)
                  ChoiceChip(
                    label: Text(strings.speechFilter),
                    selected: _filter == _ModelsFilter.speech,
                    onSelected: (_) =>
                        setState(() => _filter = _ModelsFilter.speech),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton.icon(
                  onPressed: files.isBusy
                      ? null
                      : () => addCustomModelDialog(context),
                  icon: const Icon(Icons.add_box_outlined, size: 18),
                  label: Text(strings.addCustomModel),
                ),
                OutlinedButton.icon(
                  onPressed: files.isBusy
                      ? null
                      : () => importProprietaryDialog(context),
                  icon: const Icon(Icons.verified_user_outlined, size: 18),
                  label: Text(strings.importProprietary),
                ),
                TextButton.icon(
                  onPressed: () => showAttestationDialog(context),
                  icon: const Icon(Icons.security_outlined, size: 18),
                  label: Text(strings.deviceAttestation),
                ),
              ],
            ),
            if (files.current case final a?)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    children: [
                      Text(a.name),
                      if (files.verifying) Text(strings.verifyingDownload),
                      LinearProgressIndicator(
                        value: files.verifying ? null : files.progress,
                      ),
                      TextButton(
                        onPressed: () => act(context, files.cancel),
                        child: Text(strings.cancelTransfer),
                      ),
                    ],
                  ),
                ),
              ),
            if (_filter == _ModelsFilter.speech && widget.speech != null)
              _speechSection(context, widget.speech!),
            for (final m in models)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (m.isProprietary)
                            const Padding(
                              padding: EdgeInsets.only(right: 6),
                              child: Icon(Icons.shield_outlined, size: 18),
                            ),
                          Expanded(
                            child: Text(
                              m.label,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                        ],
                      ),
                      Text([m.edition, m.engine.label].nonNulls.join(' · ')),
                      artifact(
                        context,
                        m.weights,
                        strings.weights,
                        onnxModel: m.format == ModelFormat.onnx ? m : null,
                      ),
                      if (m.projector case final p?)
                        artifact(context, p, strings.imageProjector),
                      if (m.tokenizer case final tokenizer?)
                        artifact(context, tokenizer, strings.tokenizer),
                      Wrap(
                        spacing: 6,
                        children: [
                          FilledButton.tonal(
                            onPressed: files.ready(m) && !files.isBusy
                                ? () => act(context, () => widget.choose(m))
                                : null,
                            child: Text(strings.newChat),
                          ),
                          TextButton(
                            onPressed: () => act(context, () async {
                              final defaults =
                                  await db.savedDefaults(m.id) ??
                                  factoryProfile;
                              final adapters = m.supportsLora
                                  ? await files.adapters(m)
                                  : null;
                              final drafters = m.supportsExternalDrafter
                                  ? await files.drafters(m)
                                  : null;
                              if (!context.mounted) return;
                              final value = await editProfile(
                                context,
                                defaults,
                                strings.modelDefaults,
                                defaults: factoryProfile,
                                supportsMtp: m.supportsMtp,
                                supportsLlamaSpeculative:
                                    m.supportsExternalDrafter,
                                supportsNpu: m.supportsNpu,
                                supportsLlamaTuning:
                                    m.format == ModelFormat.gguf,
                                adapters: adapters,
                                drafters: drafters,
                                execuTorch:
                                    m.engine == InferenceEngine.execuTorch,
                              );
                              if (value != null) {
                                await db.saveDefaults(m.id, value);
                              }
                            }),
                            child: Text(strings.defaults),
                          ),
                          if (m.supportsLora)
                            TextButton(
                              onPressed: files.isBusy
                                  ? null
                                  : () => manageAdapters(context, m),
                              child: Text(strings.loraAdapters),
                            ),
                          if (m.supportsExternalDrafter)
                            TextButton(
                              onPressed: files.isBusy
                                  ? null
                                  : () => manageDrafters(context, m),
                              child: Text(strings.draftModels),
                            ),
                          if (m.isCustom &&
                              !m.isProprietary &&
                              m.format == ModelFormat.gguf &&
                              m.projector == null)
                            TextButton(
                              onPressed: files.isBusy
                                  ? null
                                  : () => act(context, () async {
                                      final updated = await files
                                          .importCustomProjector(m);
                                      if (updated != null) {
                                        await db.saveCustomModel(updated);
                                      }
                                    }),
                              child: Text(strings.importProjector),
                            ),
                          if (!files.isBusy &&
                              (files.has(m.weights) ||
                                  m.isCustom ||
                                  (m.projector != null &&
                                      files.has(m.projector!)) ||
                                  (m.tokenizer != null &&
                                      files.has(m.tokenizer!))))
                            IconButton(
                              tooltip: strings.removeModel,
                              onPressed: () =>
                                  act(context, () => widget.remove(m)),
                              icon: const Icon(Icons.delete_outline),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
