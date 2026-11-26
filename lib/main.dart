import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show QueryRow;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'data/artifacts.dart';
import 'application/conversation.dart';
import 'application/app_problem.dart';
import 'data/catalog.dart';
import 'data/chat_store.dart';
import 'inference/runtime.dart';
import 'inference/engine_runtime.dart';
import 'ui/inference_stats.dart';
import 'l10n/app_localizations.dart';
import 'ui/language.dart';
import 'ui/localized_problem.dart';
import 'ui/models.dart';
import 'ui/settings.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final root = await getApplicationSupportDirectory();
  if (Platform.isIOS) {
    await ArtifactStore.channel.invokeMethod<void>('prepareStorage');
  }
  final db = ChatStore(
    NativeDatabase.createInBackground(File('${root.path}/chat.sqlite')),
    mediaDirectory: '${root.path}/media',
  );
  final files = ArtifactStore(Directory('${root.path}/models'));
  final preferences = SharedPreferencesAsync();
  const languageKey = 'appLanguage';
  final savedLanguage = await preferences.getString(languageKey);
  runApp(
    PocketChat(
      db: db,
      files: files,
      root: root,
      runtime: createNativeRuntime(files),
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

class PocketChat extends StatefulWidget {
  const PocketChat({
    super.key,
    required this.db,
    required this.files,
    required this.root,
    required this.runtime,
    this.initialLanguage = AppLanguage.device,
    required this.saveLanguage,
    this.pickPhoto = pickGalleryPhoto,
  });
  final ChatStore db;
  final ArtifactStore files;
  final Directory root;
  final ChatRuntime runtime;
  final Future<XFile?> Function() pickPhoto;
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
  final draft = TextEditingController(), scroll = ScrollController();
  var tab = 2, working = false;
  ChatModel model = catalog.first;
  Profile? profile;
  AppLocalizations get strings => AppLocalizations.of(context);
  Profile get factoryProfile => Profile(prompt: strings.defaultPrompt);
  int? chat;
  File? attachment;
  List<QueryRow> chats = [], turns = [];
  late final generation = ConversationController(db, app.runtime);
  bool get busy => generation.busy;
  bool get stopping => generation.stopping;
  String get live => generation.live;
  String get status => stopping
      ? strings.stopping
      : live.isEmpty
      ? strings.openingModel
      : strings.generating;
  void onGeneration() {
    refresh();
    bottom();
  }

  @override
  void initState() {
    super.initState();
    generation.addListener(onGeneration);
    guard(() async {
      // A crash can leave a staged image or a partially copied model import.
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
      } else if (catalog.any((m) => app.files.ready(m))) {
        await newChat(catalog.firstWhere((m) => app.files.ready(m)));
      }
    });
  }

  @override
  void dispose() {
    generation.removeListener(onGeneration);
    generation.dispose();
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
    refresh();
    try {
      await action();
    } catch (e) {
      notice(e);
    } finally {
      working = false;
      refresh();
    }
  }

  Future<void> clearDraft() async {
    draft.clear();
    final f = attachment;
    attachment = null;
    if (f != null && await f.exists()) await f.delete();
  }

  Future<void> newChat(ChatModel selected) async {
    await clearDraft();
    model = selected;
    profile = await db.savedDefaults(model.id);
    chat = null;
    turns = [];
    tab = 0;
    refresh();
  }

  Future<void> open(int id) async {
    final row = await db.chatById(id);
    await clearDraft();
    chat = id;
    model = catalog.firstWhere((m) => m.id == row.read<String>('model'));
    profile = Profile.decode(row.read<String>('settings'));
    turns = await db.turns(chat!);
    tab = 0;
    refresh();
    bottom();
  }

  void bottom() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (scroll.hasClients) scroll.jumpTo(scroll.position.maxScrollExtent);
  });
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
  Future<void> photo() async {
    final x = await app.pickPhoto();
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
        final codec = await descriptor.instantiateCodec();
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
            if (old != null) await old.delete();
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

  Future<void> send([QueryRow? retry]) async {
    if (busy || working) return;
    final image = retry == null
        ? attachment?.path
        : retry.readNullable<String>('image');
    final question =
        retry?.read<String>('question') ??
        (draft.text.trim().isEmpty && image != null
            ? strings.describeImage
            : draft.text.trim());
    if (question.isEmpty) return;
    final snapshot = profile ?? factoryProfile;
    working = true;
    try {
      await generation.send(
        chat: chat,
        model: model,
        profile: snapshot,
        question: question,
        image: image,
        retryTurn: retry?.read<int>('id'),
        onSaved: (id) async {
          chat = id;
          profile = snapshot;
          if (retry == null) {
            attachment = null;
            draft.clear();
          }
          turns = await db.turns(id);
          refresh();
          bottom();
        },
      );
      if (chat != null) turns = await db.turns(chat!);
      chats = await db.chats();
    } catch (e) {
      notice(e);
    } finally {
      working = false;
      refresh();
      bottom();
    }
  }

  Future<void> stop() async {
    try {
      await generation.stop();
    } catch (e) {
      notice(e);
    }
  }

  Future<void> settings() async {
    final defaults = await db.savedDefaults(model.id) ?? factoryProfile;
    final adapters = model.supportsLora
        ? await app.files.adapters(model)
        : null;
    if (!mounted) return;
    final value = await editProfile(
      context,
      profile ?? defaults,
      strings.chatSettings,
      defaults: defaults,
      execuTorch: model.engine == InferenceEngine.execuTorch,
      supportsMtp: model.supportsMtp,
      adapters: adapters,
    );
    if (value != null) {
      if (chat != null) await db.saveSettings(chat!, value);
      profile = value;
    }
  }

  Future<void> manage(QueryRow row, String action) async {
    final id = row.read<int>('id');
    if (action == 'delete') {
      if (!await confirm(strings.removeChat)) return;
      final images = (await db.turns(id))
          .map((r) => r.readNullable<String>('image'))
          .nonNulls
          .toSet();
      await db.deleteChat(id);
      for (final path in images) {
        final f = File(path);
        if (await f.exists()) await f.delete();
      }
      if (chat == id) {
        await newChat(model);
        tab = 1;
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

  @override
  Widget build(BuildContext context) {
    final locked = busy || working || app.files.isBusy;
    final installed = tab == 0
        ? catalog.where(app.files.ready).toList()
        : const <ChatModel>[];
    return Scaffold(
      appBar: AppBar(
        title: Text(
          [strings.appName, strings.historyTab, strings.modelsTab][tab],
        ),
        actions: [
          IconButton(
            tooltip: strings.inferenceStats,
            onPressed: locked
                ? null
                : () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => InferenceStatsView(store: db),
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
            choose: (m) => guard(() => newChat(m)),
            remove: (m) => guard(() async {
              if (await confirm(strings.removeModelConfirm(m.label))) {
                await app.runtime.release();
                await app.files.remove(m);
              }
            }),
          ),
          1 =>
            chats.isEmpty
                ? Center(child: Text(strings.emptyHistory))
                : ListView(
                    children: [
                      for (final r in chats)
                        ListTile(
                          title: Text(r.read<String>('title'), maxLines: 2),
                          subtitle: Text(
                            catalog
                                .firstWhere(
                                  (m) => m.id == r.read<String>('model'),
                                )
                                .label,
                          ),
                          onTap: () => guard(() => open(r.read<int>('id'))),
                          trailing: PopupMenuButton<String>(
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
                        ),
                    ],
                  ),
          _ => Column(
            children: [
              ListTile(
                dense: true,
                leading: const Icon(Icons.memory),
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
                subtitle: Text(
                  app.files.ready(model)
                      ? (app.files.vision(model)
                            ? strings.textAndImages
                            : model.projector == null
                            ? strings.textOnlyModel
                            : strings.textOnly)
                      : strings.modelRequired,
                ),
              ),
              Expanded(
                child: turns.isEmpty
                    ? Center(
                        child: Text(
                          strings.emptyChat,
                          style: const TextStyle(fontSize: 22),
                        ),
                      )
                    : ListView.builder(
                        controller: scroll,
                        padding: const EdgeInsets.all(16),
                        itemCount: turns.length,
                        itemBuilder: (_, i) {
                          final r = turns[i], last = i == turns.length - 1;
                          final image = r.readNullable<String>('image'),
                              state = r.read<String>('status');
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (i == 0 ||
                                  turns[i - 1].read<int>('id') !=
                                      r.read<int>('id'))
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
                                              errorBuilder: (_, _, _) => Text(
                                                strings.imageUnavailable,
                                              ),
                                            ),
                                          Text(r.read<String>('question')),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 12,
                                ),
                                child: SelectableText(
                                  state == 'generating'
                                      ? (live.isEmpty ? status : live)
                                      : r.read<String>('answer'),
                                ),
                              ),
                              if (state != 'complete' && state != 'generating')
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
                              if (last && !busy && state != 'complete')
                                TextButton(
                                  onPressed: () => send(r),
                                  child: Text(strings.retry),
                                ),
                            ],
                          );
                        },
                      ),
              ),
              if (attachment != null)
                ListTile(
                  leading: Image.file(attachment!, width: 48),
                  title: Text(strings.imageAttached),
                  trailing: IconButton(
                    tooltip: strings.removeImage,
                    onPressed: () => guard(() async {
                      await attachment!.delete();
                      attachment = null;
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
                          : () => guard(photo),
                      icon: const Icon(Icons.add_photo_alternate_outlined),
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
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: (i) {
          if (!busy && !working && !app.files.isBusy) {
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
            icon: const Icon(Icons.layers_outlined),
            label: strings.modelsTab,
          ),
        ],
      ),
    );
  }
}
