import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/data/catalog.dart';

void main() {
  test(
    'retry preserves partial answer, profile snapshot and image identity',
    () async {
      final db = ChatStore(NativeDatabase.memory());
      addTearDown(db.close);
      const p = Profile(prompt: 'original');
      final (chat, attempt) = await db.begin(
        null,
        'e2bQ2',
        p,
        'Describe',
        'photo.png',
      );
      await db.checkpoint(attempt, 'partial', 'stopped');
      final id = (await db.turns(chat)).single.read<int>('id');
      final retry = await db.begin(
        chat,
        'e2bQ2',
        p,
        'Describe',
        'photo.png',
        retryTurn: id,
      );
      await db.checkpoint(retry.$2, 'complete answer', 'complete');
      await db.checkpoint(attempt, 'late event', 'generating');
      await db.saveDefaults('e2bQ2', const Profile(prompt: 'new'));
      final rows = await db.turns(chat);
      expect(rows.map((r) => r.read<String>('answer')), [
        'partial',
        'complete answer',
      ]);
      expect(rows.map((r) => r.read<int>('id')).toSet(), {id});
      expect(
        Profile.decode((await db.chats()).single.read<String>('settings'))
            .prompt,
        'original',
      );
      await db.deleteChat(chat);
      expect(await db.turns(chat), isEmpty);
    },
  );
  test('resolves photos against the current app container', () async {
    final db = ChatStore(NativeDatabase.memory(), mediaDirectory: '/new/media');
    addTearDown(db.close);
    final (chat, _) = await db.begin(
      null,
      'e2bQ2',
      const Profile(),
      'Photo',
      '/previous/media/first.png',
    );
    await db.begin(chat, 'e2bQ2', const Profile(), 'Photo again', null);
    await db.customStatement(
      "UPDATE turns SET image='/legacy/media/second.png' WHERE image IS NULL",
    );
    final stored = await db
        .customSelect('SELECT image FROM turns ORDER BY id')
        .get();
    expect(stored.first.read<String>('image'), 'first.png');
    expect((await db.turns(chat)).map((row) => row.read<String>('image')), [
      '/new/media/first.png',
      '/new/media/second.png',
    ]);
    expect(await db.referencedImages(), {
      '/new/media/first.png',
      '/new/media/second.png',
    });
  });
  test('quants share projectors only within a model size', () {
    final gg = catalog
        .where(
          (m) => m.family == ModelFamily.gemma4 && m.format == ModelFormat.gguf,
        )
        .toList();
    expect(gg.length, 6);
    expect(gg[0].projector, gg[1].projector);
    expect(gg[1].projector, gg[2].projector);
    expect(gg[3].projector, gg[4].projector);
    expect(gg[4].projector, gg[5].projector);
    expect(gg[0].projector, isNot(gg[3].projector));
  });
  test('Vietnamese titles keep combining marks and text intact', () async {
    final db = ChatStore(NativeDatabase.memory());
    addTearDown(db.close);
    const accented = 'a\u0302\u0301';
    final prefix = '${'x' * 55}$accented';
    final question = '$prefix là âm tiết có dấu.';
    final (chat, _) = await db.begin(
      null,
      'e2bQ2',
      const Profile(),
      question,
      null,
    );
    expect((await db.chats()).single.read<String>('title'), prefix);
    expect((await db.turns(chat)).single.read<String>('question'), question);
  });
}
