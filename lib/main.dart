import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show QueryRow;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import 'data/artifacts.dart';
import 'application/conversation.dart';
import 'data/catalog.dart';
import 'data/chat_store.dart';
import 'inference/runtime.dart';
import 'ui/models.dart';
import 'ui/settings.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final root = await getApplicationSupportDirectory();
  final db = ChatStore(
    NativeDatabase.createInBackground(File('${root.path}/chat.sqlite')),
  );
  final files = ArtifactStore(Directory('${root.path}/models'));
  runApp(
    PocketChat(db: db, files: files, root: root, runtime: LocalRuntime(files)),
  );
}

class PocketChat extends StatelessWidget {
  const PocketChat({
    super.key,
    required this.db,
    required this.files,
    required this.root,
    required this.runtime,
  });
  final ChatStore db;
  final ArtifactStore files;
  final Directory root;
  final ChatRuntime runtime;
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'Pocket Chat',
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff315b54)),
      scaffoldBackgroundColor: const Color(0xfff8f9f6),
      useMaterial3: true,
    ),
    home: _Home(this),
  );
}

class _Home extends StatefulWidget {
  const _Home(this.app);
  final PocketChat app;
  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  PocketChat get app => widget.app;
  ChatStore get db => app.db;
  final draft = TextEditingController(), scroll = ScrollController();
  var tab = 2, working = false;
  ChatModel model = catalog.first;
  Profile profile = const Profile();
  int? chat;
  File? attachment;
  List<QueryRow> chats = [], turns = [];
  late final generation = ConversationController(db, app.runtime);
  bool get busy => generation.busy;
  bool get stopping => generation.stopping;
  String get live => generation.live;
  String get status => generation.status;
  void onGeneration() {
    refresh();
    bottom();
  }

  @override
  void initState() {
    super.initState();
    generation.addListener(onGeneration);
    guard(() async {
      // A crash can leave a staged image or a partially copied SAF import.
      final media = Directory('${app.root.path}/media');
      if (await media.exists()) {
        final refs =
            (await db
                    .customSelect(
                      'SELECT DISTINCT image FROM turns WHERE image IS NOT NULL',
                    )
                    .get())
                .map((r) => r.read<String>('image'))
                .toSet();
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
        await open(chats.first);
      } else if (catalog.any((m) => app.files.has(m.weights))) {
        await newChat(catalog.firstWhere((m) => app.files.has(m.weights)));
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
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message.toString())));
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
    profile = await db.defaults(model.id);
    chat = null;
    turns = [];
    tab = 0;
    refresh();
  }

  Future<void> open(QueryRow row) async {
    await clearDraft();
    chat = row.read<int>('id');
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
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Remove'),
            ),
          ],
        ),
      ) ??
      false;
  Future<void> photo() async {
    final x = await ImagePicker().pickImage(
      source: ImageSource.gallery,
      maxWidth: 1024,
      maxHeight: 1024,
      requestFullMetadata: false,
    );
    if (x == null) return;
    if (await x.length() > 24 * 1024 * 1024) {
      throw StateError('Choose a smaller image');
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      await x.readAsBytes(),
    );
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        if (descriptor.width * descriptor.height > 16000000) {
          throw StateError('Image dimensions are too large');
        }
        final codec = await descriptor.instantiateCodec();
        try {
          final frame = await codec.getNextFrame();
          try {
            final bytes = await frame.image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            if (bytes == null) throw StateError('Unable to read image');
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
    } finally {
      buffer.dispose();
    }
  }

  Future<void> send([QueryRow? retry]) async {
    if (busy || working) return;
    final image = retry?.readNullable<String>('image') ?? attachment?.path;
    final question =
        retry?.read<String>('question') ??
        (draft.text.trim().isEmpty && image != null
            ? 'Describe this image.'
            : draft.text.trim());
    if (question.isEmpty) return;
    working = true;
    try {
      await generation.send(
        chat: chat,
        model: model,
        profile: profile,
        question: question,
        image: image,
        retryTurn: retry?.read<int>('id'),
        onSaved: (id) async {
          chat = id;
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
    final defaults = await db.defaults(model.id);
    if (!mounted) return;
    final value = await editProfile(
      context,
      profile,
      'Chat settings',
      defaults: defaults,
    );
    if (value != null) {
      if (chat != null) await db.saveSettings(chat!, value);
      profile = value;
    }
  }

  Future<void> manage(QueryRow row, String action) async {
    final id = row.read<int>('id');
    if (action == 'delete') {
      if (!await confirm('Remove this conversation?')) return;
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
          title: const Text('Rename conversation'),
          content: TextFormField(
            initialValue: name,
            onChanged: (s) => name = s,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, name.trim()),
              child: const Text('Save'),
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
    final locked = busy || working || app.files.current != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(['Pocket Chat', 'History', 'Models'][tab]),
        actions: [
          if (tab == 0)
            IconButton(
              tooltip: 'Chat settings',
              onPressed: locked ? null : () => guard(settings),
              icon: const Icon(Icons.tune),
            ),
          if (tab != 2)
            IconButton(
              tooltip: 'New conversation',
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
              if (await confirm('Remove ${m.label}?')) {
                await app.runtime.release();
                await app.files.remove(m);
              }
            }),
          ),
          1 =>
            chats.isEmpty
                ? const Center(child: Text('Your conversations appear here.'))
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
                          onTap: () => guard(() => open(r)),
                          trailing: PopupMenuButton<String>(
                            onSelected: (a) => guard(() => manage(r, a)),
                            itemBuilder: (_) => [
                              for (final a in ['rename', 'delete'])
                                PopupMenuItem(
                                  value: a,
                                  child: Text(
                                    a == 'rename' ? 'Rename' : 'Delete',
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
                subtitle: Text(
                  app.files.has(model.weights)
                      ? (app.files.vision(model)
                            ? 'Text and images'
                            : 'Text · projector required for images')
                      : 'Model requires installation',
                ),
              ),
              Expanded(
                child: turns.isEmpty
                    ? const Center(
                        child: Text(
                          'Start a conversation',
                          style: TextStyle(fontSize: 22),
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
                                              errorBuilder: (_, _, _) =>
                                                  const Text(
                                                    'Image unavailable',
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
                                Text(r.readNullable<String>('error') ?? state),
                              if (last && !busy && state != 'complete')
                                TextButton(
                                  onPressed: () => send(r),
                                  child: const Text('Retry'),
                                ),
                            ],
                          );
                        },
                      ),
              ),
              if (attachment != null)
                ListTile(
                  leading: Image.file(attachment!, width: 48),
                  title: const Text('Image attached'),
                  trailing: IconButton(
                    tooltip: 'Remove image',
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
                      tooltip: 'Attach image',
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
                        decoration: const InputDecoration(
                          hintText: 'Message',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                    IconButton.filled(
                      tooltip: busy ? 'Stop' : 'Send',
                      onPressed: busy
                          ? (stopping ? null : stop)
                          : (locked || !app.files.has(model.weights)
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
          if (!busy && !working && app.files.current == null) {
            setState(() => tab = i);
          }
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.chat_bubble_outline),
            label: 'Chat',
          ),
          NavigationDestination(icon: Icon(Icons.history), label: 'History'),
          NavigationDestination(
            icon: Icon(Icons.layers_outlined),
            label: 'Models',
          ),
        ],
      ),
    );
  }
}
