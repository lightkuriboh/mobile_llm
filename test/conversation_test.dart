import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/application/conversation.dart';
import 'package:mobile_llm_app/data/catalog.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/inference/runtime.dart';

class ControlledRuntime implements ChatRuntime {
  final responses = StreamController<String>();
  final started = Completer<void>();
  List<Exchange>? history;
  @override
  Stream<String> answer(
    ChatModel model,
    Profile profile,
    List<Exchange> history,
    String text,
    String? image, {
    String? audio,
  }) {
    this.history = history;
    started.complete();
    return responses.stream;
  }

  @override
  Future<void> stop() async {
    responses.add('late');
    await responses.close();
  }

  @override
  Future<void> release() async {}
}

void main() {
  test('Stop and a duplicate send leave exactly one partial attempt', () async {
    final db = ChatStore(NativeDatabase.memory());
    addTearDown(db.close);
    final runtime = ControlledRuntime(), model = catalog.first;
    final controller = ConversationController(db, runtime);
    int? id;
    Future<void> send() => controller.send(
      chat: id,
      model: model,
      profile: const Profile(),
      question: 'Describe',
      image: 'image.png',
      onSaved: (value) async {
        id = value;
      },
    );
    final pending = send();
    await runtime.started.future;
    await send();
    final received = Completer<void>();
    controller.addListener(() {
      if (controller.live == 'first' && !received.isCompleted) {
        received.complete();
      }
    });
    runtime.responses.add('first');
    await received.future;
    await controller.stop();
    await pending;
    final row = (await db.turns(id!)).single;
    expect(row.read<String>('status'), 'stopped');
    expect(row.read<String>('answer'), 'first');
  });
  test('cold open marks a streaming attempt interrupted and replays completed images', () async {
    final dir = await Directory.systemTemp.createTemp('chat-store-test');
    final file = File('${dir.path}/test.sqlite');
    var db = ChatStore(NativeDatabase(file));
    final first = await db.begin(
      null,
      'e2bQ2',
      const Profile(),
      'Describe',
      'photo.png',
    );
    await db.checkpoint(first.$2, 'Blue square', 'complete');
    await db.begin(first.$1, 'e2bQ2', const Profile(), 'Unfinished', null);
    await db.close();
    db = ChatStore(NativeDatabase(file));
    addTearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });
    expect(
      (await db.turns(first.$1)).last.read<String>('status'),
      'interrupted',
    );
    final rt = ControlledRuntime();
    final send = ConversationController(db, rt).send(
      chat: first.$1,
      model: catalog.first,
      profile: const Profile(),
      question: 'Color?',
      image: null,
      onSaved: (_) async {},
    );
    await rt.started.future;
    expect(rt.history!.single, (
      question: 'Describe',
      image: 'photo.png',
      audio: null,
      answer: 'Blue square',
    ));
    rt.responses.add('Blue');
    await rt.responses.close();
    await send;
  });
}
