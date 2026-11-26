import 'dart:convert';

import 'package:characters/characters.dart';
import 'package:drift/drift.dart';

import '../inference/metrics.dart';

class Profile {
  final String prompt, backend;
  final double temperature, topP;
  final int topK, window, output;
  final int? seed;
  final bool speculativeDecoding;
  final String? loraId;
  const Profile({
    this.prompt = 'Answer clearly. Reply in the language the user uses unless asked otherwise. Describe what you can see in attached images.',
    this.temperature = 1,
    this.topP = .95,
    this.topK = 64,
    this.window = 2048,
    this.output = 256,
    this.backend = 'cpu',
    this.seed,
    this.speculativeDecoding = false,
    this.loraId,
  });
  String encode() => jsonEncode({
    'prompt': prompt,
    'temperature': temperature,
    'topP': topP,
    'topK': topK,
    'window': window,
    'output': output,
    'backend': backend,
    'seed': seed,
    'speculativeDecoding': speculativeDecoding,
    if (loraId != null) 'loraId': loraId,
  });
  factory Profile.decode(String raw) {
    final m = jsonDecode(raw);
    return Profile(
      prompt: m['prompt'],
      temperature: (m['temperature'] as num).toDouble(),
      topP: (m['topP'] as num).toDouble(),
      topK: m['topK'],
      window: m['window'],
      output: m['output'],
      backend: m['backend'],
      seed: m['seed'],
      speculativeDecoding: m['speculativeDecoding'] == true,
      loraId: m['loraId'] as String?,
    );
  }
}

class ChatStore extends GeneratedDatabase {
  ChatStore(super.executor, {this.mediaDirectory});

  final String? mediaDirectory;

  String? _storedImage(String? image) {
    final directory = mediaDirectory;
    if (image == null || directory == null) return image;
    // Existing rows may contain an absolute path from an earlier app version.
    return image.split('/').last;
  }

  String? _imagePath(String? image) {
    final directory = mediaDirectory;
    if (image == null || directory == null) return image;
    return '$directory/${image.split('/').last}';
  }

  @override
  int get schemaVersion => 3;
  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (_) async {
      await customStatement(
        'CREATE TABLE profiles(model TEXT PRIMARY KEY, settings TEXT NOT NULL)',
      );
      await customStatement(
        'CREATE TABLE chats(id INTEGER PRIMARY KEY, title TEXT NOT NULL, model TEXT NOT NULL, settings TEXT NOT NULL, updated INTEGER NOT NULL)',
      );
      await customStatement(
        'CREATE TABLE turns(id INTEGER PRIMARY KEY, chat INTEGER NOT NULL REFERENCES chats(id) ON DELETE CASCADE, question TEXT NOT NULL, image TEXT)',
      );
      await customStatement(
        'CREATE TABLE attempts(id INTEGER PRIMARY KEY, turn INTEGER NOT NULL REFERENCES turns(id) ON DELETE CASCADE, answer TEXT NOT NULL DEFAULT \'\', status TEXT NOT NULL, settings TEXT NOT NULL, error TEXT)',
      );
      await customStatement('CREATE INDEX chat_turns ON turns(chat,id)');
      await customStatement('CREATE INDEX turn_attempts ON attempts(turn,id)');
      await _createInferenceRuns();
    },
    onUpgrade: (_, from, to) async {
      if (from < 2) {
        await _createInferenceRuns();
      } else if (from < 3) {
        await customStatement(
          'ALTER TABLE inference_runs ADD COLUMN mtp_requested INTEGER',
        );
      }
    },
    beforeOpen: (_) async {
      await customStatement('PRAGMA foreign_keys = ON');
      await customStatement(
        "UPDATE attempts SET status='interrupted' WHERE status='generating'",
      );
    },
  );
  Future<void> _createInferenceRuns() => customStatement(
    'CREATE TABLE inference_runs('
    'attempt INTEGER PRIMARY KEY REFERENCES attempts(id) ON DELETE CASCADE, '
    'started INTEGER NOT NULL, model TEXT NOT NULL, engine TEXT NOT NULL, '
    'preferred_backend TEXT NOT NULL, backend TEXT, elapsed_ms REAL NOT NULL, '
    'ttft_ms REAL, native_ttft_ms REAL, prefill_ms REAL, tokens_per_second REAL, '
    'input_tokens INTEGER, output_tokens INTEGER, mtp_requested INTEGER)',
  );

  Future<void> finish(
    int attempt,
    String answer,
    String status, {
    String? error,
    InferenceRun? run,
  }) => transaction(() async {
    final changed = await checkpoint(attempt, answer, status, error);
    if (changed == 0 || run == null) return;
    final metrics = run.metrics;
    await customStatement(
      'INSERT INTO inference_runs VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
      [
        attempt,
        run.startedAt.millisecondsSinceEpoch,
        run.model,
        run.engine,
        run.preferredBackend,
        metrics.backend,
        run.elapsedMs,
        run.ttftMs,
        metrics.engineTtftMs,
        metrics.prefillMs,
        metrics.tokensPerSecond,
        metrics.inputTokens,
        metrics.outputTokens,
        switch (run.mtpRequested) {
          true => 1,
          false => 0,
          null => null,
        },
      ],
    );
  });

  Future<List<InferenceRun>> inferenceRuns() async {
    final rows = await customSelect(
      'SELECT r.*, a.status FROM inference_runs r '
      'JOIN attempts a ON r.attempt = a.id ORDER BY r.started DESC, r.attempt DESC',
    ).get();
    return [
      for (final row in rows)
        InferenceRun(
          model: row.read('model'),
          engine: row.read('engine'),
          preferredBackend: row.read('preferred_backend'),
          startedAt: DateTime.fromMillisecondsSinceEpoch(row.read('started')),
          status: row.read('status'),
          elapsedMs: row.read('elapsed_ms'),
          ttftMs: row.readNullable('ttft_ms'),
          mtpRequested: switch (row.readNullable<int>('mtp_requested')) {
            1 => true,
            0 => false,
            _ => null,
          },
          metrics: RuntimeMetrics(
            backend: row.readNullable('backend'),
            engineTtftMs: row.readNullable('native_ttft_ms'),
            prefillMs: row.readNullable('prefill_ms'),
            tokensPerSecond: row.readNullable('tokens_per_second'),
            inputTokens: row.readNullable('input_tokens'),
            outputTokens: row.readNullable('output_tokens'),
          ),
        ),
    ];
  }

  Future<List<QueryRow>> chats() =>
      customSelect('SELECT * FROM chats ORDER BY updated DESC,id DESC').get();
  Future<QueryRow> chatById(int id) => customSelect(
    'SELECT * FROM chats WHERE id=?',
    variables: [Variable(id)],
  ).getSingle();
  Future<List<QueryRow>> turns(int id) async {
    final rows = await customSelect(
      'SELECT t.*, a.id AS attempt,a.answer,a.status,a.error FROM turns t JOIN attempts a ON a.turn=t.id WHERE chat=? ORDER BY t.id,a.id',
      variables: [Variable(id)],
    ).get();
    if (mediaDirectory == null) return rows;
    return [
      for (final row in rows)
        QueryRow({
          ...row.data,
          'image': _imagePath(row.readNullable<String>('image')),
        }, this),
    ];
  }

  Future<Set<String>> referencedImages() async {
    final rows = await customSelect(
      'SELECT DISTINCT image FROM turns WHERE image IS NOT NULL',
    ).get();
    return rows
        .map((row) => _imagePath(row.read<String>('image')))
        .nonNulls
        .toSet();
  }

  Future<Profile?> savedDefaults(String model) async {
    final r = await customSelect(
      'SELECT settings FROM profiles WHERE model=?',
      variables: [Variable(model)],
    ).getSingleOrNull();
    return r == null ? null : Profile.decode(r.read<String>('settings'));
  }

  Future<void> saveDefaults(String model, Profile p) => customStatement(
    'INSERT OR REPLACE INTO profiles VALUES(?,?)',
    [model, p.encode()],
  );
  Future<void> saveSettings(int id, Profile p) => customStatement(
    'UPDATE chats SET settings=? WHERE id=?',
    [p.encode(), id],
  );
  Future<void> rename(int id, String name) =>
      customStatement('UPDATE chats SET title=? WHERE id=?', [name, id]);
  Future<void> deleteChat(int id) =>
      customStatement('DELETE FROM chats WHERE id=?', [id]);
  Future<(int, int)> begin(
    int? chat,
    String model,
    Profile profile,
    String text,
    String? image, {
    int? retryTurn,
  }) => transaction(() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id =
        chat ??
        await customInsert(
          'INSERT INTO chats(title,model,settings,updated) VALUES(?,?,?,?)',
          variables: [
            Variable(text.characters.take(56).toString()),
            Variable(model),
            Variable(profile.encode()),
            Variable(now),
          ],
        );
    await customStatement('UPDATE chats SET updated=? WHERE id=?', [now, id]);
    final turn =
        retryTurn ??
        await customInsert(
          'INSERT INTO turns(chat,question,image) VALUES(?,?,?)',
          variables: [
            Variable(id),
            Variable(text),
            Variable<String>(_storedImage(image)),
          ],
        );
    final attempt = await customInsert(
      "INSERT INTO attempts(turn,status,settings) VALUES(?,'generating',?)",
      variables: [Variable(turn), Variable(profile.encode())],
    );
    return (id, attempt);
  });
  Future<int> checkpoint(
    int id,
    String answer,
    String status, [
    String? error,
  ]) => customUpdate(
    "UPDATE attempts SET answer=?,status=?,error=? WHERE id=? AND status='generating'",
    variables: [
      Variable(answer),
      Variable(status),
      Variable<String>(error),
      Variable(id),
    ],
  );
}
