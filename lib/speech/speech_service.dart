import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';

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

/// Extracts complete speakable sentences from streaming LLM deltas so TTS can
/// start speaking immediately while generation continues.
class SentenceSpeechBuffer {
  final StringBuffer _pending = StringBuffer();

  static final _markdownNoise = RegExp(r'[*_`#>\[\]]+');
  static final _sentenceEnd = RegExp(r'([.!?。！？]+[\s\n]+|\n{2,})');

  List<String> push(String delta) {
    if (delta.isEmpty) return const [];
    _pending.write(delta);
    final raw = _pending.toString();
    final ready = <String>[];
    var consumed = 0;
    for (final match in _sentenceEnd.allMatches(raw)) {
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
    }
    return ready;
  }

  String? flush() {
    final text = _clean(_pending.toString());
    _pending.clear();
    return text.isEmpty ? null : text;
  }

  void clear() => _pending.clear();

  static String _clean(String raw) =>
      raw.replaceAll(_markdownNoise, '').replaceAll(RegExp(r'\s+'), ' ').trim();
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
  SpeechBackendKind sttBackend = SpeechBackendKind.systemOffline;
  SpeechBackendKind ttsBackend = SpeechBackendKind.systemOffline;
  bool neuralSttInstalled = false;
  bool neuralTtsInstalled = false;

  edge.SpeechRecognizer? _neuralStt;
  edge.SpeechSynthesizer? _neuralTts;
  final SentenceSpeechBuffer _streamBuffer = SentenceSpeechBuffer();
  void Function(String text, bool isFinal)? _onDictationUpdate;

  Future<void> _onPlatformCall(MethodCall call) async {
    switch (call.method) {
      case 'amplitude':
        level = ((call.arguments as num?)?.toDouble() ?? 0).clamp(0.0, 1.0);
        notifyListeners();
      case 'ttsState':
        speaking = call.arguments == 'speaking';
        notifyListeners();
      case 'playbackState':
        playingClip = call.arguments == 'playing';
        if (!playingClip) activeClipPath = null;
        notifyListeners();
      case 'sttPartial':
        final text = (call.arguments as String?) ?? '';
        partialTranscript = text;
        _onDictationUpdate?.call(text, false);
        notifyListeners();
      case 'sttFinal':
        final text = (call.arguments as String?) ?? '';
        dictating = false;
        partialTranscript = text;
        _onDictationUpdate?.call(text, true);
        notifyListeners();
      case 'sttError':
        dictating = false;
        notifyListeners();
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
    } on PlatformException {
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
    notifyListeners();
  }

  void setHandsFreeVoice(bool enabled) {
    handsFreeVoice = enabled;
    if (enabled) autoSpeak = true;
    notifyListeners();
  }

  void setSpeechRate(double rate) {
    speechRate = rate.clamp(0.5, 2.0);
    notifyListeners();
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
      notifyListeners();
      return path;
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
      notifyListeners();
      return path;
    } on PlatformException catch (e) {
      recording = false;
      level = 0;
      notifyListeners();
      throw AppProblem(Problem.speechUnavailable, e.message);
    }
  }

  Future<void> cancelRecording() async {
    if (!recording) return;
    recording = false;
    level = 0;
    notifyListeners();
    try {
      await _channel.invokeMethod<void>('cancelRecording');
    } on PlatformException {
      // Ignore cleanup failures.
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
    if (sttBackend == SpeechBackendKind.neuralLiteRt && neuralSttInstalled) {
      dictating = true;
      notifyListeners();
      await startRecording(maxSeconds: 25);
      return;
    }
    try {
      await _channel.invokeMethod<void>('startDictation', {
        'locale': localeTag,
      });
      dictating = true;
      notifyListeners();
    } on PlatformException catch (e) {
      dictating = false;
      notifyListeners();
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
      notifyListeners();
      if (wavPath == null) return null;
      final text = await transcribeWavWithNeuralStt(
        wavPath,
        language: language,
      );
      final clip = File(wavPath);
      if (await clip.exists()) await clip.delete();
      if (text != null) {
        partialTranscript = text;
        _onDictationUpdate?.call(text, true);
        notifyListeners();
      }
      return text;
    }
    dictating = false;
    notifyListeners();
    try {
      await _channel.invokeMethod<void>('stopDictation');
    } on PlatformException {
      // Ignore stop race.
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
      // Skip 44-byte RIFF WAV header to get raw 16-bit LE mono PCM.
      final pcm = bytes.length > 44 ? Uint8List.sublistView(bytes, 44) : bytes;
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
    notifyListeners();
    try {
      await edge.FlutterEdgeAi.installStt()
          .fromCatalog(LiteRtSpeechModels.moonshineTiny.i8)
          .withProgress((p) {
            speechInstallProgress = (p / 100).clamp(0.0, 1.0);
            notifyListeners();
          })
          .install();
      neuralSttInstalled = true;
      sttBackend = SpeechBackendKind.neuralLiteRt;
    } catch (e) {
      throw AppProblem(Problem.downloadFailed, e.toString());
    } finally {
      installingSpeechModel = false;
      notifyListeners();
    }
  }

  /// Installs the pinned LiteRT Matcha-TTS neural synthesizer.
  Future<void> installNeuralTts() async {
    if (installingSpeechModel) return;
    installingSpeechModel = true;
    speechInstallProgress = 0;
    notifyListeners();
    try {
      await edge.FlutterEdgeAi.installTts()
          .fromCatalog(LiteRtSpeechModels.matchaTts.bundle)
          .withProgress((p) {
            speechInstallProgress = (p / 100).clamp(0.0, 1.0);
            notifyListeners();
          })
          .install();
      neuralTtsInstalled = true;
      ttsBackend = SpeechBackendKind.neuralLiteRt;
    } catch (e) {
      throw AppProblem(Problem.downloadFailed, e.toString());
    } finally {
      installingSpeechModel = false;
      notifyListeners();
    }
  }

  /// Feeds a streaming LLM token delta; speaks completed sentences immediately
  /// when [autoSpeak] is enabled.
  void onStreamingDelta(String delta, {required String localeTag}) {
    if (!autoSpeak) return;
    for (final sentence in _streamBuffer.push(delta)) {
      unawaited(speak(sentence, localeTag: localeTag, queue: true));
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
      unawaited(speak(tail, localeTag: localeTag, queue: true));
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
      try {
        speaking = true;
        notifyListeners();
        _neuralTts ??= await edge.FlutterEdgeAi.getActiveTts();
        final pcm = await _neuralTts!.synthesize(cleaned);
        await _channel.invokeMethod<void>('playPcm', {
          'pcm': pcm,
          'sampleRate': _neuralTts!.sampleRate,
        });
        speaking = false;
        notifyListeners();
        return;
      } catch (e) {
        debugPrint('Neural TTS fallback to system TTS: $e');
      }
    }
    try {
      await _channel.invokeMethod<void>('speak', {
        'text': cleaned,
        'locale': localeTag,
        'rate': speechRate,
        'queue': queue,
      });
    } on PlatformException catch (e) {
      throw AppProblem(Problem.speechUnavailable, e.message);
    } on MissingPluginException {
      // Host tests.
    }
  }

  Future<void> stopSpeaking() async {
    _streamBuffer.clear();
    speaking = false;
    notifyListeners();
    try {
      await _channel.invokeMethod<void>('stopSpeaking');
    } on PlatformException {
      // Ignore cleanup race.
    } on MissingPluginException {
      // Host tests.
    }
  }

  Future<void> playFile(String path) async {
    await stopSpeaking();
    activeClipPath = path;
    playingClip = true;
    notifyListeners();
    try {
      await _channel.invokeMethod<void>('playFile', {'path': path});
    } on PlatformException {
      playingClip = false;
      activeClipPath = null;
      notifyListeners();
    } on MissingPluginException {
      playingClip = false;
      activeClipPath = null;
      notifyListeners();
    }
  }

  Future<void> stopPlayback() async {
    playingClip = false;
    activeClipPath = null;
    notifyListeners();
    try {
      await _channel.invokeMethod<void>('stopPlayback');
    } on PlatformException {
      // Ignore.
    } on MissingPluginException {
      // Host tests.
    }
  }

  @override
  void dispose() {
    unawaited(_neuralStt?.close());
    unawaited(_neuralTts?.close());
    super.dispose();
  }
}
