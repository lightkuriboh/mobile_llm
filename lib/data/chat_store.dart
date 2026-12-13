import 'dart:convert';

import 'package:characters/characters.dart';
import 'package:drift/drift.dart';

import '../inference/metrics.dart';
import '../inference/system_health.dart';
import 'catalog.dart';

typedef ChatHealthTurn = ({
  int turnId,
  String question,
  InferenceRun run,
});

class Profile {
  final String prompt, backend;
  final double temperature, topP;
  final int topK, window, output;
  final int? seed;
  final bool speculativeDecoding;
  final String speculativeMode;
  final String? draftModelId;
  final int draftMax;
  final String? loraId;
  final double loraScale;
  final String kvCacheType;
  final bool flashAttention;
  final double dryMultiplier;
  final bool enableThinking;
  final int threads;
  final int batchSize;
  final bool jsonMode;
  final Map<String, double> extraLoras;

  const Profile({
    this.prompt =
        'Answer clearly. Reply in the language the user uses unless asked otherwise. Describe what you can see in attached images.',
    this.temperature = 1,
    this.topP = .95,
    this.topK = 64,
    this.window = 2048,
    this.output = 256,
    this.backend = 'cpu',
    this.seed,
    this.speculativeDecoding = false,
    this.speculativeMode = 'off',
    this.draftModelId,
    this.draftMax = 5,
    this.loraId,
    this.loraScale = 1.0,
    this.kvCacheType = 'f16',
    this.flashAttention = true,
    this.dryMultiplier = 0.0,
    this.enableThinking = false,
    this.threads = 0,
    this.batchSize = 0,
    this.jsonMode = false,
    this.extraLoras = const {},
  });

  /// Combined map of all active LoRA adapters (primary + stacked extra LoRAs)
  /// mapped to their independent scales.
  Map<String, double> get activeLoras => {
    ?loraId: loraScale,
    for (final entry in extraLoras.entries)
      if (entry.key != loraId && entry.key.isNotEmpty) entry.key: entry.value,
  };

  String get effectiveSpeculativeMode =>
      speculativeMode != 'off'
          ? speculativeMode
          : (speculativeDecoding ? 'on' : 'off');

  bool get isSpeculativeActive => effectiveSpeculativeMode != 'off';

  Profile copyWith({
    String? prompt,
    String? backend,
    double? temperature,
    double? topP,
    int? topK,
    int? window,
    int? output,
    int? seed,
    bool clearSeed = false,
    bool? speculativeDecoding,
    String? speculativeMode,
    String? draftModelId,
    bool clearDraftModel = false,
    int? draftMax,
    String? loraId,
    bool clearLora = false,
    double? loraScale,
    String? kvCacheType,
    bool? flashAttention,
    double? dryMultiplier,
    bool? enableThinking,
    int? threads,
    int? batchSize,
    bool? jsonMode,
    Map<String, double>? extraLoras,
  }) => Profile(
    prompt: prompt ?? this.prompt,
    backend: backend ?? this.backend,
    temperature: temperature ?? this.temperature,
    topP: topP ?? this.topP,
    topK: topK ?? this.topK,
    window: window ?? this.window,
    output: output ?? this.output,
    seed: clearSeed ? null : (seed ?? this.seed),
    speculativeDecoding: speculativeDecoding ?? this.speculativeDecoding,
    speculativeMode: speculativeMode ?? this.speculativeMode,
    draftModelId: clearDraftModel ? null : (draftModelId ?? this.draftModelId),
    draftMax: draftMax ?? this.draftMax,
    loraId: clearLora ? null : (loraId ?? this.loraId),
    loraScale: loraScale ?? this.loraScale,
    kvCacheType: kvCacheType ?? this.kvCacheType,
    flashAttention: flashAttention ?? this.flashAttention,
    dryMultiplier: dryMultiplier ?? this.dryMultiplier,
    enableThinking: enableThinking ?? this.enableThinking,
    threads: threads ?? this.threads,
    batchSize: batchSize ?? this.batchSize,
    jsonMode: jsonMode ?? this.jsonMode,
    extraLoras: extraLoras ?? this.extraLoras,
  );

  String encode() => jsonEncode({
    'prompt': prompt,
    'temperature': temperature,
    'topP': topP,
    'topK': topK,
    'window': window,
    'output': output,
    'backend': backend,
    'seed': seed,
    'speculativeDecoding': isSpeculativeActive,
    if (effectiveSpeculativeMode != 'off')
      'speculativeMode': effectiveSpeculativeMode,
    if (draftModelId != null) 'draftModelId': draftModelId,
    if (draftMax != 5) 'draftMax': draftMax,
    if (loraId != null) 'loraId': loraId,
    if (loraScale != 1.0) 'loraScale': loraScale,
    if (kvCacheType != 'f16') 'kvCacheType': kvCacheType,
    if (!flashAttention) 'flashAttention': flashAttention,
    if (dryMultiplier != 0.0) 'dryMultiplier': dryMultiplier,
    if (enableThinking) 'enableThinking': true,
    if (threads > 0) 'threads': threads,
    if (batchSize > 0) 'batchSize': batchSize,
    if (jsonMode) 'jsonMode': true,
    if (extraLoras.isNotEmpty) 'extraLoras': extraLoras,
  });

  factory Profile.decode(String raw) {
    final m = jsonDecode(raw) as Map<String, dynamic>;
    final legacySpec = m['speculativeDecoding'] == true;
    final mode =
        (m['speculativeMode'] as String?) ?? (legacySpec ? 'on' : 'off');
    final rawExtras = m['extraLoras'];
    final extras = <String, double>{
      if (rawExtras is Map)
        for (final e in rawExtras.entries)
          if (e.value is num) e.key.toString(): (e.value as num).toDouble(),
    };
    return Profile(
      prompt: (m['prompt'] as String?) ?? const Profile().prompt,
      temperature: (m['temperature'] as num?)?.toDouble() ?? 1.0,
      topP: (m['topP'] as num?)?.toDouble() ?? 0.95,
      topK: (m['topK'] as num?)?.toInt() ?? 64,
      window: (m['window'] as num?)?.toInt() ?? 2048,
      output: (m['output'] as num?)?.toInt() ?? 256,
      backend: (m['backend'] as String?) ?? 'cpu',
      seed: (m['seed'] as num?)?.toInt(),
      speculativeDecoding: legacySpec || mode != 'off',
      speculativeMode: mode,
      draftModelId: m['draftModelId'] as String?,
      draftMax: ((m['draftMax'] as num?)?.toInt() ?? 5).clamp(1, 16),
      loraId: m['loraId'] as String?,
      loraScale: (m['loraScale'] as num?)?.toDouble() ?? 1.0,
      kvCacheType: (m['kvCacheType'] as String?) ?? 'f16',
      flashAttention: m['flashAttention'] != false,
      dryMultiplier: (m['dryMultiplier'] as num?)?.toDouble() ?? 0.0,
      enableThinking: m['enableThinking'] == true,
      threads: (m['threads'] as num?)?.toInt() ?? 0,
      batchSize: (m['batchSize'] as num?)?.toInt() ?? 0,
      jsonMode: m['jsonMode'] == true,
      extraLoras: extras,
    );
  }
}

class ChatStore extends GeneratedDatabase {
  ChatStore(super.executor, {this.mediaDirectory});

  final String? mediaDirectory;

  String? _safeBasename(String? path) {
    if (path == null) return null;
    final name = path.split('/').last.split('\\').last.trim();
    if (name.isEmpty || name == '.' || name == '..') return null;
    return name;
  }

  String? _storedMedia(String? path) {
    final directory = mediaDirectory;
    if (path == null || directory == null) return path;
    // Existing rows may contain an absolute path from an earlier app version.
    return _safeBasename(path);
  }

  String? _mediaPath(String? path) {
    final directory = mediaDirectory;
    if (path == null || directory == null) return path;
    final name = _safeBasename(path);
    return name == null ? null : '$directory/$name';
  }

  @override
  int get schemaVersion => 6;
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
        'CREATE TABLE turns(id INTEGER PRIMARY KEY, chat INTEGER NOT NULL REFERENCES chats(id) ON DELETE CASCADE, question TEXT NOT NULL, image TEXT, audio TEXT)',
      );
      await customStatement(
        'CREATE TABLE attempts(id INTEGER PRIMARY KEY, turn INTEGER NOT NULL REFERENCES turns(id) ON DELETE CASCADE, answer TEXT NOT NULL DEFAULT \'\', status TEXT NOT NULL, settings TEXT NOT NULL, error TEXT, error_detail TEXT)',
      );
      await customStatement('CREATE INDEX chat_turns ON turns(chat,id)');
      await customStatement('CREATE INDEX turn_attempts ON attempts(turn,id)');
      await _createInferenceRuns();
      await _createCustomModels();
    },
    onUpgrade: (_, from, to) async {
      if (from < 2) {
        await _createInferenceRuns();
      } else if (from < 3) {
        await _addColumnIfMissing(
          'inference_runs',
          'mtp_requested',
          'INTEGER',
        );
      }
      if (from < 4) {
        await _addColumnIfMissing('turns', 'audio', 'TEXT');
        await _addColumnIfMissing('attempts', 'error_detail', 'TEXT');
        await _addColumnIfMissing(
          'inference_runs',
          'speculative_mode',
          'TEXT',
        );
        await _addColumnIfMissing(
          'inference_runs',
          'draft_tokens',
          'INTEGER',
        );
        await _addColumnIfMissing(
          'inference_runs',
          'accepted_draft_tokens',
          'INTEGER',
        );
        await _addColumnIfMissing('inference_runs', 'lora_id', 'TEXT');
        await _addColumnIfMissing(
          'inference_runs',
          'cached_prompt_tokens',
          'INTEGER',
        );
        await _addColumnIfMissing('inference_runs', 'peak_rss_mb', 'REAL');
        await _createCustomModels();
      }
      if (from < 5) {
        await _addColumnIfMissing('inference_runs', 'health_samples', 'TEXT');
      }
      if (from < 6) {
        await _addColumnIfMissing('inference_runs', 'thermal_status', 'TEXT');
        await _addColumnIfMissing('inference_runs', 'battery_temp_c', 'REAL');
        await customStatement(
          'CREATE INDEX IF NOT EXISTS inference_runs_started '
          'ON inference_runs(started DESC, attempt DESC)',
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

  Future<void> _addColumnIfMissing(
    String table,
    String column,
    String definition,
  ) async {
    final cols = await customSelect('PRAGMA table_info($table)').get();
    if (cols.any((row) => row.read<String>('name') == column)) return;
    await customStatement('ALTER TABLE $table ADD COLUMN $column $definition');
  }

  Future<void> _createInferenceRuns() async {
    await customStatement(
      'CREATE TABLE inference_runs('
      'attempt INTEGER PRIMARY KEY REFERENCES attempts(id) ON DELETE CASCADE, '
      'started INTEGER NOT NULL, model TEXT NOT NULL, engine TEXT NOT NULL, '
      'preferred_backend TEXT NOT NULL, backend TEXT, elapsed_ms REAL NOT NULL, '
      'ttft_ms REAL, native_ttft_ms REAL, prefill_ms REAL, tokens_per_second REAL, '
      'input_tokens INTEGER, output_tokens INTEGER, mtp_requested INTEGER, '
      'speculative_mode TEXT, draft_tokens INTEGER, accepted_draft_tokens INTEGER, '
      'lora_id TEXT, cached_prompt_tokens INTEGER, peak_rss_mb REAL, '
      'health_samples TEXT, thermal_status TEXT, battery_temp_c REAL)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS inference_runs_started '
      'ON inference_runs(started DESC, attempt DESC)',
    );
  }

  Future<void> _createCustomModels() => customStatement(
    'CREATE TABLE IF NOT EXISTS custom_models('
    'id TEXT PRIMARY KEY, metadata TEXT NOT NULL, '
    'proprietary INTEGER NOT NULL DEFAULT 0)',
  );

  Future<List<ChatModel>> customModels() async {
    final rows = await customSelect(
      'SELECT metadata FROM custom_models ORDER BY rowid ASC',
    ).get();
    return [
      for (final row in rows)
        ChatModel.fromJson(
          jsonDecode(row.read<String>('metadata')) as Map<String, dynamic>,
        ),
    ];
  }

  Future<void> saveCustomModel(ChatModel model) => customStatement(
    'INSERT OR REPLACE INTO custom_models(id, metadata, proprietary) VALUES(?,?,?)',
    [model.id, jsonEncode(model.toJson()), model.isProprietary ? 1 : 0],
  );

  Future<void> deleteCustomModel(String id) =>
      customStatement('DELETE FROM custom_models WHERE id=?', [id]);

  Future<void> finish(
    int attempt,
    String answer,
    String status, {
    String? error,
    String? errorDetail,
    InferenceRun? run,
  }) => transaction(() async {
    final changed = await checkpoint(
      attempt,
      answer,
      status,
      error,
      errorDetail,
    );
    if (changed == 0 || run == null) return;
    final metrics = run.metrics;
    final encodedHealth = run.healthSamples.isEmpty
        ? null
        : HealthSample.encodeList(run.healthSamples);
    await customStatement(
      'INSERT INTO inference_runs('
      'attempt, started, model, engine, preferred_backend, backend, '
      'elapsed_ms, ttft_ms, native_ttft_ms, prefill_ms, tokens_per_second, '
      'input_tokens, output_tokens, mtp_requested, speculative_mode, '
      'draft_tokens, accepted_draft_tokens, lora_id, cached_prompt_tokens, '
      'peak_rss_mb, health_samples, thermal_status, battery_temp_c) '
      'VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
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
        run.speculativeMode ?? metrics.speculativeMode,
        metrics.draftTokens,
        metrics.acceptedDraftTokens,
        metrics.loraId ?? run.loraId,
        metrics.cachedPromptTokens,
        metrics.peakRssMb,
        encodedHealth,
        metrics.thermalStatus,
        metrics.batteryTempC,
      ],
    );
  });

  InferenceRun _readRunRow(QueryRow row) => InferenceRun(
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
    speculativeMode: row.readNullable('speculative_mode'),
    loraId: row.readNullable('lora_id'),
    metrics: RuntimeMetrics(
      backend: row.readNullable('backend'),
      inputTokens: row.readNullable('input_tokens'),
      cachedPromptTokens: row.readNullable('cached_prompt_tokens'),
      outputTokens: row.readNullable('output_tokens'),
      prefillMs: row.readNullable('prefill_ms'),
      engineTtftMs: row.readNullable('native_ttft_ms'),
      tokensPerSecond: row.readNullable('tokens_per_second'),
      speculativeMode: row.readNullable('speculative_mode'),
      draftTokens: row.readNullable('draft_tokens'),
      acceptedDraftTokens: row.readNullable('accepted_draft_tokens'),
      loraId: row.readNullable('lora_id'),
      peakRssMb: row.readNullable('peak_rss_mb'),
      thermalStatus: row.readNullable('thermal_status'),
      batteryTempC: row.readNullable('battery_temp_c'),
    ),
    healthSamples: row.data.containsKey('health_samples')
        ? HealthSample.decodeList(row.readNullable<String>('health_samples'))
        : const [],
  );

  Future<List<InferenceRun>> inferenceRuns({
    int? limit,
    bool includeHealthSamples = true,
  }) async {
    final columns = includeHealthSamples
        ? 'r.*, a.status'
        : 'r.attempt, r.started, r.model, r.engine, r.preferred_backend, '
              'r.backend, r.elapsed_ms, r.ttft_ms, r.native_ttft_ms, '
              'r.prefill_ms, r.tokens_per_second, r.input_tokens, '
              'r.output_tokens, r.mtp_requested, r.speculative_mode, '
              'r.draft_tokens, r.accepted_draft_tokens, r.lora_id, '
              'r.cached_prompt_tokens, r.peak_rss_mb, r.thermal_status, '
              'r.battery_temp_c, a.status';
    final limitSql = limit != null && limit > 0 ? ' LIMIT $limit' : '';
    final rows = await customSelect(
      'SELECT $columns FROM inference_runs r '
      'JOIN attempts a ON r.attempt = a.id '
      'ORDER BY r.started DESC, r.attempt DESC$limitSql',
    ).get();
    return [for (final row in rows) _readRunRow(row)];
  }

  /// Returns all recorded inference runs (and their system-health time series)
  /// belonging to [chatId], ordered chronologically by turn.
  Future<List<ChatHealthTurn>> chatHealthHistory(int chatId) async {
    final rows = await customSelect(
      'SELECT t.id AS turn_id, t.question, r.*, a.status '
      'FROM turns t '
      'JOIN attempts a ON a.turn = t.id '
      'JOIN inference_runs r ON r.attempt = a.id '
      'WHERE t.chat = ? ORDER BY t.id ASC, a.id ASC',
      variables: [Variable(chatId)],
    ).get();
    return [
      for (final row in rows)
        (
          turnId: row.read<int>('turn_id'),
          question: row.read<String>('question'),
          run: _readRunRow(row),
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
      'SELECT t.*, a.id AS attempt, a.answer, a.status, a.error, a.error_detail, '
      'r.backend AS run_backend, r.tokens_per_second AS run_tps, '
      'r.ttft_ms AS run_ttft_ms, r.cached_prompt_tokens AS run_cached_prompt_tokens, '
      'r.draft_tokens AS run_draft_tokens, r.accepted_draft_tokens AS run_accepted_draft_tokens, '
      'r.peak_rss_mb AS run_peak_rss_mb, r.battery_temp_c AS run_battery_temp_c '
      'FROM turns t JOIN attempts a ON a.turn=t.id '
      'LEFT JOIN inference_runs r ON r.attempt=a.id '
      'WHERE chat=? ORDER BY t.id,a.id',
      variables: [Variable(id)],
    ).get();
    if (mediaDirectory == null) return rows;
    return [
      for (final row in rows)
        QueryRow({
          ...row.data,
          'image': _mediaPath(row.readNullable<String>('image')),
          'audio': _mediaPath(row.readNullable<String>('audio')),
        }, this),
    ];
  }

  Future<Set<String>> referencedImages() async {
    final rows = await customSelect(
      'SELECT image AS path FROM turns WHERE image IS NOT NULL '
      'UNION SELECT audio AS path FROM turns WHERE audio IS NOT NULL',
    ).get();
    return rows
        .map((row) => _mediaPath(row.read<String>('path')))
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
    String? audio,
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
    if (chat != null) {
      await customStatement('UPDATE chats SET updated=? WHERE id=?', [now, id]);
    }
    final turn =
        retryTurn ??
        await customInsert(
          'INSERT INTO turns(chat,question,image,audio) VALUES(?,?,?,?)',
          variables: [
            Variable(id),
            Variable(text),
            Variable<String>(_storedMedia(image)),
            Variable<String>(_storedMedia(audio)),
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
    String? errorDetail,
  ]) => customUpdate(
    "UPDATE attempts SET answer=?,status=?,error=?,error_detail=? WHERE id=? AND status='generating'",
    variables: [
      Variable(answer),
      Variable(status),
      Variable<String>(error),
      Variable<String>(errorDetail),
      Variable(id),
    ],
  );
}
