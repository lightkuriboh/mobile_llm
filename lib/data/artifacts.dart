import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, debugPrint;
import 'package:flutter/services.dart';
// The pinned llama.cpp SDK has a bounded GGUF reader but does not export it.
// ignore: implementation_imports
import 'package:llamadart/src/core/image/image_model_classifier.dart';

import '../application/app_problem.dart';
import 'catalog.dart';

typedef LoraAdapter = ({String id, String label});

class ArtifactStore extends ChangeNotifier {
  ArtifactStore(this.root) {
    channel.setMethodCallHandler((call) async {
      if (call.method == 'progress' && current != null) {
        progress = (call.arguments as int) / current!.bytes;
        notifyListeners();
      }
    });
  }
  final Directory root;
  static const channel = MethodChannel('pocket/files');
  Artifact? current;
  bool importingAdapter = false;
  bool get isBusy => current != null || importingAdapter;
  static final _adapterId = RegExp(r'^[0-9a-f]{64}$');
  static const _maxAdapterBytes = 512 * 1024 * 1024;
  double progress = 0;
  HttpClient? _client;
  ReceivePort? _verification;
  bool get verifying => _verification != null;
  bool _cancelled = false;
  File file(Artifact a) => File('${root.path}/${a.name}');
  bool has(Artifact a) => file(a).existsSync();
  bool ready(ChatModel model) =>
      has(model.weights) && (model.tokenizer == null || has(model.tokenizer!));

  bool vision(ChatModel model) =>
      model.embeddedVision ||
      switch (model.projector) {
        final projector? => has(projector),
        null => false,
      };
  File _partial(Artifact a) => File('${file(a).path}.download');
  int partialBytes(Artifact a) => _partial(a).statSync().size;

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
    final stage = download ? _partial(a) : File('${file(a).path}.import');
    try {
      await root.create(recursive: true);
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
      if (!_cancelled) await stage.rename(file(a).path);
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

  Directory _adapterDirectory(ChatModel model) =>
      Directory('${root.path}/adapters/${model.id}');

  File? adapterFile(ChatModel model, String id) {
    if (!model.supportsLora || !_adapterId.hasMatch(id)) return null;
    final file = File('${_adapterDirectory(model).path}/$id.gguf');
    return file.existsSync() ? file : null;
  }

  Future<String?> _adapterName(ChatModel model, File file) async {
    final input = await file.open();
    try {
      final header = await input.read(16);
      if (header.length != 16) {
        throw const FormatException('Truncated GGUF header');
      }
      final fields = ByteData.sublistView(header);
      if (fields.getUint32(4, Endian.little) != 3 ||
          fields.getUint64(8, Endian.little) <= 0) {
        throw const FormatException('Expected GGUF v3 with adapter tensors');
      }
      final metadata = await readGgufMetadata((offset, length) async {
        await input.setPosition(offset);
        return input.read(length);
      }, maxBytes: 1024 * 1024);
      if (metadata['general.type'] != 'adapter' ||
          metadata['adapter.type'] != 'lora' ||
          metadata['general.architecture'] != model.family.name) {
        throw const FormatException('Incompatible LoRA metadata');
      }
      final name = metadata['general.name'];
      return name is String && name.trim().isNotEmpty ? name.trim() : null;
    } finally {
      await input.close();
    }
  }

  Future<List<LoraAdapter>> adapters(ChatModel model) async {
    final directory = _adapterDirectory(model);
    if (!model.supportsLora || !await directory.exists()) return [];
    final adapters = <LoraAdapter>[];
    await for (final item in directory.list(followLinks: false)) {
      final name = item.uri.pathSegments.last;
      if (item is! File || !name.endsWith('.gguf')) continue;
      final id = name.substring(0, name.length - 5);
      if (!_adapterId.hasMatch(id)) continue;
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

  Future<void> importAdapter(ChatModel model) async {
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
      if (id == null || !_adapterId.hasMatch(id)) {
        throw const AppProblem(Problem.verificationFailed);
      }
      await _adapterName(model, stage);
      final directory = await _adapterDirectory(model).create(recursive: true);
      if (!_cancelled) await stage.rename('${directory.path}/$id.gguf');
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
    await adapterFile(model, id)?.delete();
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
    final p = model.projector;
    final shared =
        p != null &&
        catalog.any(
          (m) => m.id != model.id && m.projector == p && has(m.weights),
        );
    final tokenizer = model.tokenizer;
    final sharedTokenizer =
        tokenizer != null &&
        catalog.any(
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
    notifyListeners();
  }
}

Future<void> _hashFile((String, SendPort) request) async {
  final (path, reply) = request;
  final digest = await sha256.bind(File(path).openRead()).first;
  Isolate.exit(reply, digest.toString());
}
