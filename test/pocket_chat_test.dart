import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mobile_llm_app/application/app_problem.dart';
import 'package:mobile_llm_app/data/artifacts.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/runtime.dart';
import 'package:mobile_llm_app/main.dart';
import 'package:mobile_llm_app/ui/language.dart';

class ScriptedRuntime implements ChatRuntime {
  StreamController<String>? pending;
  final questions = <String>[];
  final profiles = <Profile>[];
  final images = <String?>[];
  bool fail = false;
  bool hold = false;
  int releases = 0;

  @override
  Stream<String> answer(
    ChatModel model,
    Profile profile,
    List<Exchange> history,
    String text,
    String? image, {
    String? audio,
  }) {
    questions.add(text);
    profiles.add(profile);
    images.add(image);
    if (fail) return Stream.error(const AppProblem(Problem.promptTooLong));
    if (!hold) return Stream.value('Blue square');
    return (pending = StreamController<String>()).stream;
  }

  @override
  Future<void> stop() async => pending?.close();

  @override
  Future<void> release() async => releases++;
}

class Harness {
  Harness(this.tester);
  final WidgetTester tester;
  late final db = ChatStore(
    NativeDatabase.memory(),
    mediaDirectory: '${root.path}/media',
  );
  final engine = ScriptedRuntime();
  final root = Directory.systemTemp.createTempSync('pocket-test');
  late final files = ArtifactStore(Directory('${root.path}/models'));
  final languages = <AppLanguage>[];
  XFile? selection;

  PocketChat get app => PocketChat(
    db: db,
    files: files,
    root: root,
    runtime: engine,
    initialLanguage: AppLanguage.english,
    pickPhoto: () async => selection,
    saveLanguage: (language) async => languages.add(language),
  );

  Future<void> mount() async {
    tester.view.physicalSize = const Size(800, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await db.close();
      files.dispose();
      root.deleteSync(recursive: true);
    });
    await tester.runAsync(() => tester.pumpWidget(app));
    await settle();
  }

  Future<void> settle() async {
    // File operations and SQLite futures must complete outside the fake clock.
    await tester.runAsync(() async {
      for (var frame = 0; frame < 20; frame++) {
        await Future<void>.delayed(const Duration(milliseconds: 12));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
  }

  Future<void> tap(Finder finder) async {
    await tester.runAsync(() => tester.tap(finder));
    await settle();
  }

  Future<void> label(String name) => tap(find.text(name).last);
  Future<void> icon(String name) => tap(find.byTooltip(name).first);
  Future<void> type(String value) async {
    await tester.enterText(find.byType(EditableText).last, value);
    await tester.pump();
  }

  void installFixtureModel({bool vision = true}) {
    files.root.createSync();
    files.file(catalog.first.weights).createSync();
    if (vision) files.file(catalog.first.projector!).createSync();
  }
}

void main() {
  testWidgets('manages installed LoRA adapters and displays import errors', (
    tester,
  ) async {
    final h = Harness(tester)..installFixtureModel();
    final id = 'a' * 64;
    final path = '${h.files.root.path}/adapters/${catalog.first.id}/$id.gguf';
    final adapter = File(path)..createSync(recursive: true);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ArtifactStore.channel, (call) async {
      if (call.method == 'pick') return 'content://provider/adapter';
      throw PlatformException(code: 'invalidLoraAdapter');
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(ArtifactStore.channel, null);
    });
    await h.mount();
    await h.label('Models');
    await h.tap(find.text('LoRA adapters').first);
    expect(find.text(id.substring(0, 12)), findsOneWidget);
    await h.label('Import adapter');
    expect(
      find.text(
        'Choose a compatible GGUF LoRA adapter that is at most 512 MiB.',
      ),
      findsOneWidget,
    );
    await h.icon('Remove');
    await h.label('Remove');
    expect(adapter.existsSync(), false);
    await h.label('Done');
  });

  testWidgets('opens the recorded attempts and groups inference results', (
    tester,
  ) async {
    final h = Harness(tester)..installFixtureModel();
    await h.mount();
    await h.type('Statistics');
    await h.icon('Send');
    await h.icon('Inference statistics');
    expect(find.text('Attempts'), findsOneWidget);
    await h.label(catalog.first.label);
    expect(find.text('Completed'), findsOneWidget);
    expect(find.text('Time to first visible text (ms)'), findsOneWidget);
    await h.label('Attempts');
    await h.label('By engine');
    expect(find.text('llama.cpp'), findsOneWidget);
    expect(find.text('1 completed runs'), findsOneWidget);
    expect(find.text('P95'), findsOneWidget);
  });

  testWidgets(
    'the engine menu selects an installed model and keeps older chats',
    (tester) async {
      final h = Harness(tester)..installFixtureModel();
      h.files.file(qwen3ExecuTorch.weights).createSync();
      h.files.file(qwen3ExecuTorch.tokenizer!).createSync();
      await h.mount();
      await h.type('Gemma');
      await h.icon('Send');
      await h.icon('Switch inference engine');
      await h.label('ExecuTorch · ${qwen3ExecuTorch.label}');
      expect(find.text(qwen3ExecuTorch.label), findsOneWidget);
      expect(find.text('Text only'), findsOneWidget);
      await h.type('Qwen');
      await h.icon('Send');
      final chats = (await tester.runAsync(h.db.chats))!;
      expect(chats.map((row) => row.read<String>('model')).toSet(), {
        qwen3ExecuTorch.id,
        catalog.first.id,
      });
    },
  );

  testWidgets('the text-only Qwen model opens and sends without a projector', (
    tester,
  ) async {
    final h = Harness(tester);
    h.files.root.createSync();
    h.files.file(qwen3.weights).createSync();
    await h.mount();
    expect(find.text(qwen3.label), findsOneWidget);
    expect(find.text('Text only'), findsOneWidget);
    final attach = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.add_photo_alternate_outlined),
    );
    expect(attach.onPressed, isNull);
    await h.type('Xin chào');
    await h.icon('Send');
    expect(h.engine.questions, ['Xin chào']);
    expect(
      (await tester.runAsync(h.db.chats))!.single.read<String>('model'),
      qwen3.id,
    );
  });

  testWidgets('a staged first download can be discarded after reopening', (
    tester,
  ) async {
    final h = Harness(tester);
    h.files.root.createSync();
    final stage = File('${h.files.file(catalog.first.weights).path}.download')
      ..writeAsBytesSync(List.filled(1048576, 0));
    await h.mount();
    expect(find.textContaining('1.00 MiB downloaded'), findsOneWidget);
    expect(find.byTooltip('Resume download'), findsOneWidget);
    await h.icon('Discard download');
    await h.label('Cancel');
    expect(stage.existsSync(), true);
    await h.icon('Discard download');
    await h.label('Discard download');
    expect(stage.existsSync(), false);
    expect(find.byTooltip('Resume download'), findsNothing);
  });

  testWidgets('reopening from History uses the most recently saved settings', (
    tester,
  ) async {
    final h = Harness(tester)..installFixtureModel();
    await h.mount();
    await h.type('First question');
    await h.icon('Send');
    await h.icon('Chat settings');
    await tester.enterText(
      find.byType(TextFormField).first,
      'Hãy trả lời bằng tiếng Việt.',
    );
    await h.label('Save');
    await h.label('History');
    await h.label('First question');
    await h.type('Follow-up question');
    await h.icon('Send');
    expect(h.engine.profiles.last.prompt, 'Hãy trả lời bằng tiếng Việt.');
  });

  testWidgets(
    'first launch shows model management and changes the UI language',
    (tester) async {
      final h = Harness(tester);
      await h.mount();
      expect(find.textContaining('Gemma 4 E2B'), findsWidgets);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(ArtifactStore.channel, (call) async {
        if (call.method == 'pick') {
          throw PlatformException(code: 'invalidWeightFile');
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(ArtifactStore.channel, null),
      );
      await h.icon('Import weights');
      expect(
        find.text('The selected file does not match this model or projector.'),
        findsOneWidget,
      );
      await h.label('History');
      expect(find.text('Your conversations appear here.'), findsOneWidget);
      await h.icon('Language');
      await h.label('Tiếng Việt');
      expect(h.languages, [AppLanguage.vietnamese]);
      expect(
        find.text('Các cuộc trò chuyện của bạn sẽ xuất hiện ở đây.'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'image messages survive restart and are removed when deleting a chat',
    (tester) async {
      final h = Harness(tester)..installFixtureModel();
      h.selection = XFile('test/fixtures/1.png');
      await h.mount();
      expect(find.text('Start a conversation'), findsOneWidget);
      await h.icon('Attach image');
      expect(find.text('Image attached'), findsOneWidget);
      await h.icon('Remove image');
      expect(find.text('Image attached'), findsNothing);
      await h.icon('Attach image');
      await h.icon('Attach image');
      await h.icon('Send');
      expect(h.engine.questions, ['Describe this image.']);
      expect(find.text('Blue square'), findsOneWidget);
      final attachment = File(h.engine.images.single!);
      expect(attachment.existsSync(), true);

      await tester.pumpWidget(const SizedBox());
      final orphan = File('${attachment.parent.path}/orphan.png')..createSync();
      final pendingImport = File('${h.files.root.path}/unused.gguf.import')
        ..createSync();
      await tester.runAsync(() => tester.pumpWidget(h.app));
      await h.settle();
      expect(find.text('Blue square'), findsOneWidget);
      expect(orphan.existsSync(), false);
      expect(pendingImport.existsSync(), false);
      expect(attachment.existsSync(), true);

      await h.icon('Chat settings');
      await h.type('123');
      await h.label('Cancel');
      await h.icon('Chat settings');
      await h.label('Save');
      await h.label('History');
      await h.tap(find.byType(PopupMenuButton<String>));
      await h.label('Rename');
      await h.type('Hình vuông');
      await h.label('Save');
      expect(find.text('Hình vuông'), findsOneWidget);
      await h.tap(find.byType(PopupMenuButton<String>));
      await h.label('Delete');
      await h.label('Remove');
      expect(attachment.existsSync(), false);
      expect(find.text('Your conversations appear here.'), findsOneWidget);
    },
  );

  testWidgets(
    'failed replies can retry, generation can stop, and models can be removed',
    (tester) async {
      final h = Harness(tester)..installFixtureModel(vision: false);
      h.engine.fail = true;
      await h.mount();
      expect(find.textContaining('Text only'), findsOneWidget);
      await h.type('Xin chào');
      await h.icon('Send');
      expect(find.textContaining('exceeds the context limit'), findsOneWidget);
      h.engine.fail = false;
      h.engine.hold = true;
      await h.label('Retry');
      expect(find.text('Opening model…'), findsOneWidget);
      h.engine.pending!.add('Xin');
      await h.settle();
      await h.icon('Stop');
      expect(find.text('Stopped'), findsOneWidget);
      expect(h.engine.questions, ['Xin chào', 'Xin chào']);
      await h.label('Models');
      await h.icon('Remove model');
      await h.label('Remove');
      expect(h.engine.releases, 1);
      expect(h.files.has(catalog.first.weights), false);
      await h.label('History');
      await h.label('Xin chào');
      expect(find.text('Model requires installation'), findsOneWidget);
    },
  );
  testWidgets(
    'model defaults apply to new chats and a pending import can be cancelled',
    (tester) async {
      final h = Harness(tester)..installFixtureModel();
      await h.mount();
      await h.label('Models');
      await h.tap(find.text('Defaults').first);
      await tester.enterText(
        find.byType(EditableText).first,
        'Hãy trả lời bằng tiếng Việt.',
      );
      await h.label('Save');
      expect(
        (await tester.runAsync(() => h.db.savedDefaults(catalog.first.id)))
            ?.prompt,
        'Hãy trả lời bằng tiếng Việt.',
      );
      await h.tap(find.text('New chat').first);
      await h.icon('Chat settings');
      expect(find.text('Hãy trả lời bằng tiếng Việt.'), findsOneWidget);
      await h.label('Cancel');

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final picking = Completer<String?>();
      messenger.setMockMethodCallHandler(
        ArtifactStore.channel,
        (call) async => switch (call.method) {
          'space' => 1,
          _ => null,
        },
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(ArtifactStore.channel, null),
      );
      await h.label('Models');
      await h.icon('Download weights');
      expect(
        find.text('Not enough free storage for this file.'),
        findsOneWidget,
      );
      messenger.setMockMethodCallHandler(ArtifactStore.channel, (call) async {
        if (call.method == 'pick') return picking.future;
        if (call.method == 'cancel') picking.complete(null);
        return null;
      });
      await tester.runAsync(
        () => tester.tap(find.byTooltip('Import weights').first),
      );
      // The progress indicator is active until the picker returns.
      for (var frame = 0; frame < 6; frame++) {
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 6));
          await tester.pump();
        });
      }
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await h.label('Cancel transfer');
      expect(h.files.current, isNull);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    },
  );
}
