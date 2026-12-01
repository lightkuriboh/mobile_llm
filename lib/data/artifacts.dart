import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';
// The pinned llama.cpp SDK has a bounded GGUF reader but does not export it.
// ignore: implementation_imports
import 'package:llamadart/src/core/image/image_model_classifier.dart';

import '../application/app_problem.dart';
import '../security/proprietary_vault.dart';
import 'catalog.dart';

typedef LoraAdapter = ({String id, String label});
typedef DraftModel = ({String id, String label, int bytes});
typedef OnnxRemoteFile = ({String name, String url});
typedef OnnxRepoResolver = Future<List<OnnxRemoteFile>> Function(String repo);

enum DownloadState { queued, resolving, downloading, verifying }

class DownloadTask {
  DownloadTask({
    required this.id,
    required this.label,
    this.artifact,
    this.onnxModel,
    this.state = DownloadState.queued,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    Completer<void>? completer,
  }) : completer = completer ?? Completer<void>();

  final String id;
  final String label;
  final Artifact? artifact;
  final ChatModel? onnxModel;
  DownloadState state;
  int downloadedBytes;
  int totalBytes;
  List<OnnxRemoteFile>? resolvedOnnxFiles;
  final Completer<void> completer;

  double get progress =>
      totalBytes > 0 ? (downloadedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
}

Future<List<OnnxRemoteFile>> _defaultResolveOnnxRepo(String repo) async {
  final resolved = await const OnnxHuggingFaceResolver().resolve(repo);
  final files = resolved.files;
  if (files == null || files.isEmpty) {
    throw StateError('No ONNX files resolved for $repo');
  }
  return [
    for (final f in files) (name: f.name, url: f.url),
  ];
}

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
  ArtifactStore(
    this.root, {
    ProprietaryVaultService? vault,
    OnnxRepoResolver? onnxResolver,
  }) : vault = vault ?? const ProprietaryVaultService(),
       _onnxResolver = onnxResolver ?? _defaultResolveOnnxRepo {
    channel.setMethodCallHandler((call) async {
      if (call.method == 'progress' && _importingArtifact != null) {
        final denom = _importingArtifact!.bytes > 0
            ? _importingArtifact!.bytes
            : 1;
        _importProgress = ((call.arguments as int) / denom).clamp(0.0, 1.0);
        _lastProgress = _importProgress;
        notifyListeners();
      } else if (call.method == 'downloadEvent' && call.arguments is Map) {
        handleNativeDownloadEvent(
          Map<String, Object?>.from(call.arguments as Map),
        );
      }
    });
  }

  final Directory root;
  final ProprietaryVaultService vault;
  final OnnxRepoResolver _onnxResolver;
  static const channel = MethodChannel('pocket/files');

  Artifact? _importingArtifact;
  double _importProgress = 0;
  double _lastProgress = 0;
  final List<DownloadTask> _queue = [];
  final Set<String> _nativeJobs = {};
  bool _pumpingDartQueue = false;
  String? _activeDartTaskId;

  List<DownloadTask> get downloadQueue => List.unmodifiable(_queue);
  DownloadTask? get activeDownload => _queue.isEmpty ? null : _queue.first;
  bool get isDownloading => _queue.isNotEmpty;

  bool importingAdapter = false;
  bool importingDrafter = false;
  bool importingCustom = false;
  bool get isImporting =>
      _importingArtifact != null ||
      importingAdapter ||
      importingDrafter ||
      importingCustom;

  Artifact? get current =>
      _importingArtifact ??
      activeDownload?.artifact ??
      activeDownload?.onnxModel?.weights;

  bool get isBusy => isImporting || isDownloading;

  static final _shaId = RegExp(r'^[0-9a-f]{64}$');
  static const _maxAdapterBytes = 512 * 1024 * 1024;
  static const _maxDrafterBytes = 2 * 1024 * 1024 * 1024;
  static const _maxCustomModelBytes = 24 * 1024 * 1024 * 1024;

  double get progress => _importingArtifact != null
      ? _importProgress
      : (activeDownload?.progress ?? _lastProgress);

  HttpClient? _client;
  ReceivePort? _verification;
  bool get verifying =>
      _verification != null || activeDownload?.state == DownloadState.verifying;
  bool _cancelled = false;
  bool _dartDownloadCancelled = false;

  int queuePosition(String id) => _queue.indexWhere((t) => t.id == id);
  bool isQueuedOrActive(Artifact a) => queuePosition(a.name) >= 0;
  bool isModelDownloading(ChatModel m) =>
      isQueuedOrActive(m.weights) ||
      (m.projector != null && isQueuedOrActive(m.projector!)) ||
      (m.tokenizer != null && isQueuedOrActive(m.tokenizer!));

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

  bool _isOnnxArtifact(Artifact a) => a.name.endsWith('/genai_config.json');

  int partialBytes(Artifact a) {
    if (_isOnnxArtifact(a)) {
      if (has(a)) return 0;
      final dir = file(a).parent;
      if (!dir.existsSync()) return 0;
      var total = 0;
      for (final entry in dir.listSync(followLinks: false)) {
        if (entry is File) total += entry.lengthSync();
      }
      return total;
    }
    final stage = _partial(a);
    return stage.existsSync() ? stage.lengthSync() : 0;
  }

  void discardPartial(Artifact a) {
    if (isImporting || isQueuedOrActive(a)) return;
    if (_isOnnxArtifact(a)) {
      if (!has(a)) {
        final dir = file(a).parent;
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    } else {
      final stage = _partial(a);
      if (stage.existsSync()) stage.deleteSync();
    }
    notifyListeners();
  }

  Future<void> cancel() async {
    if (isImporting) {
      _cancelled = true;
      await channel.invokeMethod<void>('cancel');
    }
    final active = activeDownload;
    if (active != null) {
      await cancelDownload(active.id);
    }
  }

  Future<void> cancelDownload(String id) async {
    final idx = queuePosition(id);
    if (idx < 0) return;
    final task = _queue[idx];
    if (_nativeJobs.contains(id)) {
      try {
        await channel.invokeMethod<void>('cancelDownload', {'id': id});
      } on MissingPluginException {
        // Ignore on platforms without the native download service.
      }
      if (idx > 0) {
        _queue.removeAt(idx);
        _nativeJobs.remove(id);
        if (!task.completer.isCompleted) task.completer.complete();
        notifyListeners();
      }
      return;
    }
    if (_activeDartTaskId == id) {
      _dartDownloadCancelled = true;
      _client?.close(force: true);
      _verification?.sendPort.send(null);
      return;
    }
    _queue.removeAt(idx);
    if (!task.completer.isCompleted) task.completer.complete();
    notifyListeners();
  }

  Future<void> cancelAllDownloads() async {
    final ids = [for (final t in _queue) t.id];
    if (_nativeJobs.isNotEmpty) {
      try {
        await channel.invokeMethod<void>('cancelAllDownloads');
      } on MissingPluginException {
        // Ignore when native service isn't available.
      }
    }
    for (final id in ids.reversed) {
      await cancelDownload(id);
    }
  }

  /// Syncs any active or queued downloads still running in Android's
  /// `ModelDownloadService` after an Activity recreate.
  Future<void> syncNativeDownloads() async {
    try {
      final raw = await channel.invokeMethod<Map<Object?, Object?>>(
        'downloadStatus',
      );
      if (raw == null) return;
      final active = raw['active'];
      if (active is Map) {
        final id = active['id'] as String?;
        if (id != null && queuePosition(id) < 0) {
          final task = DownloadTask(
            id: id,
            label: (active['label'] as String?) ?? id,
            state: active['state'] == 'verifying'
                ? DownloadState.verifying
                : DownloadState.downloading,
            downloadedBytes: (active['downloadedBytes'] as num?)?.toInt() ?? 0,
            totalBytes: (active['totalBytes'] as num?)?.toInt() ?? 0,
          );
          _queue.insert(0, task);
          _nativeJobs.add(id);
        }
      }
      final queued = raw['queued'];
      if (queued is List) {
        for (final entry in queued) {
          if (entry is! Map) continue;
          final id = entry['id'] as String?;
          if (id != null && queuePosition(id) < 0) {
            _queue.add(
              DownloadTask(
                id: id,
                label: (entry['label'] as String?) ?? id,
                state: DownloadState.queued,
                totalBytes: (entry['totalBytes'] as num?)?.toInt() ?? 0,
              ),
            );
            _nativeJobs.add(id);
          }
        }
      }
      if (_queue.isNotEmpty) notifyListeners();
    } on MissingPluginException {
      // Host / non-Android platform.
    } on PlatformException {
      // Non-fatal startup sync failure.
    }
  }

  /// Applies progress, completion, cancellation, or error events emitted by
  /// Android's foreground `ModelDownloadService`.
  void handleNativeDownloadEvent(Map<String, Object?> event) {
    final type = event['type'] as String?;
    final id = event['id'] as String?;
    if (type == null || id == null) return;
    final idx = queuePosition(id);
    if (idx < 0) return;
    final task = _queue[idx];
    final downloaded = (event['downloadedBytes'] as num?)?.toInt();
    final total = (event['totalBytes'] as num?)?.toInt();
    if (downloaded != null) task.downloadedBytes = downloaded;
    if (total != null && total > 0) task.totalBytes = total;

    switch (type) {
      case 'queued':
        task.state = DownloadState.queued;
      case 'progress':
        task.state = DownloadState.downloading;
      case 'verifying':
        task.state = DownloadState.verifying;
      case 'complete':
        _queue.removeAt(idx);
        _nativeJobs.remove(id);
        if (!task.completer.isCompleted) task.completer.complete();
      case 'cancelled':
        _queue.removeAt(idx);
        _nativeJobs.remove(id);
        if (!task.completer.isCompleted) task.completer.complete();
      case 'error':
        _queue.removeAt(idx);
        _nativeJobs.remove(id);
        final code = event['code'] as String?;
        final message = event['message'] as String?;
        final problem = switch (code) {
          'notEnoughSpace' => const AppProblem(Problem.notEnoughSpace),
          'verificationFailed' => const AppProblem(Problem.verificationFailed),
          _ => AppProblem(Problem.downloadFailed, message),
        };
        if (!task.completer.isCompleted) {
          task.completer.completeError(problem);
        }
    }
    notifyListeners();
  }

  Future<bool> _tryStartNativeJob(Map<String, Object?> payload) async {
    try {
      final started = await channel.invokeMethod<bool>(
        'enqueueDownload',
        payload,
      );
      return started == true;
    } on MissingPluginException {
      return false;
    }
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

  /// Adds an artifact to the background download queue (or awaits it if already
  /// queued) without blocking other models from being enqueued or used.
  Future<void> enqueueDownload(Artifact a, {String? label}) async {
    if (has(a)) return;
    final url = a.url;
    if (url == null) {
      throw const AppProblem(Problem.downloadFailed);
    }
    final existingIdx = queuePosition(a.name);
    if (existingIdx >= 0) {
      return _queue[existingIdx].completer.future;
    }
    final task = DownloadTask(
      id: a.name,
      label: label ?? a.name,
      artifact: a,
      state: DownloadState.queued,
      downloadedBytes: partialBytes(a),
      totalBytes: a.bytes,
    );
    _queue.add(task);
    notifyListeners();

    final nativeStarted = await _tryStartNativeJob({
      'id': task.id,
      'label': task.label,
      'totalBytes': a.bytes,
      'rootDir': root.path,
      'files': [
        {
          'url': url,
          'stagePath': _partial(a).path,
          'targetPath': file(a).path,
          'expectedBytes': a.bytes,
          'expectedSha': a.sha,
        },
      ],
    });
    if (nativeStarted) {
      _nativeJobs.add(task.id);
      return task.completer.future;
    }
    unawaited(_pumpDartQueue());
    return task.completer.future;
  }

  /// Resolves an ONNX Runtime GenAI model directory from Hugging Face and
  /// enqueues all files into the background download queue, writing
  /// `genai_config.json` last so partial installs are never treated as ready.
  Future<void> enqueueOnnxDownload(ChatModel model) async {
    final repo = model.huggingFaceRepo;
    if (repo == null || has(model.weights)) return;
    final id = model.weights.name;
    final existingIdx = queuePosition(id);
    if (existingIdx >= 0) {
      return _queue[existingIdx].completer.future;
    }
    final task = DownloadTask(
      id: id,
      label: model.label,
      onnxModel: model,
      state: DownloadState.resolving,
      downloadedBytes: partialBytes(model.weights),
      totalBytes: model.weights.bytes,
    );
    _queue.add(task);
    notifyListeners();

    final List<OnnxRemoteFile> remoteFiles;
    try {
      remoteFiles = await _onnxResolver(repo);
    } on Object catch (error) {
      final idx = queuePosition(id);
      if (idx >= 0) _queue.removeAt(idx);
      notifyListeners();
      if (task.completer.isCompleted) return;
      debugPrint('ONNX repo resolution failed for $repo: $error');
      final problem = AppProblem(Problem.downloadFailed, error.toString());
      task.completer.completeError(problem);
      return task.completer.future;
    }

    if (queuePosition(id) < 0 || task.completer.isCompleted) {
      return;
    }
    final ordered = [
      ...remoteFiles.where((f) => f.name != 'genai_config.json'),
      ...remoteFiles.where((f) => f.name == 'genai_config.json'),
    ];
    task.resolvedOnnxFiles = ordered;
    task.state = DownloadState.queued;
    notifyListeners();

    final targetDir = file(model.weights).parent;
    final nativeStarted = await _tryStartNativeJob({
      'id': task.id,
      'label': task.label,
      'totalBytes': model.weights.bytes,
      'rootDir': root.path,
      'files': [
        for (final entry in ordered)
          {
            'url': entry.url,
            'stagePath': '${targetDir.path}/${entry.name}.download',
            'targetPath': '${targetDir.path}/${entry.name}',
            'expectedBytes': 0,
            'expectedSha': '',
          },
      ],
    });
    if (nativeStarted) {
      _nativeJobs.add(task.id);
      return task.completer.future;
    }
    unawaited(_pumpDartQueue());
    return task.completer.future;
  }

  Future<void> install(Artifact a, {required bool download}) async {
    if (download) {
      return enqueueDownload(a);
    }
    if (isImporting || has(a)) return;
    _importingArtifact = a;
    _importProgress = 0;
    _lastProgress = 0;
    _cancelled = false;
    notifyListeners();
    final target = file(a);
    final stage = File('${target.path}.import');
    try {
      await target.parent.create(recursive: true);
      final space = await channel.invokeMethod<int>('space');
      if (_cancelled) return;
      if (space != null && space < a.bytes + 64 * 1024 * 1024) {
        throw const AppProblem(Problem.notEnoughSpace);
      }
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
      if (!_cancelled) await stage.rename(target.path);
    } on Object catch (error) {
      if (_cancelled) return;
      if (error is AppProblem || error is PlatformException) rethrow;
      debugPrint(error.toString());
      throw const AppProblem(Problem.importFailed);
    } finally {
      if (await stage.exists()) await stage.delete();
      _importingArtifact = null;
      notifyListeners();
    }
  }

  /// Downloads an ONNX Runtime GenAI model directory from Hugging Face using
  /// the background download queue.
  Future<void> installOnnxFromHuggingFace(ChatModel model) =>
      enqueueOnnxDownload(model);

  Future<void> _pumpDartQueue() async {
    if (_pumpingDartQueue) return;
    _pumpingDartQueue = true;
    try {
      while (true) {
        final next = _queue.where(
          (t) =>
              !_nativeJobs.contains(t.id) &&
              t.state != DownloadState.resolving,
        ).firstOrNull;
        if (next == null) break;
        _activeDartTaskId = next.id;
        _dartDownloadCancelled = false;
        next.state = DownloadState.downloading;
        notifyListeners();
        try {
          if (next.artifact != null) {
            await _runDartArtifactDownload(next, next.artifact!);
          } else if (next.onnxModel != null) {
            await _runDartOnnxDownload(
              next,
              next.onnxModel!,
              next.resolvedOnnxFiles ?? const [],
            );
          }
          _queue.remove(next);
          if (!next.completer.isCompleted) next.completer.complete();
        } on Object catch (error) {
          _queue.remove(next);
          if (_dartDownloadCancelled) {
            if (!next.completer.isCompleted) next.completer.complete();
          } else {
            final wrapped = error is AppProblem || error is PlatformException
                ? error
                : AppProblem(Problem.downloadFailed, error.toString());
            if (wrapped is! AppProblem && wrapped is! PlatformException) {
              debugPrint(error.toString());
            }
            if (!next.completer.isCompleted) {
              next.completer.completeError(wrapped);
            }
          }
        } finally {
          _client?.close(force: true);
          _client = null;
          _activeDartTaskId = null;
          notifyListeners();
        }
      }
    } finally {
      _pumpingDartQueue = false;
    }
  }

  Future<void> _runDartArtifactDownload(DownloadTask task, Artifact a) async {
    final url = a.url;
    if (url == null) throw const AppProblem(Problem.downloadFailed);
    final target = file(a);
    final stage = _partial(a);
    await target.parent.create(recursive: true);
    var offset = await stage.exists() ? await stage.length() : 0;
    if (offset > a.bytes) {
      await stage.delete();
      offset = 0;
    }
    task.downloadedBytes = offset;
    final space = await channel.invokeMethod<int>('space');
    if (_dartDownloadCancelled) return;
    if (offset != a.bytes &&
        space != null &&
        space < a.bytes - offset + 64 * 1024 * 1024) {
      throw const AppProblem(Problem.notEnoughSpace);
    }
    if (offset != a.bytes) {
      await _download(
        task,
        Uri.parse(url),
        stage,
        offset,
        expectedBytes: a.bytes,
        baseOffset: 0,
      );
    }
    if (_dartDownloadCancelled) return;
    final length = await stage.length();
    if (_dartDownloadCancelled) return;
    if (length < a.bytes) {
      throw const AppProblem(Problem.downloadFailed);
    }
    task.state = DownloadState.verifying;
    task.downloadedBytes = a.bytes;
    notifyListeners();
    final digest = await _verify(stage);
    if (_dartDownloadCancelled) return;
    if (digest != a.sha) {
      await stage.delete();
      throw const AppProblem(Problem.verificationFailed);
    }
    if (!_dartDownloadCancelled) await stage.rename(target.path);
  }

  Future<void> _runDartOnnxDownload(
    DownloadTask task,
    ChatModel model,
    List<OnnxRemoteFile> entries,
  ) async {
    if (entries.isEmpty) {
      throw const AppProblem(Problem.downloadFailed);
    }
    final dir = file(model.weights).parent;
    await dir.create(recursive: true);
    final space = await channel.invokeMethod<int>('space');
    if (_dartDownloadCancelled) return;
    final alreadyDone = partialBytes(model.weights);
    if (space != null &&
        model.weights.bytes > alreadyDone &&
        space < model.weights.bytes - alreadyDone + 64 * 1024 * 1024) {
      throw const AppProblem(Problem.notEnoughSpace);
    }

    var completedBytes = 0;
    for (final entry in entries) {
      final target = File('${dir.path}/${entry.name}');
      if (await target.exists()) {
        completedBytes += await target.length();
      }
    }
    task.downloadedBytes = completedBytes;
    notifyListeners();

    for (final entry in entries) {
      if (_dartDownloadCancelled) return;
      final target = File('${dir.path}/${entry.name}');
      if (await target.exists()) continue;
      final stage = File('${dir.path}/${entry.name}.download');
      final offset = await stage.exists() ? await stage.length() : 0;
      await _download(
        task,
        Uri.parse(entry.url),
        stage,
        offset,
        expectedBytes: 0,
        baseOffset: completedBytes,
      );
      if (_dartDownloadCancelled) return;
      await stage.rename(target.path);
      completedBytes += await target.length();
      task.downloadedBytes = completedBytes;
      if (task.totalBytes < completedBytes) task.totalBytes = completedBytes;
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
    if (isImporting) return null;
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
    if (isImporting || !model.isCustom || model.format != ModelFormat.gguf) {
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
    if (isImporting) return null;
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
    if (isImporting) return;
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
    if (isImporting) return;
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
    if (isImporting) return;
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
    if (isImporting) return;
    await drafterFile(model, id)?.delete();
    notifyListeners();
  }

  Future<String?> _verify(File stage) async {
    final results = _verification = ReceivePort();
    Isolate? worker;
    try {
      notifyListeners();
      worker = await Isolate.spawn(_hashFile, (
        stage.path,
        results.sendPort,
      ), onError: results.sendPort);
      final result = await results.first;
      if (result is String) return result;
      if (_dartDownloadCancelled) return null;
      throw const AppProblem(Problem.verificationFailed);
    } finally {
      worker?.kill(priority: Isolate.immediate);
      results.close();
      _verification = null;
    }
  }

  Future<void> _download(
    DownloadTask task,
    Uri url,
    File stage,
    int offset, {
    required int expectedBytes,
    required int baseOffset,
  }) async {
    final client = _client = HttpClient()..autoUncompress = false;
    final req = await client.getUrl(url);
    if (offset > 0) req.headers.set('Range', 'bytes=$offset-');
    final response = await req.close();
    final resume =
        offset > 0 &&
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
        if (_dartDownloadCancelled) break;
        count += chunk.length;
        if (expectedBytes > 0 && count > expectedBytes) {
          throw const AppProblem(Problem.verificationFailed);
        }
        await out.writeFrom(chunk);
        if (count - tick >= 256 * 1024) {
          tick = count;
          task.downloadedBytes = baseOffset + count;
          if (task.totalBytes < task.downloadedBytes) {
            task.totalBytes = task.downloadedBytes;
          }
          notifyListeners();
        }
      }
      if (_dartDownloadCancelled) throw StateError('Download paused');
      task.downloadedBytes = baseOffset + count;
      notifyListeners();
    } finally {
      await out.close();
    }
  }

  Future<void> remove(ChatModel model) async {
    if (isModelDownloading(model)) return;
    if (model.isProprietary) {
      await vault.removeProprietary(model.id);
      removeCustomModelEntry(model.id);
      notifyListeners();
      return;
    }
    if (model.format == ModelFormat.onnx) {
      final dir = file(model.weights).parent;
      if (await dir.exists()) await dir.delete(recursive: true);
      if (model.isCustom) removeCustomModelEntry(model.id);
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
