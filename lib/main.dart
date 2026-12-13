import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show QueryRow;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'application/app_log.dart';
import 'application/app_problem.dart';
import 'application/conversation.dart';
import 'data/artifacts.dart';
import 'data/catalog.dart';
import 'data/chat_store.dart';
import 'inference/engine_runtime.dart';
import 'inference/runtime.dart';
import 'l10n/app_localizations.dart';
import 'speech/speech_service.dart';
import 'ui/benchmark_lab.dart';
import 'ui/formatted_message.dart';
import 'ui/inference_stats.dart';
import 'ui/language.dart';
import 'ui/localized_problem.dart';
import 'ui/memory_manager.dart';
import 'ui/models.dart';
import 'ui/settings.dart';
import 'ui/system_health_view.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final root = await getApplicationSupportDirectory();
  if (Platform.isIOS) {
    try {
      await ArtifactStore.channel.invokeMethod<void>('prepareStorage');
    } catch (error, stackTrace) {
      appLog(
        'main',
        'iOS prepareStorage failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
  final db = ChatStore(
    NativeDatabase.createInBackground(File('${root.path}/chat.sqlite')),
    mediaDirectory: '${root.path}/media',
  );
  final files = ArtifactStore(Directory('${root.path}/models'));
  final speech = SpeechService(mediaDirectory: Directory('${root.path}/media'));
  final preferences = SharedPreferencesAsync();
  const languageKey = 'appLanguage';
  final savedLanguage = await preferences.getString(languageKey);
  runApp(
    PocketChat(
      db: db,
      files: files,
      root: root,
      runtime: createNativeRuntime(files),
      speech: speech,
      initialLanguage:
          AppLanguage.values.asNameMap()[savedLanguage] ?? AppLanguage.device,
      saveLanguage: (value) => preferences.setString(languageKey, value.name),
    ),
  );
}

Future<XFile?> pickGalleryPhoto() => ImagePicker().pickImage(
  source: ImageSource.gallery,
  maxWidth: 1024,
  maxHeight: 1024,
  requestFullMetadata: false,
);

Future<XFile?> pickCameraPhoto() => ImagePicker().pickImage(
  source: ImageSource.camera,
  maxWidth: 1024,
  maxHeight: 1024,
  requestFullMetadata: false,
);

class PocketChat extends StatefulWidget {
  const PocketChat({
    super.key,
    required this.db,
    required this.files,
    required this.root,
    required this.runtime,
    this.speech,
    this.initialLanguage = AppLanguage.device,
    required this.saveLanguage,
    this.pickPhoto = pickGalleryPhoto,
    this.takePhoto = pickCameraPhoto,
  });
  final ChatStore db;
  final ArtifactStore files;
  final Directory root;
  final ChatRuntime runtime;
  final SpeechService? speech;
  final Future<XFile?> Function() pickPhoto;
  final Future<XFile?> Function() takePhoto;
  final AppLanguage initialLanguage;
  final Future<void> Function(AppLanguage) saveLanguage;

  @override
  State<PocketChat> createState() => _PocketChatState();
}

class _PocketChatState extends State<PocketChat> {
  late AppLanguage language = widget.initialLanguage;

  Future<void> changeLanguage(AppLanguage value) async {
    await widget.saveLanguage(value);
    if (mounted) setState(() => language = value);
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    onGenerateTitle: (context) => AppLocalizations.of(context).appName,
    locale: language.locale,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff315b54)),
      scaffoldBackgroundColor: const Color(0xfff8f9f6),
      useMaterial3: true,
    ),
    home: _Home(widget, language, changeLanguage),
  );
}

class _Home extends StatefulWidget {
  const _Home(this.app, this.language, this.changeLanguage);
  final PocketChat app;
  final AppLanguage language;
  final Future<void> Function(AppLanguage) changeLanguage;
  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  PocketChat get app => widget.app;
  ChatStore get db => app.db;
  late final SpeechService speech =
      app.speech ??
      SpeechService(mediaDirectory: Directory('${app.root.path}/media'));
  late final bool _ownsSpeech = app.speech == null;

  final draft = TextEditingController(), scroll = ScrollController();
  var tab = 2, working = false;
  ChatModel model = catalog.first;
  Profile? profile;
  AppLocalizations get strings => AppLocalizations.of(context);
  Profile get factoryProfile => Profile(prompt: strings.defaultPrompt);
  String get localeTag => strings.localeName == 'vi' ? 'vi-VN' : 'en-US';
  int? chat;
  File? attachment;
  File? audioAttachment;
  List<QueryRow> chats = [], turns = [];
  List<LoraAdapter> _modelAdapters = const [];
  late final generation = ConversationController(db, app.runtime);
  late final ValueNotifier<bool> _busyNotifier = ValueNotifier(false);
  int _lastFilesVersion = -1;
  bool _scrollScheduled = false;
  int? _speakingAttemptId;

  bool get busy => generation.busy;
  bool get stopping => generation.stopping;
  String get live => generation.live;
  ResidentModelRuntime? get _residentRuntime =>
      app.runtime is ResidentModelRuntime
      ? app.runtime as ResidentModelRuntime
      : null;
  bool get _modelAlreadyInRam {
    final info = _residentRuntime?.residentModel.value;
    return info != null &&
        info.modelId == model.id &&
        info.status != ResidentModelStatus.loading;
  }

  String get status => stopping
      ? strings.stopping
      : live.isEmpty
      ? (_modelAlreadyInRam ? strings.generating : strings.openingModel)
      : strings.generating;

  bool _wasBusy = false, _wasStopping = false;

  void _syncBusy() {
    final next = busy || working;
    if (_busyNotifier.value != next) _busyNotifier.value = next;
  }

  void onGeneration() {
    _syncBusy();
    // Only trigger full Scaffold rebuild when busy/stopping state transitions;
    // live token deltas render inside an isolated ListenableBuilder.
    if (_wasBusy != busy || _wasStopping != stopping) {
      _wasBusy = busy;
      _wasStopping = stopping;
      refresh();
    }
    bottomIfNearEnd();
  }

  void _onFilesChanged() {
    if (app.files.stateVersion == _lastFilesVersion) return;
    _lastFilesVersion = app.files.stateVersion;
    unawaited(
      _refreshModelAdapters().then((_) {
        if (mounted) setState(() {});
      }),
    );
    refresh();
  }

  void _onSpeechChanged() {
    if (!speech.speaking && _speakingAttemptId != null) {
      _speakingAttemptId = null;
    }
  }

  ChatModel _resolveModel(String id) =>
      app.files.findModel(id) ??
      ChatModel(
        id,
        id,
        Artifact('$id.missing', '', 0),
        family: ModelFamily.general,
        format: ModelFormat.gguf,
      );

  @override
  void initState() {
    super.initState();
    _lastFilesVersion = app.files.stateVersion;
    app.files.addListener(_onFilesChanged);
    speech.addListener(_onSpeechChanged);
    generation.addListener(onGeneration);
    guard(() async {
      // Load persisted custom & proprietary sideload models before opening chats.
      final custom = await db.customModels();
      app.files.setCustomModels(custom);
      await app.files.syncNativeDownloads();

      // A crash can leave a staged media file or a partially copied model import.
      final media = Directory('${app.root.path}/media');
      if (await media.exists()) {
        final refs = await db.referencedImages();
        await for (final f in media.list()) {
          if (f is File && !refs.contains(f.path)) await f.delete();
        }
      }
      if (await app.files.root.exists()) {
        await for (final f in app.files.root.list()) {
          if (f is File && f.path.endsWith('.import')) await f.delete();
        }
      }
      chats = await db.chats();
      if (chats.isNotEmpty) {
        await open(chats.first.read<int>('id'));
      } else if (app.files.allModels.any((m) => app.files.ready(m))) {
        await newChat(app.files.allModels.firstWhere((m) => app.files.ready(m)));
      }
    });
  }

  @override
  void dispose() {
    app.files.removeListener(_onFilesChanged);
    speech.removeListener(_onSpeechChanged);
    speech.clearDictationCallback();
    generation.removeListener(onGeneration);
    if (generation.busy) {
      unawaited(generation.stop());
    }
    generation.dispose();
    if (_ownsSpeech) speech.dispose();
    _busyNotifier.dispose();
    draft.dispose();
    scroll.dispose();
    super.dispose();
  }

  void refresh() {
    if (mounted) setState(() {});
  }

  void notice(Object message) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(localizedException(strings, message))),
      );
    }
  }

  Future<void> guard(Future<void> Function() action) async {
    if (working || busy) return;
    working = true;
    _syncBusy();
    refresh();
    try {
      await action();
    } catch (e) {
      notice(e);
    } finally {
      working = false;
      _syncBusy();
      refresh();
    }
  }

  Future<void> _refreshModelAdapters() async {
    _modelAdapters = model.supportsLora
        ? await app.files.adapters(model)
        : const [];
  }

  Future<void> clearDraft() async {
    draft.clear();
    final f = attachment;
    attachment = null;
    if (f != null && await f.exists()) await f.delete();
    final a = audioAttachment;
    audioAttachment = null;
    if (a != null && await a.exists()) await a.delete();
  }

  Future<void> newChat(ChatModel selected, {int targetTab = 0}) async {
    await speech.bargeIn();
    await clearDraft();
    generation.clearLastRun();
    model = selected;
    profile = await db.savedDefaults(model.id);
    await _refreshModelAdapters();
    chat = null;
    turns = [];
    tab = targetTab;
    refresh();
  }

  Future<void> preloadModel(ChatModel target) async {
    final resident = _residentRuntime;
    if (resident == null) return;
    final defaults = await db.savedDefaults(target.id) ?? factoryProfile;
    await resident.preload(target, defaults);
    if (tab == 0 && chat == null && model.id != target.id) {
      model = target;
      profile = defaults;
      await _refreshModelAdapters();
    }
    refresh();
  }

  Future<void> unloadModel() async {
    final resident = _residentRuntime;
    if (resident != null) {
      await resident.unload();
    } else {
      await app.runtime.release();
    }
    refresh();
  }

  Future<void> _copyMessage(String raw, {required bool asRaw}) async {
    final text = asRaw ? raw : formattedPlainText(raw);
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 2),
          content: Text(asRaw ? strings.copiedRawText : strings.copiedText),
        ),
      );
    }
  }

  void _openChatHealth(int chatId, String title) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SystemHealthView.forChat(
          store: db,
          chatId: chatId,
          title: title,
          models: app.files.allModels,
        ),
      ),
    );
  }

  void _openMemoryManager() {
    final resident = _residentRuntime;
    if (resident == null) return;
    showMemoryManagerSheet(
      context,
      runtime: resident,
      files: app.files,
      busy: busy || working,
      busyListenable: _busyNotifier,
      onLoadModel: (target) => guard(() => preloadModel(target)),
      onUnload: () => guard(unloadModel),
    );
  }

  Future<void> open(int id) async {
    await speech.bargeIn();
    final row = await db.chatById(id);
    await clearDraft();
    generation.clearLastRun();
    chat = id;
    model = _resolveModel(row.read<String>('model'));
    profile = Profile.decode(row.read<String>('settings'));
    await _refreshModelAdapters();
    turns = await db.turns(chat!);
    tab = 0;
    refresh();
    bottom();
  }

  void bottom() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (scroll.hasClients) scroll.jumpTo(scroll.position.maxScrollExtent);
  });

  void bottomIfNearEnd() {
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (!mounted || !scroll.hasClients) return;
      final pos = scroll.position;
      if (pos.maxScrollExtent - pos.pixels < 160) {
        scroll.jumpTo(pos.maxScrollExtent);
      }
    });
  }

  Future<bool> confirm(String title) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(title),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: Text(strings.remove),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> photo({bool camera = false}) async {
    final x = camera ? await app.takePhoto() : await app.pickPhoto();
    if (x == null) return;
    if (await x.length() > 24 * 1024 * 1024) {
      throw const AppProblem(Problem.imageTooLarge);
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      await x.readAsBytes(),
    );
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        if (descriptor.width * descriptor.height > 16000000) {
          throw const AppProblem(Problem.imageTooLarge);
        }
        // Explicitly cap long edge to 1024 px off the UI path for fast vision prefill.
        final longEdge = math.max(descriptor.width, descriptor.height);
        final scale = longEdge > 1024 ? 1024 / longEdge : 1.0;
        final targetW = math.max(1, (descriptor.width * scale).round());
        final targetH = math.max(1, (descriptor.height * scale).round());
        final codec = await descriptor.instantiateCodec(
          targetWidth: targetW,
          targetHeight: targetH,
        );
        try {
          final frame = await codec.getNextFrame();
          try {
            final bytes = await frame.image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            if (bytes == null) throw const AppProblem(Problem.imageReadFailed);
            final dir = await Directory('${app.root.path}/media')
                .create(recursive: true);
            final file = File(
              '${dir.path}/${DateTime.now().microsecondsSinceEpoch}.png',
            );
            await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
            final old = attachment;
            attachment = file;
            if (old != null && await old.exists()) await old.delete();
          } finally {
            frame.image.dispose();
          }
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } on AppProblem {
      rethrow;
    } on Exception {
      throw const AppProblem(Problem.imageReadFailed);
    } finally {
      buffer.dispose();
    }
  }

  Future<void> attachAudioFile() async {
    final uri = await ArtifactStore.channel.invokeMethod<String>('pick');
    if (uri == null) return;
    final dir = await Directory('${app.root.path}/media')
        .create(recursive: true);
    final dest = File(
      '${dir.path}/audio_${DateTime.now().microsecondsSinceEpoch}.wav',
    );
    try {
      await ArtifactStore.channel.invokeMethod<String>('copyAdapter', {
        'uri': uri,
        'destination': dest.path,
        'bytes': 24 * 1024 * 1024,
      });
    } catch (_) {
      if (await dest.exists()) await dest.delete();
      rethrow;
    }
    final old = audioAttachment;
    audioAttachment = dest;
    if (old != null && await old.exists()) await old.delete();
  }

  Future<void> toggleDirectAudioRecord() async {
    if (speech.recording) {
      final path = await speech.stopRecording();
      if (path != null) {
        final old = audioAttachment;
        audioAttachment = File(path);
        if (old != null && await old.exists()) await old.delete();
        refresh();
      }
    } else {
      await speech.startRecording();
      refresh();
    }
  }

  Future<void> toggleDictation() async {
    if (speech.dictating) {
      await speech.stopDictation(language: strings.localeName);
    } else {
      final base = draft.text.trim();
      await speech.startDictation(
        localeTag: localeTag,
        onResult: (text, isFinal) {
          if (!mounted || text.trim().isEmpty) return;
          draft.text = base.isEmpty ? text.trim() : '$base ${text.trim()}';
          draft.selection = TextSelection.collapsed(offset: draft.text.length);
          if (isFinal && speech.handsFreeVoice && !busy && !working) {
            unawaited(send());
          }
        },
      );
    }
    refresh();
  }

  Future<void> send([QueryRow? retry]) async {
    if (busy || working) return;
    final localStrings = strings;
    final activeLocale = localeTag;
    final image = retry == null
        ? attachment?.path
        : retry.readNullable<String>('image');
    final audio = retry == null
        ? audioAttachment?.path
        : retry.readNullable<String>('audio');
    final question =
        retry?.read<String>('question') ??
        (draft.text.trim().isEmpty && image != null
            ? localStrings.describeImage
            : draft.text.trim().isEmpty && audio != null
            ? localStrings.describeAudio
            : draft.text.trim());
    if (question.isEmpty) return;
    final snapshot = profile ?? Profile(prompt: localStrings.defaultPrompt);
    working = true;
    _syncBusy();
    refresh();
    try {
      await speech.bargeIn();
      if (!mounted) return;
      await generation.send(
        chat: chat,
        model: model,
        profile: snapshot,
        question: question,
        image: image,
        audio: audio,
        retryTurn: retry?.read<int>('id'),
        onDelta: (delta) =>
            speech.onStreamingDelta(delta, localeTag: activeLocale),
        onSaved: (id) async {
          chat = id;
          profile = snapshot;
          if (retry == null) {
            attachment = null;
            audioAttachment = null;
            draft.clear();
          }
          turns = await db.turns(id);
          refresh();
          bottom();
        },
      );
      if (!stopping && generation.lastRun?.status == 'complete') {
        speech.onStreamingComplete(localeTag: activeLocale);
      }
      if (chat != null) turns = await db.turns(chat!);
      chats = await db.chats();
    } catch (e) {
      notice(e);
    } finally {
      working = false;
      _syncBusy();
      refresh();
      bottomIfNearEnd();
    }
  }

  Future<void> stop() async {
    try {
      await speech.stopSpeaking();
      await generation.stop();
    } catch (e) {
      notice(e);
    }
  }

  Future<void> _updateActiveProfile(Profile updated) async {
    if (chat != null) await db.saveSettings(chat!, updated);
    profile = updated;
    refresh();
  }

  Future<void> settings() async {
    final defaults = await db.savedDefaults(model.id) ?? factoryProfile;
    final adapters = model.supportsLora
        ? await app.files.adapters(model)
        : null;
    final drafters = model.supportsExternalDrafter
        ? await app.files.drafters(model)
        : null;
    if (!mounted) return;
    final value = await editProfile(
      context,
      profile ?? defaults,
      strings.chatSettings,
      defaults: defaults,
      execuTorch: model.engine == InferenceEngine.execuTorch,
      supportsMtp: model.supportsMtp,
      supportsLlamaSpeculative: model.supportsExternalDrafter,
      supportsNpu: model.supportsNpu,
      supportsLlamaTuning: model.format == ModelFormat.gguf,
      adapters: adapters,
      drafters: drafters,
    );
    if (value != null) {
      _modelAdapters = adapters ?? const [];
      await _updateActiveProfile(value);
    }
  }

  Future<void> _cycleSpeculativeQuick() async {
    final current = profile ?? factoryProfile;
    final nextMode = switch (model.format) {
      ModelFormat.liteRtLm =>
        current.isSpeculativeActive ? 'off' : 'on',
      ModelFormat.gguf => switch (current.effectiveSpeculativeMode) {
        'off' => 'ngram',
        'ngram' => 'mtp',
        _ => 'off',
      },
      _ => 'off',
    };
    await _updateActiveProfile(
      current.copyWith(
        speculativeDecoding: nextMode != 'off',
        speculativeMode: nextMode,
      ),
    );
  }

  Future<void> manage(QueryRow row, String action) async {
    final id = row.read<int>('id');
    if (action == 'delete') {
      if (!await confirm(strings.removeChat)) return;
      final turnRows = await db.turns(id);
      final mediaPaths = <String>{
        ...turnRows.map((r) => r.readNullable<String>('image')).nonNulls,
        ...turnRows.map((r) => r.readNullable<String>('audio')).nonNulls,
      };
      await db.deleteChat(id);
      for (final path in mediaPaths) {
        final f = File(path);
        if (await f.exists()) await f.delete();
      }
      if (chat == id) {
        await newChat(model, targetTab: 1);
      }
    } else {
      var name = row.read<String>('title');
      final value = await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(strings.renameChat),
          content: TextFormField(
            initialValue: name,
            onChanged: (s) => name = s,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, name.trim()),
              child: Text(strings.save),
            ),
          ],
        ),
      );
      if (value != null && value.isNotEmpty) await db.rename(id, value);
    }
    chats = await db.chats();
  }

  String _modalitySubtitle() {
    if (!app.files.ready(model)) return strings.modelRequired;
    final hasVis = app.files.vision(model);
    final hasAud = app.files.audio(model);
    if (hasVis && hasAud) return strings.textImagesAudio;
    if (hasVis) return strings.textAndImages;
    if (hasAud) return '${strings.textOnlyModel} · Audio';
    if (model.projector == null) return strings.textOnlyModel;
    return strings.textOnly;
  }

  Widget _quickControlBar(bool locked) {
    final activeProfile = profile ?? factoryProfile;
    final specMode = activeProfile.effectiveSpeculativeMode;
    final activeLoraLabel = activeProfile.loraId == null
        ? strings.noLora
        : _modelAdapters
                  .where((a) => a.id == activeProfile.loraId)
                  .firstOrNull
                  ?.label ??
              activeProfile.loraId!.substring(
                0,
                activeProfile.loraId!.length.clamp(0, 8),
              );

    return ListenableBuilder(
      listenable: speech,
      builder: (context, _) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
        child: Row(
          children: [
            if (_residentRuntime case final resident?)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ValueListenableBuilder<ResidentModelInfo?>(
                  valueListenable: resident.residentModel,
                  builder: (context, info, _) {
                    final dotColor = switch (info?.status) {
                      ResidentModelStatus.loaded => Colors.green,
                      ResidentModelStatus.generating =>
                        Theme.of(context).colorScheme.primary,
                      ResidentModelStatus.loading => Colors.amber,
                      null => Theme.of(context).colorScheme.outline,
                    };
                    final label = info == null
                        ? strings.noModelInRam
                        : '${strings.loadedInRam}: ${info.modelLabel}';
                    return ActionChip(
                      avatar: Icon(Icons.circle, size: 10, color: dotColor),
                      label: Text(label),
                      onPressed: _openMemoryManager,
                    );
                  },
                ),
              ),
            if (model.supportsSpeculative)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ActionChip(
                  avatar: Icon(
                    Icons.bolt,
                    size: 16,
                    color: specMode == 'off'
                        ? null
                        : Theme.of(context).colorScheme.primary,
                  ),
                  label: Text('Spec: $specMode'),
                  onPressed: locked
                      ? null
                      : () => guard(_cycleSpeculativeQuick),
                ),
              ),
            if (model.supportsLora && _modelAdapters.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: PopupMenuButton<String>(
                  enabled: !locked,
                  onSelected: (selected) => guard(
                    () => _updateActiveProfile(
                      selected.isEmpty
                          ? activeProfile.copyWith(clearLora: true)
                          : activeProfile.copyWith(loraId: selected),
                    ),
                  ),
                  itemBuilder: (_) => [
                    PopupMenuItem(value: '', child: Text(strings.noLora)),
                    for (final a in _modelAdapters)
                      PopupMenuItem(value: a.id, child: Text(a.label)),
                  ],
                  child: Chip(
                    avatar: const Icon(Icons.extension_outlined, size: 16),
                    label: Text('LoRA: $activeLoraLabel'),
                  ),
                ),
              ),
            if (model.format == ModelFormat.gguf)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: FilterChip(
                  avatar: const Icon(Icons.data_object, size: 16),
                  label: const Text('JSON'),
                  selected: activeProfile.jsonMode,
                  onSelected: locked
                      ? null
                      : (v) => guard(
                          () => _updateActiveProfile(
                            activeProfile.copyWith(jsonMode: v),
                          ),
                        ),
                ),
              ),
            FilterChip(
              avatar: Icon(
                speech.autoSpeak
                    ? Icons.volume_up_outlined
                    : Icons.volume_off_outlined,
                size: 16,
              ),
              label: Text(strings.voiceMode),
              selected: speech.autoSpeak,
              onSelected: (v) => speech.setAutoSpeak(v),
            ),
          ],
        ),
      ),
    );
  }

  Widget? _telemetryPill(QueryRow row) {
    final attemptId = row.read<int>('attempt');
    final liveMatch =
        generation.lastAttemptId == attemptId ? generation.lastRun : null;
    final backend =
        row.readNullable<String>('run_backend') ?? liveMatch?.metrics.backend;
    final tps =
        row.readNullable<double>('run_tps') ??
        liveMatch?.metrics.tokensPerSecond;
    final ttftMs = row.readNullable<double>('run_ttft_ms') ?? liveMatch?.ttftMs;
    final cachedPrompt =
        row.readNullable<int>('run_cached_prompt_tokens') ??
        liveMatch?.metrics.cachedPromptTokens;
    final draftTokens =
        row.readNullable<int>('run_draft_tokens') ??
        liveMatch?.metrics.draftTokens;
    final acceptedDraft =
        row.readNullable<int>('run_accepted_draft_tokens') ??
        liveMatch?.metrics.acceptedDraftTokens;
    final acceptanceRate =
        draftTokens != null && acceptedDraft != null && draftTokens > 0
        ? (acceptedDraft / draftTokens) * 100
        : null;
    final peakRssMb =
        row.readNullable<double>('run_peak_rss_mb') ??
        liveMatch?.metrics.peakRssMb;
    final batteryTempC =
        row.readNullable<double>('run_battery_temp_c') ??
        liveMatch?.metrics.batteryTempC;

    final parts = <String>[
      if (backend != null) backend.toUpperCase(),
      if (tps != null) '${tps.toStringAsFixed(1)} tok/s',
      if (ttftMs != null) 'TTFT ${ttftMs.toStringAsFixed(0)} ms',
      if (cachedPrompt != null && cachedPrompt > 0) 'KV $cachedPrompt',
      if (acceptanceRate != null) 'Acc ${acceptanceRate.toStringAsFixed(0)}%',
      if (peakRssMb != null) '${peakRssMb.toStringAsFixed(0)} MB',
      if (batteryTempC != null) '${batteryTempC.toStringAsFixed(1)}°C',
    ];
    if (parts.isEmpty) return null;
    final label = Text(
      parts.join(' · '),
      style: Theme.of(context).textTheme.labelSmall?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: chat == null
          ? label
          : InkWell(
              onTap: () => _openChatHealth(chat!, model.label),
              child: label,
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final locked = busy || working || app.files.isImporting;
    final installed = tab == 0
        ? app.files.allModels.where(app.files.ready).toList()
        : const <ChatModel>[];
    return Scaffold(
      appBar: AppBar(
        title: Text(
          [strings.appName, strings.historyTab, strings.modelsTab][tab],
        ),
        actions: [
          if (tab == 0 && chat != null)
            IconButton(
              tooltip: strings.viewSystemHealth,
              onPressed: locked
                  ? null
                  : () => _openChatHealth(chat!, model.label),
              icon: const Icon(Icons.monitor_heart_outlined),
            ),
          IconButton(
            tooltip: strings.benchmarkLab,
            onPressed: locked
                ? null
                : () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => BenchmarkLabView(
                          files: app.files,
                          runtime: app.runtime,
                          vault: app.files.vault,
                          initialModel: model,
                        ),
                      ),
                    );
                  },
            icon: const Icon(Icons.speed),
          ),
          IconButton(
            tooltip: strings.inferenceStats,
            onPressed: locked
                ? null
                : () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => InferenceStatsView(
                          store: db,
                          models: app.files.allModels,
                        ),
                      ),
                    );
                  },
            icon: const Icon(Icons.insights),
          ),
          PopupMenuButton<AppLanguage>(
            tooltip: strings.language,
            icon: const Icon(Icons.language),
            enabled: !locked,
            initialValue: widget.language,
            onSelected: (value) => guard(() => widget.changeLanguage(value)),
            itemBuilder: (_) => [
              PopupMenuItem(
                value: AppLanguage.device,
                child: Text(strings.systemLanguage),
              ),
              const PopupMenuItem(
                value: AppLanguage.english,
                child: Text('English'),
              ),
              const PopupMenuItem(
                value: AppLanguage.vietnamese,
                child: Text('Tiếng Việt'),
              ),
            ],
          ),
          if (tab == 0)
            IconButton(
              tooltip: strings.chatSettings,
              onPressed: locked ? null : () => guard(settings),
              icon: const Icon(Icons.tune),
            ),
          if (tab != 2)
            IconButton(
              tooltip: strings.newConversation,
              onPressed: locked ? null : () => guard(() => newChat(model)),
              icon: const Icon(Icons.edit_square),
            ),
        ],
      ),
      body: SafeArea(
        child: switch (tab) {
          2 => ModelsView(
            files: app.files,
            db: db,
            speech: speech,
            runtime: app.runtime,
            busy: busy || working,
            preload: (m) => guard(() => preloadModel(m)),
            unload: () => guard(unloadModel),
            choose: (m) => guard(() => newChat(m)),
            remove: (m) => guard(() async {
              if (await confirm(strings.removeModelConfirm(m.label))) {
                final resident = _residentRuntime;
                if (resident == null ||
                    resident.residentModel.value?.modelId == m.id) {
                  await app.runtime.release();
                }
                await app.files.remove(m);
                if (m.isCustom) await db.deleteCustomModel(m.id);
              }
            }),
          ),
          1 =>
            chats.isEmpty
                ? Center(child: Text(strings.emptyHistory))
                : ListView.builder(
                    itemCount: chats.length,
                    itemBuilder: (_, index) {
                      final r = chats[index];
                      return ListTile(
                        title: Text(r.read<String>('title'), maxLines: 2),
                        subtitle: Text(
                          _resolveModel(r.read<String>('model')).label,
                        ),
                        onTap: () => guard(() => open(r.read<int>('id'))),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: strings.viewSystemHealth,
                              icon: const Icon(Icons.monitor_heart_outlined),
                              onPressed: () => _openChatHealth(
                                r.read<int>('id'),
                                r.read<String>('title'),
                              ),
                            ),
                            PopupMenuButton<String>(
                              onSelected: (a) => guard(() => manage(r, a)),
                              itemBuilder: (_) => [
                                for (final a in ['rename', 'delete'])
                                  PopupMenuItem(
                                    value: a,
                                    child: Text(
                                      a == 'rename'
                                          ? strings.rename
                                          : strings.delete,
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          _ => Column(
            children: [
              ListTile(
                dense: true,
                leading: Icon(
                  model.isProprietary ? Icons.shield_outlined : Icons.memory,
                ),
                title: Text(model.label),
                trailing: PopupMenuButton<ChatModel>(
                  tooltip: strings.switchEngine,
                  enabled: !locked && installed.isNotEmpty,
                  onSelected: (selected) => guard(() => newChat(selected)),
                  itemBuilder: (_) => [
                    for (final candidate in installed)
                      PopupMenuItem(
                        value: candidate,
                        child: Text(
                          '${candidate.engine.label} · ${candidate.label}',
                        ),
                      ),
                  ],
                ),
                subtitle: Text(_modalitySubtitle()),
              ),
              if (app.files.ready(model)) _quickControlBar(locked),
              Expanded(
                child: turns.isEmpty
                    ? Center(
                        child: Text(
                          strings.emptyChat,
                          style: const TextStyle(fontSize: 22),
                        ),
                      )
                    : SelectionArea(
                        child: ListView.builder(
                          controller: scroll,
                          padding: const EdgeInsets.all(16),
                          itemCount: turns.length,
                          itemBuilder: (_, i) {
                            final r = turns[i], last = i == turns.length - 1;
                            final attemptId = r.read<int>('attempt');
                            final image = r.readNullable<String>('image');
                            final audio = r.readNullable<String>('audio');
                            final state = r.read<String>('status');
                            final errorDetail = r.readNullable<String>(
                              'error_detail',
                            );
                            final question = r.read<String>('question');
                            final answer = r.read<String>('answer');
                            final dpr = MediaQuery.devicePixelRatioOf(context);
                            final bubbleCacheHeight = math.max(
                              1,
                              (120 * dpr).round(),
                            );
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (i == 0 ||
                                    turns[i - 1].read<int>('id') !=
                                        r.read<int>('id')) ...[
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: Card(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .secondaryContainer,
                                      child: Padding(
                                        padding: const EdgeInsets.all(12),
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.end,
                                          children: [
                                            if (image != null)
                                              Image.file(
                                                File(image),
                                                height: 120,
                                                cacheHeight: bubbleCacheHeight,
                                                errorBuilder: (_, _, _) => Text(
                                                  strings.imageUnavailable,
                                                ),
                                              ),
                                            if (audio != null)
                                              ActionChip(
                                                avatar: const Icon(
                                                  Icons.play_arrow,
                                                  size: 16,
                                                ),
                                                label: Text(strings.playAudio),
                                                onPressed: () async {
                                                  try {
                                                    await speech.playFile(
                                                      audio,
                                                    );
                                                  } catch (e) {
                                                    notice(e);
                                                  }
                                                },
                                              ),
                                            FormattedMessageText(
                                              question,
                                              selectable: false,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          tooltip: strings.copyFormatted,
                                          icon: const Icon(
                                            Icons.copy_outlined,
                                            size: 16,
                                          ),
                                          onPressed: () => _copyMessage(
                                            question,
                                            asRaw: false,
                                          ),
                                        ),
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          tooltip: strings.copyRaw,
                                          icon: const Icon(
                                            Icons.code_outlined,
                                            size: 16,
                                          ),
                                          onPressed: () => _copyMessage(
                                            question,
                                            asRaw: true,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 10,
                                  ),
                                  child: state == 'generating'
                                      ? ListenableBuilder(
                                          listenable: Listenable.merge([
                                            generation,
                                            if (_residentRuntime
                                                case final resident?)
                                              resident.residentModel,
                                          ]),
                                          builder: (_, _) => live.isEmpty
                                              ? Text(status)
                                              : FormattedMessageText(
                                                  live,
                                                  selectable: false,
                                                ),
                                        )
                                      : FormattedMessageText(
                                          answer,
                                          selectable: false,
                                        ),
                                ),
                                if (state == 'complete' && answer.isNotEmpty)
                                  Wrap(
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      ListenableBuilder(
                                        listenable: speech,
                                        builder: (_, _) {
                                          final speakingThis =
                                              speech.speaking &&
                                              (_speakingAttemptId == null ||
                                                  _speakingAttemptId ==
                                                      attemptId);
                                          return IconButton(
                                            visualDensity:
                                                VisualDensity.compact,
                                            tooltip: speakingThis
                                                ? strings.stopSpeaking
                                                : strings.speakReply,
                                            icon: Icon(
                                              speakingThis
                                                  ? Icons.stop_circle_outlined
                                                  : Icons.volume_up_outlined,
                                              size: 18,
                                            ),
                                            onPressed: () async {
                                              try {
                                                if (speakingThis) {
                                                  _speakingAttemptId = null;
                                                  await speech.stopSpeaking();
                                                } else {
                                                  _speakingAttemptId =
                                                      attemptId;
                                                  await speech.speak(
                                                    formattedPlainText(answer),
                                                    localeTag: localeTag,
                                                  );
                                                }
                                              } catch (e) {
                                                _speakingAttemptId = null;
                                                notice(e);
                                              }
                                            },
                                          );
                                        },
                                      ),
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip: strings.copyFormatted,
                                        icon: const Icon(
                                          Icons.copy_outlined,
                                          size: 18,
                                        ),
                                        onPressed: () => _copyMessage(
                                          answer,
                                          asRaw: false,
                                        ),
                                      ),
                                      IconButton(
                                        visualDensity: VisualDensity.compact,
                                        tooltip: strings.copyRaw,
                                        icon: const Icon(
                                          Icons.code_outlined,
                                          size: 18,
                                        ),
                                        onPressed: () => _copyMessage(
                                          answer,
                                          asRaw: true,
                                        ),
                                      ),
                                      ?_telemetryPill(r),
                                    ],
                                  ),
                                if (state != 'complete' &&
                                    state != 'generating')
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(switch (state) {
                                        'stopped' => strings.stopped,
                                        'interrupted' => strings.interrupted,
                                        _ => localizedProblem(
                                          strings,
                                          Problem.fromCode(
                                            r.readNullable<String>('error'),
                                          ),
                                          model: model.label,
                                          generating: true,
                                        ),
                                      }),
                                      if (errorDetail != null &&
                                          errorDetail.isNotEmpty)
                                        Text(
                                          errorDetail,
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodySmall
                                              ?.copyWith(
                                                color: Theme.of(
                                                  context,
                                                ).colorScheme.error,
                                              ),
                                        ),
                                    ],
                                  ),
                                if (last && !busy && state != 'complete')
                                  TextButton(
                                    onPressed:
                                        locked || !app.files.ready(model)
                                        ? null
                                        : () => send(r),
                                    child: Text(strings.retry),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
              ),
              ListenableBuilder(
                listenable: speech,
                builder: (_, _) {
                  if (!speech.recording && !speech.dictating) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 4,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.mic, color: Colors.red, size: 18),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                speech.dictating
                                    ? strings.listening
                                    : strings.recordingAudio,
                              ),
                            ),
                            TextButton(
                              onPressed: () => guard(
                                () => speech.dictating
                                    ? toggleDictation()
                                    : toggleDirectAudioRecord(),
                              ),
                              child: Text(strings.stop),
                            ),
                          ],
                        ),
                        LinearProgressIndicator(
                          value: speech.level > 0 ? speech.level : null,
                        ),
                      ],
                    ),
                  );
                },
              ),
              if (attachment != null)
                ListTile(
                  leading: Image.file(
                    attachment!,
                    width: 48,
                    cacheWidth: math.max(
                      1,
                      (48 * MediaQuery.devicePixelRatioOf(context)).round(),
                    ),
                  ),
                  title: Text(strings.imageAttached),
                  trailing: IconButton(
                    tooltip: strings.removeImage,
                    onPressed: () => guard(() async {
                      final f = attachment;
                      attachment = null;
                      if (f != null && await f.exists()) await f.delete();
                    }),
                    icon: const Icon(Icons.close),
                  ),
                ),
              if (audioAttachment != null)
                ListTile(
                  leading: IconButton(
                    tooltip: strings.playAudio,
                    icon: const Icon(Icons.play_circle_outline),
                    onPressed: () async {
                      try {
                        await speech.playFile(audioAttachment!.path);
                      } catch (e) {
                        notice(e);
                      }
                    },
                  ),
                  title: Text(strings.audioAttached),
                  trailing: IconButton(
                    tooltip: strings.removeAudio,
                    onPressed: () => guard(() async {
                      final f = audioAttachment;
                      audioAttachment = null;
                      if (f != null && await f.exists()) await f.delete();
                    }),
                    icon: const Icon(Icons.close),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(10),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: strings.attachImage,
                      onPressed: locked || !app.files.vision(model)
                          ? null
                          : () => guard(() => photo()),
                      icon: const Icon(Icons.add_photo_alternate_outlined),
                    ),
                    ListenableBuilder(
                      listenable: speech,
                      builder: (_, _) {
                        final activeMic = speech.recording || speech.dictating;
                        if (activeMic) {
                          return IconButton(
                            tooltip: strings.stopListening,
                            color: Colors.red,
                            onPressed: () => guard(
                              () => speech.dictating
                                  ? toggleDictation()
                                  : toggleDirectAudioRecord(),
                            ),
                            icon: const Icon(Icons.mic),
                          );
                        }
                        if (app.files.audio(model)) {
                          return PopupMenuButton<String>(
                            tooltip: strings.recordDirectAudio,
                            enabled: !locked,
                            icon: const Icon(Icons.mic_none_outlined),
                            onSelected: (choice) => guard(() async {
                              if (choice == 'record') {
                                await toggleDirectAudioRecord();
                              } else if (choice == 'dictate') {
                                await toggleDictation();
                              } else if (choice == 'wav') {
                                await attachAudioFile();
                              } else if (choice == 'camera') {
                                await photo(camera: true);
                              }
                            }),
                            itemBuilder: (_) => [
                              PopupMenuItem(
                                value: 'record',
                                child: Text(strings.recordDirectAudio),
                              ),
                              PopupMenuItem(
                                value: 'dictate',
                                child: Text(strings.dictateSpeech),
                              ),
                              PopupMenuItem(
                                value: 'wav',
                                child: Text(strings.attachAudio),
                              ),
                              if (app.files.vision(model))
                                PopupMenuItem(
                                  value: 'camera',
                                  child: Text(strings.takePhoto),
                                ),
                            ],
                          );
                        }
                        return IconButton(
                          tooltip: strings.dictateSpeech,
                          onPressed: locked
                              ? null
                              : () => guard(toggleDictation),
                          icon: const Icon(Icons.mic_none_outlined),
                        );
                      },
                    ),
                    Expanded(
                      child: TextField(
                        controller: draft,
                        enabled: !busy,
                        minLines: 1,
                        maxLines: 4,
                        decoration: InputDecoration(
                          hintText: strings.messageHint,
                          border: const OutlineInputBorder(),
                        ),
                      ),
                    ),
                    IconButton.filled(
                      tooltip: busy ? strings.stop : strings.send,
                      onPressed: busy
                          ? (stopping ? null : stop)
                          : (locked || !app.files.ready(model)
                                ? null
                                : () => send()),
                      icon: Icon(busy ? Icons.stop : Icons.arrow_upward),
                    ),
                  ],
                ),
              ),
            ],
          ),
        },
      ),
      bottomNavigationBar: ListenableBuilder(
        listenable: app.files,
        builder: (context, _) {
          final qCount = app.files.downloadQueue.length;
          return NavigationBar(
            selectedIndex: tab,
            onDestinationSelected: (i) {
              if (!busy && !working && !app.files.isImporting) {
                setState(() => tab = i);
              }
            },
            destinations: [
              NavigationDestination(
                icon: const Icon(Icons.chat_bubble_outline),
                label: strings.chatTab,
              ),
              NavigationDestination(
                icon: const Icon(Icons.history),
                label: strings.historyTab,
              ),
              NavigationDestination(
                icon: qCount > 0
                    ? Badge(
                        label: Text('$qCount'),
                        child: const Icon(Icons.layers_outlined),
                      )
                    : const Icon(Icons.layers_outlined),
                label: strings.modelsTab,
              ),
            ],
          );
        },
      ),
    );
  }
}
