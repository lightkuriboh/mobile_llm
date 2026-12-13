import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';

import '../application/app_log.dart';
import '../application/app_problem.dart';

enum SpeechInputMode {
  /// Sends 16 kHz mono WAV audio directly to an audio-capable multimodal LLM.
  directAudio,

  /// Transcribes speech on-device (LiteRT Moonshine/Whisper or Android offline
  /// SpeechRecognizer) into editable text.
  dictation,
}

enum SpeechBackendKind {
  systemOffline('System offline'),
  neuralLiteRt('LiteRT neural');

  const SpeechBackendKind(this.label);
  final String label;
}

/// Extracts complete speakable sentences from streaming LLM deltas while
/// stripping Markdown noise and `<think>...</think>` reasoning blocks.
class SentenceSpeechBuffer {
  final StringBuffer _pending = StringBuffer();
  var _inThinking = false;
  var _scanOffset = 0;

  static final _markdownNoise = RegExp(r'[*_`#>\[\]]+');
  static final _whitespace = RegExp(r'\s+');
  static final _thinkBlock = RegExp(r'<think>[\s\S]*?</think>', caseSensitive: false);
  static final _sentenceEnd = RegExp(r'([.!?。！？]+[\s\n]+|\n{2,})');

  List<String> push(String delta) {
    if (delta.isEmpty) return const [];
    var text = delta;
    while (text.isNotEmpty) {
      if (_inThinking) {
        final closeIdx = text.indexOf('</think>');
        if (closeIdx < 0) return const [];
        _inThinking = false;
        text = text.substring(closeIdx + '</think>'.length);
        continue;
      }
      final openIdx = text.indexOf('<think>');
      if (openIdx < 0) {
        _pending.write(text);
        break;
      }
      if (openIdx > 0) {
        _pending.write(text.substring(0, openIdx));
      }
      _inThinking = true;
      text = text.substring(openIdx + '<think>'.length);
    }

    final raw = _pending.toString();
    if (raw.isEmpty) return const [];
    final ready = <String>[];
    var consumed = 0;
    final start = (_scanOffset - 4).clamp(0, raw.length);
    for (final match in _sentenceEnd.allMatches(raw, start)) {
      if (match.end <= consumed) continue;
      final candidate = _clean(raw.substring(consumed, match.end));
      if (candidate.length >= 10) {
        ready.add(candidate);
        consumed = match.end;
      }
    }
    if (consumed > 0) {
      final remainder = raw.substring(consumed);
      _pending
        ..clear()
        ..write(remainder);
      _scanOffset = 0;
    } else {
      _scanOffset = raw.length;
    }
    return ready;
  }

  String? flush() {
    final text = _clean(_pending.toString());
    _pending.clear();
    _inThinking = false;
    _scanOffset = 0;
    return text.isEmpty ? null : text;
  }

  void clear() {
    _pending.clear();
    _inThinking = false;
    _scanOffset = 0;
  }

  static String _clean(String raw) => raw
      .replaceAll(_thinkBlock, '')
      .replaceAll('<think>', '')
      .replaceAll('</think>', '')
      .replaceAll(_markdownNoise, '')
      .replaceAll(_whitespace, ' ')
      .trim();
}

/// Extracts raw PCM payload from a RIFF WAV byte buffer by locating the `data`
/// chunk rather than blindly slicing at byte offset 44.
Uint8List _extractWavPcm(Uint8List bytes) {
  if (bytes.length < 12) return Uint8List(0);
  final isRiff =
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x41 &&
      bytes[10] == 0x56 &&
      bytes[11] == 0x45;
  if (!isRiff) {
    return bytes.length > 44 ? Uint8List.sublistView(bytes, 44) : Uint8List(0);
  }
  final view = ByteData.sublistView(bytes);
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final isData =
        bytes[offset] == 0x64 &&
        bytes[offset + 1] == 0x61 &&
        bytes[offset + 2] == 0x74 &&
        bytes[offset + 3] == 0x61;
    final chunkSize = view.getUint32(offset + 4, Endian.little);
    final dataStart = offset + 8;
    if (isData) {
      final dataEnd = (dataStart + chunkSize).clamp(dataStart, bytes.length);
      return Uint8List.sublistView(bytes, dataStart, dataEnd);
    }
    final step = 8 + chunkSize + (chunkSize.isOdd ? 1 : 0);
    if (step <= 8) break;
    offset += step;
  }
  return bytes.length > 44 ? Uint8List.sublistView(bytes, 44) : Uint8List(0);
}

/// Coordinates offline microphone recording (16 kHz mono PCM WAV), audio clip
/// playback, offline STT dictation, and streaming offline TTS spoken replies.
class SpeechService extends ChangeNotifier {
  SpeechService({
    MethodChannel? channel,
    this.mediaDirectory,
    edge.SpeechRecognizer? neuralStt,
    edge.SpeechSynthesizer? neuralTts,
  }) : _channel = channel ?? defaultChannel {
    _neuralStt = neuralStt;
    _neuralTts = neuralTts;
    _channel.setMethodCallHandler(_onPlatformCall);
  }

  static const defaultChannel = MethodChannel('pocket/speech');
  final MethodChannel _channel;
  final Directory? mediaDirectory;

  bool recording = false;
  bool dictating = false;
  bool speaking = false;
  bool playingClip = false;
  bool autoSpeak = false;
  bool handsFreeVoice = false;
  bool installingSpeechModel = false;
  double speechInstallProgress = 0;
  double level = 0;
  double speechRate = 1.0;
  String partialTranscript = '';
  String? activeClipPath;
  int? lastSttErrorCode;
  SpeechBackendKind sttBackend = SpeechBackendKind.systemOffline;
  SpeechBackendKind ttsBackend = SpeechBackendKind.systemOffline;
  bool neuralSttInstalled = false;
  bool neuralTtsInstalled = false;

  edge.SpeechRecognizer? _neuralStt;
  edge.SpeechSynthesizer? _neuralTts;
  final SentenceSpeechBuffer _streamBuffer = SentenceSpeechBuffer();
  void Function(String text, bool isFinal)? _onDictationUpdate;

  bool _disposed = false;
  int _speakEpoch = 0;
  bool _drainingNeuralTts = false;
  final Queue<({String text, String localeTag, int epoch, Completer<void> done})>
  _neuralTtsQueue = Queue();

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  void clearDictationCallback() {
    _onDictationUpdate = null;
  }

  Future<void> _onPlatformCall(MethodCall call) async {
    if (_disposed) return;
    switch (call.method) {
      case 'amplitude':
        level = ((call.arguments as num?)?.toDouble() ?? 0).clamp(0.0, 1.0);
        _safeNotify();
      case 'ttsState':
        speaking = call.arguments == 'speaking';
        _safeNotify();
      case 'playbackState':
        playingClip = call.arguments == 'playing';
        if (!playingClip) activeClipPath = null;
        _safeNotify();
      case 'sttPartial':
        final text = (call.arguments as String?) ?? '';
        partialTranscript = text;
        _onDictationUpdate?.call(text, false);
        _safeNotify();
      case 'sttFinal':
        final text = (call.arguments as String?) ?? '';
        dictating = false;
        partialTranscript = text;
        _onDictationUpdate?.call(text, true);
        _safeNotify();
      case 'sttError':
        lastSttErrorCode = (call.arguments as num?)?.toInt();
        appLog('speech', 'Native STT error code=$lastSttErrorCode');
        dictating = false;
        _safeNotify();
    }
  }

  Future<Map<String, Object?>> status() async {
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>('status');
      return {
        'ttsAvailable': raw?['ttsAvailable'] == true,
        'sttAvailable': raw?['sttAvailable'] == true,
        'micGranted': raw?['micGranted'] == true,
        'neuralSttInstalled': neuralSttInstalled,
        'neuralTtsInstalled': neuralTtsInstalled,
      };
    } on PlatformException catch (error) {
      appLog('speech', 'status failed', error: error);
      return {
        'ttsAvailable': false,
        'sttAvailable': false,
        'micGranted': false,
        'neuralSttInstalled': neuralSttInstalled,
        'neuralTtsInstalled': neuralTtsInstalled,
      };
    } on MissingPluginException {
      return {
        'ttsAvailable': false,
        'sttAvailable': false,
        'micGranted': false,
        'neuralSttInstalled': neuralSttInstalled,
        'neuralTtsInstalled': neuralTtsInstalled,
      };
    }
  }

  void setAutoSpeak(bool enabled) {
    autoSpeak = enabled;
    if (!enabled) {
      handsFreeVoice = false;
      unawaited(stopSpeaking());
    }
    _safeNotify();
  }

  void setHandsFreeVoice(bool enabled) {
    handsFreeVoice = enabled;
    if (enabled) autoSpeak = true;
    _safeNotify();
  }

  void setSpeechRate(double rate) {
    speechRate = rate.clamp(0.5, 2.0);
    _safeNotify();
  }

  /// Stops any ongoing playback or TTS (barge-in before recording/sending).
  Future<void> bargeIn() async {
    _streamBuffer.clear();
    await stopSpeaking();
    await stopPlayback();
  }

  /// Starts recording 16 kHz mono 16-bit PCM WAV into private media storage.
  Future<String> startRecording({int maxSeconds = 30}) async {
    await bargeIn();
    final dir = mediaDirectory ?? Directory.systemTemp;
    await dir.create(recursive: true);
    final path =
        '${dir.path}/voice_${DateTime.now().microsecondsSinceEpoch}.wav';
    try {
      await _channel.invokeMethod<void>('startRecording', {
        'path': path,
        'maxSeconds': maxSeconds,
      });
      recording = true;
      level = 0;
      _safeNotify();
      return path;
    } on MissingPluginException {
      throw const AppProblem(
        Problem.speechUnavailable,
        'Audio recording is unavailable on this platform',
      );
    } on PlatformException catch (e) {
      if (e.code == 'micPermissionDenied') {
        throw const AppProblem(Problem.micPermissionDenied);
      }
      throw AppProblem(Problem.speechUnavailable, e.message);
    }
  }

  /// Stops recording and returns the finalized 16 kHz mono WAV file path.
  Future<String?> stopRecording() async {
    if (!recording) return null;
    try {
      final path = await _channel.invokeMethod<String>('stopRecording');
      recording = false;
      level = 0;
      _safeNotify();
      return path;
    } on MissingPluginException {
      recording = false;
      level = 0;
      _safeNotify();
      return null;
    } on PlatformException catch (e) {
      recording = false;
      level = 0;
      _safeNotify();
      throw AppProblem(Problem.speechUnavailable, e.message);
    }
  }

  Future<void> cancelRecording() async {
    if (!recording) return;
    recording = false;
    level = 0;
    _safeNotify();
    try {
      await _channel.invokeMethod<void>('cancelRecording');
    } on PlatformException catch (error) {
      appLog('speech', 'cancelRecording failed', error: error);
    } on MissingPluginException {
      // Host tests.
    }
  }

  /// Starts offline dictation via Android's on-device SpeechRecognizer, OR
  /// records & transcribes via LiteRT Moonshine neural STT when enabled.
  Future<void> startDictation({
    required String localeTag,
    required void Function(String text, bool isFinal) onResult,
  }) async {
    await bargeIn();
    _onDictationUpdate = onResult;
    partialTranscript = '';
    lastSttErrorCode = null;
    if (sttBackend == SpeechBackendKind.neuralLiteRt && neuralSttInstalled) {
      dictating = true;
      _safeNotify();
      try {
        await startRecording(maxSeconds: 25);
      } catch (_) {
        dictating = false;
        _safeNotify();
        rethrow;
      }
      return;
    }
    try {
      await _channel.invokeMethod<void>('startDictation', {
        'locale': localeTag,
      });
      dictating = true;
      _safeNotify();
    } on MissingPluginException {
      dictating = false;
      _safeNotify();
      throw const AppProblem(
        Problem.speechUnavailable,
        'Offline dictation is unavailable on this platform',
      );
    } on PlatformException catch (e) {
      dictating = false;
      _safeNotify();
      if (e.code == 'micPermissionDenied') {
        throw const AppProblem(Problem.micPermissionDenied);
      }
      throw AppProblem(Problem.speechUnavailable, e.message);
    }
  }

  Future<String?> stopDictation({String? language}) async {
    if (!dictating && !recording) return null;
    if (sttBackend == SpeechBackendKind.neuralLiteRt && recording) {
      final wavPath = await stopRecording();
      dictating = false;
      _safeNotify();
      if (wavPath == null) return null;
      final clip = File(wavPath);
      final String? text;
      try {
        text = await transcribeWavWithNeuralStt(wavPath, language: language);
      } finally {
        if (await clip.exists()) {
          await clip.delete();
        }
      }
      if (text != null) {
        partialTranscript = text;
        _onDictationUpdate?.call(text, true);
        _safeNotify();
      }
      return text;
    }
    dictating = false;
    _safeNotify();
    try {
      await _channel.invokeMethod<void>('stopDictation');
    } on PlatformException catch (error) {
      appLog('speech', 'stopDictation failed', error: error);
    } on MissingPluginException {
      // Host tests.
    }
    return partialTranscript.isEmpty ? null : partialTranscript;
  }

  /// Transcribes a 16 kHz mono WAV file using LiteRT Moonshine/Whisper STT.
  Future<String?> transcribeWavWithNeuralStt(
    String wavPath, {
    String? language,
  }) async {
    try {
      final bytes = await File(wavPath).readAsBytes();
      final pcm = _extractWavPcm(bytes);
      if (pcm.isEmpty) {
        throw const FormatException('Recorded WAV contains no PCM audio frames');
      }
      _neuralStt ??= await edge.FlutterEdgeAi.getActiveStt();
      final transcript = await _neuralStt!.transcribe(pcm, language: language);
      return transcript.trim();
    } catch (e) {
      throw AppProblem(Problem.speechUnavailable, e.toString());
    }
  }

  /// Installs the pinned LiteRT Moonshine Tiny INT8 on-device STT model.
  Future<void> installNeuralStt() async {
    if (installingSpeechModel) return;
    installingSpeechModel = true;
    speechInstallProgress = 0;
    _safeNotify();
    try {
      await edge.FlutterEdgeAi.installStt()
          .fromCatalog(LiteRtSpeechModels.moonshineTiny.i8)
          .withProgress((p) {
            speechInstallProgress = (p / 100).clamp(0.0, 1.0);
            _safeNotify();
          })
          .install();
      neuralSttInstalled = true;
      sttBackend = SpeechBackendKind.neuralLiteRt;
    } catch (e) {
      throw AppProblem(Problem.downloadFailed, e.toString());
    } finally {
      installingSpeechModel = false;
      _safeNotify();
    }
  }

  /// Installs the pinned LiteRT Matcha-TTS neural synthesizer.
  Future<void> installNeuralTts() async {
    if (installingSpeechModel) return;
    installingSpeechModel = true;
    speechInstallProgress = 0;
    _safeNotify();
    try {
      await edge.FlutterEdgeAi.installTts()
          .fromCatalog(LiteRtSpeechModels.matchaTts.bundle)
          .withProgress((p) {
            speechInstallProgress = (p / 100).clamp(0.0, 1.0);
            _safeNotify();
          })
          .install();
      neuralTtsInstalled = true;
      ttsBackend = SpeechBackendKind.neuralLiteRt;
    } catch (e) {
      throw AppProblem(Problem.downloadFailed, e.toString());
    } finally {
      installingSpeechModel = false;
      _safeNotify();
    }
  }

  /// Feeds a streaming LLM token delta; speaks completed sentences immediately
  /// when [autoSpeak] is enabled.
  void onStreamingDelta(String delta, {required String localeTag}) {
    if (!autoSpeak) return;
    for (final sentence in _streamBuffer.push(delta)) {
      unawaited(
        speak(sentence, localeTag: localeTag, queue: true).catchError((
          Object err,
          StackTrace st,
        ) {
          appLog('speech', 'Streaming TTS utterance failed', error: err, stackTrace: st);
        }),
      );
    }
  }

  /// Flushes any trailing sentence at the end of an LLM response.
  void onStreamingComplete({required String localeTag}) {
    if (!autoSpeak) {
      _streamBuffer.clear();
      return;
    }
    final tail = _streamBuffer.flush();
    if (tail != null) {
      unawaited(
        speak(tail, localeTag: localeTag, queue: true).catchError((
          Object err,
          StackTrace st,
        ) {
          appLog('speech', 'Final TTS utterance failed', error: err, stackTrace: st);
        }),
      );
    }
  }

  void _clearNeuralTtsQueue() {
    while (_neuralTtsQueue.isNotEmpty) {
      final entry = _neuralTtsQueue.removeFirst();
      if (!entry.done.isCompleted) entry.done.complete();
    }
  }

  Future<void> _drainNeuralTtsQueue() async {
    if (_drainingNeuralTts) return;
    _drainingNeuralTts = true;
    try {
      while (_neuralTtsQueue.isNotEmpty && !_disposed) {
        final item = _neuralTtsQueue.removeFirst();
        if (item.epoch != _speakEpoch) {
          if (!item.done.isCompleted) item.done.complete();
          continue;
        }
        try {
          speaking = true;
          _safeNotify();
          _neuralTts ??= await edge.FlutterEdgeAi.getActiveTts();
          if (item.epoch != _speakEpoch || _disposed) {
            if (!item.done.isCompleted) item.done.complete();
            continue;
          }
          final pcm = await _neuralTts!.synthesize(item.text);
          if (item.epoch != _speakEpoch || _disposed) {
            if (!item.done.isCompleted) item.done.complete();
            continue;
          }
          await _channel.invokeMethod<void>('playPcm', {
            'pcm': pcm,
            'sampleRate': _neuralTts!.sampleRate,
          });
          if (!item.done.isCompleted) item.done.complete();
        } catch (e, stack) {
          appLog('speech', 'Neural TTS fallback to system TTS', error: e, stackTrace: stack);
          if (item.epoch == _speakEpoch && !_disposed) {
            try {
              await _speakSystem(item.text, localeTag: item.localeTag, queue: true);
              if (!item.done.isCompleted) item.done.complete();
            } catch (sysErr, sysStack) {
              if (!item.done.isCompleted) item.done.completeError(sysErr, sysStack);
            }
          } else {
            if (!item.done.isCompleted) item.done.complete();
          }
        }
      }
    } finally {
      _drainingNeuralTts = false;
      if (_neuralTtsQueue.isEmpty) {
        speaking = false;
        _safeNotify();
      }
    }
  }

  Future<void> _speakSystem(
    String cleaned, {
    required String localeTag,
    required bool queue,
  }) async {
    try {
      await _channel.invokeMethod<void>('speak', {
        'text': cleaned,
        'locale': localeTag,
        'rate': speechRate,
        'queue': queue,
      });
    } on PlatformException catch (e) {
      speaking = false;
      _safeNotify();
      throw AppProblem(Problem.speechUnavailable, e.message);
    } on MissingPluginException {
      speaking = false;
      _safeNotify();
    }
  }

  /// Speaks [text] offline via neural LiteRT TTS (if active) or Android TTS.
  Future<void> speak(
    String text, {
    required String localeTag,
    bool queue = false,
  }) async {
    final cleaned = SentenceSpeechBuffer._clean(text);
    if (cleaned.isEmpty) return;
    if (ttsBackend == SpeechBackendKind.neuralLiteRt &&
        neuralTtsInstalled &&
        localeTag.startsWith('en')) {
      if (!queue) {
        _speakEpoch++;
        _clearNeuralTtsQueue();
      }
      final done = Completer<void>();
      _neuralTtsQueue.add((
        text: cleaned,
        localeTag: localeTag,
        epoch: _speakEpoch,
        done: done,
      ));
      unawaited(_drainNeuralTtsQueue());
      return done.future;
    }
    await _speakSystem(cleaned, localeTag: localeTag, queue: queue);
  }

  Future<void> stopSpeaking() async {
    _speakEpoch++;
    _clearNeuralTtsQueue();
    _streamBuffer.clear();
    speaking = false;
    _safeNotify();
    try {
      await _channel.invokeMethod<void>('stopSpeaking');
    } on PlatformException catch (error) {
      appLog('speech', 'stopSpeaking failed', error: error);
    } on MissingPluginException {
      // Host tests.
    }
  }

  Future<void> playFile(String path) async {
    await stopSpeaking();
    activeClipPath = path;
    playingClip = true;
    _safeNotify();
    try {
      await _channel.invokeMethod<void>('playFile', {'path': path});
    } on PlatformException catch (error) {
      appLog('speech', 'playFile failed', error: error);
      playingClip = false;
      activeClipPath = null;
      _safeNotify();
      throw AppProblem(Problem.speechUnavailable, error.message);
    } on MissingPluginException {
      playingClip = false;
      activeClipPath = null;
      _safeNotify();
    }
  }

  Future<void> stopPlayback() async {
    playingClip = false;
    activeClipPath = null;
    _safeNotify();
    try {
      await _channel.invokeMethod<void>('stopPlayback');
    } on PlatformException catch (error) {
      appLog('speech', 'stopPlayback failed', error: error);
    } on MissingPluginException {
      // Host tests.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _speakEpoch++;
    _clearNeuralTtsQueue();
    _onDictationUpdate = null;
    _channel.setMethodCallHandler(null);
    unawaited(_neuralStt?.close());
    unawaited(_neuralTts?.close());
    super.dispose();
  }
}
