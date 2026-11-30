import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
// The pinned llama.cpp SDK has a bounded GGUF reader but does not export it.
// ignore: implementation_imports
import 'package:llamadart/src/core/image/image_model_classifier.dart';

import '../application/app_problem.dart';
import '../security/proprietary_vault.dart';
import 'catalog.dart';

typedef LoraAdapter = ({String id, String label});
typedef DraftModel = ({String id, String label, int bytes});

/// Metadata extracted from a GGUF header during custom sideloading.
typedef GgufInspection = ({
  String architecture,
  String? name,
  bool isAdapter,
  bool isProjector,
  bool hasVision,
  bool hasAudio,
});

class ArtifactStore extends ChangeNotifier {
  ArtifactStore(this.root, {ProprietaryVaultService? vault})
    : vault = vault ?? const ProprietaryVaultService() {
    channel.setMethodCallHandler((call) async {
      if (call.method == 'progress' && current != null) {
        final denom = current!.bytes > 0 ? current!.bytes : 1;
        progress = ((call.arguments as int) / denom).clamp(0.0, 1.0);
        notifyListeners();
      }
    });
  }

  final Directory root;
  final ProprietaryVaultService vault;
  static const channel = MethodChannel('pocket/files');
  Artifact? current;
  bool importingAdapter = false;
  bool importingDrafter = false;
  bool importingCustom = false;
  bool get isBusy =>
      current != null ||
      importingAdapter ||
      importingDrafter ||
      importingCustom;

  static final _shaId = RegExp(r'^[0-9a-f]{64}$');
  static const _maxAdapterBytes = 512 * 1024 * 1024;
  static const _maxDrafterBytes = 2 * 1024 * 1024 * 1024;
  static const _maxCustomModelBytes = 24 * 1024 * 1024 * 1024;

  double progress = 0;
  HttpClient? _client;
  ReceivePort? _verification;
  bool get verifying => _verification != null;
  bool _cancelled = false;

  final List<ChatModel> _customModels = [];
  List<ChatModel> get customModels => List.unmodifiable(_customModels);
  List<ChatModel> get allModels => [...catalog, ..._customModels];

  void setCustomModels(Iterable<ChatModel> models) {
    _customModels
      ..clear()
      ..addAll(models);
    notifyListeners();
  }

  void addCustomModel(ChatModel model) {
    _customModels.removeWhere((m) => m.id == model.id);
    _customModels.add(model);
    notifyListeners();
  }

  void removeCustomModelEntry(String id) {
    _customModels.removeWhere((m) => m.id == id);
    notifyListeners();
  }

  ChatModel? findModel(String id) {
    for (final m in allModels) {
      if (m.id == id) return m;
    }
    return null;
  }

  File file(Artifact a) {
    if (a.name.startsWith('/')) return File(a.name);
    return File('${root.path}/${a.name}');
  }

  bool has(Artifact a) => file(a).existsSync();

  bool ready(ChatModel model) {
    if (model.isProprietary) return has(model.weights);
    if (model.format == ModelFormat.onnx) {
      return has(model.weights);
    }
    return has(model.weights) &&
        (model.tokenizer == null || has(model.tokenizer!));
  }

  bool vision(ChatModel model) =>
      model.embeddedVision ||
      switch (model.projector) {
        final projector? => has(projector),
        null => false,
      };

  bool audio(ChatModel model) =>
      model.embeddedAudio ||
      (model.hasAudioProjector &&
          model.projector != null &&
          has(model.projector!));

  File _partial(Artifact a) => File('${file(a).path}.download');

  int partialBytes(Artifact a) {
    final stage = _partial(a);
    return stage.existsSync() ? stage.lengthSync() : 0;
  }

  void discardPartial(Artifact a) {
    if (isBusy) return;
    final stage = _partial(a);
    if (stage.existsSync()) stage.deleteSync();
    notifyListeners();
  }

  Future<void> cancel() async {
    _cancelled = true;
    _client?.close(force: true);
    _verification?.sendPort.send(null);
    await channel.invokeMethod<void>('cancel');
  }

  // Call only on a staged copy whose size and digest have been verified.
  Future<void> prepareVerifiedImport(Artifact artifact, File staged) async {
    final alternate = artifact.alternateImport;
    if (alternate == null || await staged.length() != alternate.bytes) return;
    final header = await staged.open(mode: FileMode.append);
    try {
      await header.setPosition(alternate.tokenTypeOffset);
      final field = await header.read(4);
      if (field.length != 4 ||
          ByteData.sublistView(field).getUint32(0, Endian.little) != 4) {
        throw const AppProblem(Problem.verificationFailed);
      }
      // GGUF UINT32 (4) and INT32 (5) encode these small positive token
      // type values identically. Only the declared element type changes.
      await header.setPosition(alternate.tokenTypeOffset);
      await header.writeFrom(const [5, 0, 0, 0]);
      await header.flush();
    } finally {
      await header.close();
    }
  }

  Future<void> install(Artifact a, {required bool download}) async {
    if (isBusy || has(a)) return;
    final url = a.url;
    if (download && url == null) {
      throw const AppProblem(Problem.downloadFailed);
    }
    current = a;
    progress = 0;
    _cancelled = false;
    notifyListeners();
    final target = file(a);
    final stage = download ? _partial(a) : File('${target.path}.import');
    try {
      await target.parent.create(recursive: true);
      var offset = download && await stage.exists() ? await stage.length() : 0;
      if (offset > a.bytes) {
        await stage.delete();
        offset = 0;
      }
      final space = await channel.invokeMethod<int>('space');
      if (_cancelled) return;
      if (offset != a.bytes &&
          space != null &&
          space < a.bytes - offset + 64 * 1024 * 1024) {
        throw const AppProblem(Problem.notEnoughSpace);
      }
      if (download) {
        if (offset != a.bytes) {
          await _download(a, Uri.parse(url!), stage, offset);
        }
        if (_cancelled) return;
        final length = await stage.length();
        if (_cancelled) return;
        if (length < a.bytes) {
          throw const AppProblem(Problem.downloadFailed);
        }
        final digest = await _verify(stage);
        if (_cancelled) return;
        if (digest != a.sha) {
          await stage.delete();
          throw const AppProblem(Problem.verificationFailed);
        }
      } else {
        final uri = await channel.invokeMethod<String>('pick');
        if (uri == null || _cancelled) return;
        final alternate = a.alternateImport;
        await channel.invokeMethod<void>('copy', {
          'uri': uri,
          'destination': stage.path,
          'sha': a.sha,
          'bytes': a.bytes,
          if (alternate != null) ...{
            'alternateBytes': alternate.bytes,
            'alternateSha': alternate.sha,
          },
        });
        if (!_cancelled) await prepareVerifiedImport(a, stage);
      }
      if (!_cancelled) await stage.rename(target.path);
    } on Object catch (error) {
      if (_cancelled) return;
      if (error is AppProblem || error is PlatformException) rethrow;
      debugPrint(error.toString());
      throw AppProblem(
        download ? Problem.downloadFailed : Problem.importFailed,
      );
    } finally {
      _client?.close(force: true);
      _client = null;
      if (!download && await stage.exists()) await stage.delete();
      current = null;
      notifyListeners();
    }
  }

  /// Downloads an ONNX Runtime GenAI model directory from Hugging Face using
  /// `flutter_edge_ai`'s built-in resolver and links it under `models/onnx/`.
  Future<void> installOnnxFromHuggingFace(ChatModel model) async {
    final repo = model.huggingFaceRepo;
    if (isBusy || repo == null) return;
    current = model.weights;
    progress = 0;
    _cancelled = false;
    notifyListeners();
    try {
      await edge.FlutterEdgeAi.installModel(
            modelType: switch (model.family) {
              ModelFamily.gemma4 => edge.ModelType.gemma4,
              ModelFamily.gemma3 => edge.ModelType.gemmaIt,
              ModelFamily.qwen3 => edge.ModelType.qwen3,
              ModelFamily.qwen35 => edge.ModelType.qwen35,
              ModelFamily.phi => edge.ModelType.general,
              _ => edge.ModelType.general,
            },
            fileType: edge.ModelFileType.onnx,
          )
          .fromHuggingFace(repo)
          .withProgress((p) {
            progress = (p / 100).clamp(0.0, 1.0);
            notifyListeners();
          })
          .install();
      final manager = edge.FlutterEdgeAiPlugin.instance.modelManager;
      final active = manager.activeInferenceModel;
      final paths = active == null
          ? null
          : await manager.getModelFilePaths(active);
      final installedPath = paths?.values.firstOrNull;
      if (installedPath != null && !_cancelled) {
        final marker = file(model.weights);
        await marker.parent.create(recursive: true);
        final sourceConfig = File(
          '${File(installedPath).parent.path}/genai_config.json',
        );
        if (await sourceConfig.exists()) {
          await marker.writeAsString(File(installedPath).parent.path);
        }
      }
    } on Object catch (error) {
      if (_cancelled) return;
      debugPrint('ONNX download failed: $error');
      throw AppProblem(Problem.downloadFailed, error.toString());
    } finally {
      current = null;
      notifyListeners();
    }
  }

  /// Inspects a GGUF v3 file's bounded metadata header.
  static Future<GgufInspection> inspectGguf(File file) async {
    final input = await file.open();
    try {
      final header = await input.read(16);
      if (header.length != 16 ||
          header[0] != 0x47 ||
          header[1] != 0x47 ||
          header[2] != 0x55 ||
          header[3] != 0x46) {
        throw const FormatException('Not a valid GGUF file');
      }
      final fields = ByteData.sublistView(header);
      if (fields.getUint32(4, Endian.little) != 3 ||
          fields.getUint64(8, Endian.little) <= 0) {
        throw const FormatException('Expected GGUF v3 with tensors');
      }
      final metadata = await readGgufMetadata((offset, length) async {
        await input.setPosition(offset);
        return input.read(length);
      }, maxBytes: 32 * 1024 * 1024);
      final arch = (metadata['general.architecture'] as String?) ?? 'general';
      final name = metadata['general.name'] as String?;
      final type = (metadata['general.type'] as String?) ?? 'model';
      final isProjector = arch == 'clip' || type == 'mmproj';
      final hasVision = metadata['clip.has_vision_encoder'] == true;
      final hasAudio = metadata['clip.has_audio_encoder'] == true;
      return (
        architecture: arch,
        name: name?.trim().isNotEmpty == true ? name!.trim() : null,
        isAdapter: type == 'adapter' && metadata['adapter.type'] == 'lora',
        isProjector: isProjector,
        hasVision: hasVision,
        hasAudio: hasAudio,
      );
    } finally {
      await input.close();
    }
  }

  /// Imports any local standard sideload model (GGUF, LiteRT-LM, ExecuTorch PTE)
  /// via SAF document picker without requiring a hardcoded catalog SHA-256.
  Future<ChatModel?> importCustomModel({
    required ModelFormat format,
    required String displayName,
    ModelFamily? familyOverride,
    bool supportsMtp = false,
    bool embeddedVision = false,
    bool embeddedAudio = false,
  }) async {
    if (isBusy) return null;
    final stage = File('${root.path}/custom.import');
    importingCustom = true;
    _cancelled = false;
    notifyListeners();
    try {
      final uri = await channel.invokeMethod<String>('pick');
      if (uri == null || _cancelled) return null;
      await root.create(recursive: true);
      if (_cancelled) return null;
      final id = await channel.invokeMethod<String>('copyAdapter', {
        'uri': uri,
        'destination': stage.path,
        'bytes': _maxCustomModelBytes,
      });
      if (_cancelled) return null;
      if (id == null || !_shaId.hasMatch(id)) {
        throw const AppProblem(Problem.verificationFailed);
      }
      final length = await stage.length();
      var family = familyOverride ?? ModelFamily.general;
      var label = displayName.trim();
      var hasVision = embeddedVision;
      var hasAudio = embeddedAudio;
      if (format == ModelFormat.gguf) {
        final info = await inspectGguf(stage);
        if (info.isAdapter || info.isProjector) {
          throw const AppProblem(Problem.invalidWeightFile);
        }
        family = familyOverride ?? ModelFamily.fromArchitecture(info.architecture);
        if (label.isEmpty) label = info.name ?? 'Custom GGUF (${id.substring(0, 8)})';
      } else {
        if (label.isEmpty) {
          label = 'Custom ${format.engine.label} (${id.substring(0, 8)})';
        }
      }
      final ext = switch (format) {
        ModelFormat.gguf => 'gguf',
        ModelFormat.liteRtLm => 'litertlm',
        ModelFormat.pte => 'pte',
        ModelFormat.onnx => 'onnx',
      };
      final modelId = 'custom_${id.substring(0, 12)}';
      final relPath = 'custom/$modelId.$ext';
      final dest = File('${root.path}/$relPath');
      await dest.parent.create(recursive: true);
      if (!_cancelled) await stage.rename(dest.path);
      final model = ChatModel(
        modelId,
        label,
        Artifact(relPath, id, length),
        family: family,
        format: format,
        embeddedVision: hasVision,
        embeddedAudio: hasAudio,
        supportsMtp: supportsMtp,
        isCustom: true,
        edition: 'Custom Sideload',
      );
      addCustomModel(model);
      return model;
    } on Object catch (error) {
      if (_cancelled) return null;
      if (error is AppProblem || error is PlatformException) rethrow;
      if (error is FormatException) {
        throw AppProblem(Problem.invalidWeightFile, error.message);
      }
      debugPrint(error.toString());
      throw const AppProblem(Problem.importFailed);
    } finally {
      try {
        if (await stage.exists()) await stage.delete();
      } finally {
        importingCustom = false;
        notifyListeners();
      }
    }
  }

  /// Imports a companion multimodal projector (`mmproj`) GGUF for a custom GGUF model.
  Future<ChatModel?> importCustomProjector(ChatModel model) async {
    if (isBusy || !model.isCustom || model.format != ModelFormat.gguf) {
      return null;
    }
    final stage = File('${root.path}/projector.import');
    importingCustom = true;
    _cancelled = false;
    notifyListeners();
    try {
      final uri = await channel.invokeMethod<String>('pick');
      if (uri == null || _cancelled) return null;
      await root.create(recursive: true);
      final id = await channel.invokeMethod<String>('copyAdapter', {
        'uri': uri,
        'destination': stage.path,
        'bytes': _maxDrafterBytes,
      });
      if (_cancelled) return null;
      if (id == null || !_shaId.hasMatch(id)) {
        throw const AppProblem(Problem.verificationFailed);
      }
      final info = await inspectGguf(stage);
      if (!info.isProjector) {
        throw const FormatException('Expected a multimodal projector (mmproj) GGUF file');
      }
      final length = await stage.length();
      final relPath = 'custom/${model.id}_mmproj.gguf';
      final dest = File('${root.path}/$relPath');
      await dest.parent.create(recursive: true);
      await stage.rename(dest.path);
      final updated = ChatModel(
        model.id,
        model.label,
        model.weights,
        family: model.family,
        format: model.format,
        projector: Artifact(relPath, id, length),
        tokenizer: model.tokenizer,
        embeddedVision: model.embeddedVision,
        embeddedAudio: model.embeddedAudio,
        hasAudioProjector: info.hasAudio,
        supportsMtp: model.supportsMtp,
        isCustom: true,
        isProprietary: model.isProprietary,
        edition: model.edition,
        proprietaryPolicy: model.proprietaryPolicy,
      );
      addCustomModel(updated);
      return updated;
    } on Object catch (error) {
      if (_cancelled) return null;
      if (error is AppProblem || error is PlatformException) rethrow;
      if (error is FormatException) {
        throw AppProblem(Problem.invalidWeightFile, error.message);
      }
      throw const AppProblem(Problem.importFailed);
    } finally {
      try {
        if (await stage.exists()) await stage.delete();
      } finally {
        importingCustom = false;
        notifyListeners();
      }
    }
  }

  /// Imports a special proprietary sideloaded `.pmllm` container using
  /// Android Keystore attestation + hardware-bound obfuscated vault storage.
  Future<ChatModel?> importProprietaryModel({
    String? passphrase,
    AttestationPolicy? policyOverride,
  }) async {
    if (isBusy) return null;
    importingCustom = true;
    _cancelled = false;
    notifyListeners();
    try {
      final uri = await channel.invokeMethod<String>('pick');
      if (uri == null || _cancelled) return null;
      final model = await vault.importProprietary(
        uri: uri,
        passphrase: passphrase,
        policyOverride: policyOverride,
      );
      addCustomModel(model);
      return model;
    } finally {
      importingCustom = false;
      notifyListeners();
    }
  }

  Directory _adapterDirectory(ChatModel model) =>
      Directory('${root.path}/adapters/${model.id}');

  String _adapterExtension(ChatModel model) =>
      model.format == ModelFormat.liteRtLm ? 'tflite' : 'gguf';

  File? adapterFile(ChatModel model, String id) {
    if (!model.supportsLora || !_shaId.hasMatch(id)) return null;
    final ext = _adapterExtension(model);
    final primary = File('${_adapterDirectory(model).path}/$id.$ext');
    if (primary.existsSync()) return primary;
    final fallback = File('${_adapterDirectory(model).path}/$id.gguf');
    return fallback.existsSync() ? fallback : null;
  }

  Future<String?> _adapterName(ChatModel model, File file) async {
    if (model.format == ModelFormat.liteRtLm) {
      final length = await file.length();
      if (length < 16) {
        throw const FormatException('Empty LiteRT LoRA adapter');
      }
      final input = await file.open();
      try {
        final header = await input.read(8);
        if (header.length < 8) {
          throw const FormatException('Truncated LiteRT LoRA header');
        }
        // Standard TFLite FlatBuffer has magic 'TFL3' at offset 4, or raw LoRA bin.
        final labelFile = File('${file.path}.label');
        if (await labelFile.exists()) {
          final text = (await labelFile.readAsString()).trim();
          if (text.isNotEmpty) return text;
        }
        return null;
      } finally {
        await input.close();
      }
    }
    final info = await inspectGguf(file);
    final allowedFamily =
        model.family == ModelFamily.general ||
        info.architecture == model.family.name ||
        ModelFamily.fromArchitecture(info.architecture) == model.family;
    if (!info.isAdapter || !allowedFamily) {
      throw const FormatException('Incompatible LoRA metadata');
    }
    return info.name;
  }

  Future<List<LoraAdapter>> adapters(ChatModel model) async {
    final directory = _adapterDirectory(model);
    if (!model.supportsLora || !await directory.exists()) return [];
    final adapters = <LoraAdapter>[];
    await for (final item in directory.list(followLinks: false)) {
      final name = item.uri.pathSegments.last;
      if (item is! File ||
          (!name.endsWith('.gguf') && !name.endsWith('.tflite'))) {
        continue;
      }
      final dot = name.lastIndexOf('.');
      final id = name.substring(0, dot);
      if (!_shaId.hasMatch(id)) continue;
      try {
        adapters.add((
          id: id,
          label: await _adapterName(model, item) ?? id.substring(0, 12),
        ));
      } on FormatException {
        // Damaged files can be removed or replaced through the same UI.
        adapters.add((id: id, label: id.substring(0, 12)));
      }
    }
    return adapters..sort((a, b) => a.label.compareTo(b.label));
  }

  Future<void> importAdapter(ChatModel model, {String? customLabel}) async {
    if (isBusy) return;
    if (!model.supportsLora) {
      throw const AppProblem(Problem.loraUnavailable);
    }
    final stage = File('${root.path}/adapter.import');
    importingAdapter = true;
    _cancelled = false;
    notifyListeners();
    try {
      final uri = await channel.invokeMethod<String>('pick');
      if (uri == null || _cancelled) return;
      await root.create(recursive: true);
      if (_cancelled) return;
      final id = await channel.invokeMethod<String>('copyAdapter', {
        'uri': uri,
        'destination': stage.path,
        'bytes': _maxAdapterBytes,
      });
      if (_cancelled) return;
      if (id == null || !_shaId.hasMatch(id)) {
        throw const AppProblem(Problem.verificationFailed);
      }
      await _adapterName(model, stage);
      final directory = await _adapterDirectory(model).create(recursive: true);
      final ext = _adapterExtension(model);
      final target = '${directory.path}/$id.$ext';
      if (!_cancelled) {
        await stage.rename(target);
        if (customLabel != null && customLabel.trim().isNotEmpty) {
          await File('$target.label').writeAsString(customLabel.trim());
        }
      }
    } on Object catch (error) {
      if (_cancelled) return;
      if (error is AppProblem || error is PlatformException) rethrow;
      if (error is FormatException) {
        throw const AppProblem(Problem.invalidLoraAdapter);
      }
      debugPrint(error.toString());
      throw const AppProblem(Problem.importFailed);
    } finally {
      try {
        if (await stage.exists()) await stage.delete();
      } finally {
        importingAdapter = false;
        notifyListeners();
      }
    }
  }

  Future<void> removeAdapter(ChatModel model, String id) async {
    if (isBusy) return;
    final target = adapterFile(model, id);
    if (target != null) {
      await target.delete();
      final label = File('${target.path}.label');
      if (await label.exists()) await label.delete();
    }
    notifyListeners();
  }

  // --- Draft / MTP Model Management for llama.cpp speculative decoding ---

  Directory _drafterDirectory(ChatModel model) =>
      Directory('${root.path}/drafters/${model.id}');

  File? drafterFile(ChatModel model, String id) {
    if (!model.supportsExternalDrafter || !_shaId.hasMatch(id)) return null;
    final target = File('${_drafterDirectory(model).path}/$id.gguf');
    return target.existsSync() ? target : null;
  }

  Future<List<DraftModel>> drafters(ChatModel model) async {
    final directory = _drafterDirectory(model);
    if (!model.supportsExternalDrafter || !await directory.exists()) return [];
    final items = <DraftModel>[];
    await for (final item in directory.list(followLinks: false)) {
      final name = item.uri.pathSegments.last;
      if (item is! File || !name.endsWith('.gguf')) continue;
      final id = name.substring(0, name.length - 5);
      if (!_shaId.hasMatch(id)) continue;
      final size = await item.length();
      try {
        final info = await inspectGguf(item);
        items.add((
          id: id,
          label: info.name ?? '${info.architecture} · ${id.substring(0, 10)}',
          bytes: size,
        ));
      } on FormatException {
        items.add((id: id, label: id.substring(0, 12), bytes: size));
      }
    }
    return items..sort((a, b) => a.label.compareTo(b.label));
  }

  Future<void> importDrafter(ChatModel model) async {
    if (isBusy) return;
    if (!model.supportsExternalDrafter) {
      throw const AppProblem(Problem.drafterUnavailable);
    }
    final stage = File('${root.path}/drafter.import');
    importingDrafter = true;
    _cancelled = false;
    notifyListeners();
    try {
      final uri = await channel.invokeMethod<String>('pick');
      if (uri == null || _cancelled) return;
      await root.create(recursive: true);
      if (_cancelled) return;
      final id = await channel.invokeMethod<String>('copyAdapter', {
        'uri': uri,
        'destination': stage.path,
        'bytes': _maxDrafterBytes,
      });
      if (_cancelled) return;
      if (id == null || !_shaId.hasMatch(id)) {
        throw const AppProblem(Problem.verificationFailed);
      }
      final info = await inspectGguf(stage);
      if (info.isAdapter || info.isProjector) {
        throw const FormatException('Expected draft/MTP GGUF model');
      }
      final directory = await _drafterDirectory(model).create(recursive: true);
      if (!_cancelled) await stage.rename('${directory.path}/$id.gguf');
    } on Object catch (error) {
      if (_cancelled) return;
      if (error is AppProblem || error is PlatformException) rethrow;
      if (error is FormatException) {
        throw const AppProblem(Problem.invalidDrafter);
      }
      debugPrint(error.toString());
      throw const AppProblem(Problem.importFailed);
    } finally {
      try {
        if (await stage.exists()) await stage.delete();
      } finally {
        importingDrafter = false;
        notifyListeners();
      }
    }
  }

  Future<void> removeDrafter(ChatModel model, String id) async {
    if (isBusy) return;
    await drafterFile(model, id)?.delete();
    notifyListeners();
  }

  Future<String?> _verify(File stage) async {
    final results = _verification = ReceivePort();
    Isolate? worker;
    try {
      progress = 1;
      notifyListeners();
      worker = await Isolate.spawn(_hashFile, (
        stage.path,
        results.sendPort,
      ), onError: results.sendPort);
      final result = await results.first;
      if (result is String) return result;
      if (_cancelled) return null;
      throw const AppProblem(Problem.verificationFailed);
    } finally {
      worker?.kill(priority: Isolate.immediate);
      results.close();
      _verification = null;
    }
  }

  Future<void> _download(Artifact a, Uri url, File stage, int offset) async {
    final client = _client = HttpClient()..autoUncompress = false;
    final req = await client.getUrl(url);
    if (offset > 0) req.headers.set('Range', 'bytes=$offset-');
    final response = await req.close();
    final resume =
        response.statusCode == 206 &&
        response.headers.value('content-range')?.startsWith('bytes $offset-') ==
            true;
    if (!resume && response.statusCode != 200) {
      throw HttpException('Download returned HTTP ${response.statusCode}');
    }
    final out = await stage.open(
      mode: resume ? FileMode.append : FileMode.write,
    );
    var count = resume ? offset : 0;
    var tick = count;
    try {
      await for (final chunk in response) {
        if (_cancelled) break;
        count += chunk.length;
        if (count > a.bytes) throw const AppProblem(Problem.verificationFailed);
        await out.writeFrom(chunk);
        if (count - tick >= 4 * 1024 * 1024) {
          tick = count;
          progress = count / a.bytes;
          notifyListeners();
        }
      }
      if (_cancelled) throw StateError('Download paused');
    } finally {
      await out.close();
    }
  }

  Future<void> remove(ChatModel model) async {
    if (model.isProprietary) {
      await vault.removeProprietary(model.id);
      removeCustomModelEntry(model.id);
      notifyListeners();
      return;
    }
    final p = model.projector;
    final shared =
        p != null &&
        allModels.any(
          (m) => m.id != model.id && m.projector == p && has(m.weights),
        );
    final tokenizer = model.tokenizer;
    final sharedTokenizer =
        tokenizer != null &&
        allModels.any(
          (entry) =>
              entry.id != model.id &&
              entry.tokenizer == tokenizer &&
              has(entry.weights),
        );
    for (final a in [
      model.weights,
      if (p != null && !shared) p,
      if (tokenizer != null && !sharedTokenizer) tokenizer,
    ]) {
      for (final suffix in ['', '.download', '.import']) {
        final item = File('${file(a).path}$suffix');
        if (await item.exists()) await item.delete();
      }
    }
    if (model.isCustom) {
      removeCustomModelEntry(model.id);
    }
    notifyListeners();
  }
}

Future<void> _hashFile((String, SendPort) request) async {
  final (path, reply) = request;
  final digest = await sha256.bind(File(path).openRead()).first;
  Isolate.exit(reply, digest.toString());
}
