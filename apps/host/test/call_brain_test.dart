// 阶段七：通话文本大脑（StatelessCallBrain）测试。
//
// 真实 SQLite + 本人 AI 人格卡 + chat 能力绑定；模型调用用离线 Fake 端口，
// 不触网、不发声。
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/stateless_owner_chat.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/voice/call_brain.dart';
import 'package:jingyu_host/src/voice/call_media.dart' show buildCallBrain;
import 'package:test/test.dart';

const _migrations = <Migration>[
  ...allMigrations,
  ...accountsMigrations,
  aiIdentityMigration,
  privateConversationMigration,
  ...modelsMigrations,
  bindingMigration,
  ...personaMigrations,
];

const _owner = 'owner';
const _ai = 'profile';
const _dm = 'dm-ai-owner';

final _aiId = AiId.parse(_ai);

class _ChatPort {
  String text = '好的，我在听。';
  String finishReason = 'stop';
  Failure? failure;
  final List<Map<String, Object?>> calls = <Map<String, Object?>>[];

  Future<Result<ChatCompletion>> call({
    required String ownerId,
    required AiId ai,
    required List<ChatTurn> turns,
    required String requestId,
    required BudgetLayer layer,
    required TrustedChatContext context,
    int? maxTokens,
    String? expectedProviderId,
    String? expectedModel,
  }) async {
    calls.add(<String, Object?>{
      'ownerId': ownerId,
      'ai': ai.value,
      'turns': <Map<String, Object?>>[
        for (final turn in turns)
          <String, Object?>{'role': turn.role, 'content': turn.content},
      ],
      'requestId': requestId,
      'layer': layer.name,
      'maxTokens': maxTokens,
      'expectedProviderId': expectedProviderId,
      'expectedModel': expectedModel,
    });
    final failed = failure;
    if (failed != null) return Err<ChatCompletion>(failed);
    return Ok<ChatCompletion>(
      ChatCompletion(
        text: text,
        inputTokens: 7,
        outputTokens: 5,
        totalTokens: 12,
        finishReason: finishReason,
      ),
    );
  }
}

class _Fixture {
  _Fixture._({
    required this.directory,
    required this.db,
    required this.cipher,
    required this.clock,
    required this.chat,
    required this.port,
  });

  final Directory directory;
  final SqliteDatabase db;
  final AesGcmColumnCipher cipher;
  final FakeClock clock;
  final StatelessOwnerChat chat;
  final _ChatPort port;

  static Future<_Fixture> create({
    bool withBinding = true,
    bool withPersona = true,
  }) async {
    final directory = await Directory.systemTemp.createTemp('call-brain-');
    final db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: _migrations,
    );
    final key = List<int>.generate(32, (i) => i);
    final cipher = AesGcmColumnCipher(key);
    final clock = FakeClock(DateTime.utc(2026, 1, 1));
    await db.execute(
      "INSERT INTO account VALUES ('owner','Owner','human',0,0,'h',0,0)",
    );
    await db.execute(
      "INSERT INTO account VALUES ('ai','AI','ai',0,0,NULL,0,0)",
    );
    await db.execute("INSERT INTO ai_operator VALUES ('ai','owner')");
    await db.execute("INSERT INTO ai_profile VALUES ('profile','ai')");
    await db.execute(
      "INSERT INTO direct_conversations VALUES ('$_dm','ai','owner',0)",
    );
    await db.execute(
      "INSERT INTO providers (owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities) "
      "VALUES ('owner','p1','Provider','https://api.example.com/v1','sealed','sk-***',1,'[\"chat\",\"vision\"]')",
    );
    if (withBinding) {
      final bound = await BindingMatrix.forOwner(
        _owner,
        db,
      ).set(_aiId, ProviderCapability.chat, providerId: 'p1', model: 'model-1');
      if (bound.isErr) {
        throw StateError('binding fixture failed: ${bound.failureOrNull}');
      }
    }
    if (withPersona) {
      final personas = SqlitePersonaService.forOwner(
        ownerId: _owner,
        actorAccountId: _owner,
        database: db,
        cipher: cipher,
        clock: clock,
      );
      final initialized = await personas.initialize(
        _aiId,
        initial: PersonaLayers(
          p0: const <String, String>{'身份': '鲸言鲸语的本人 AI'},
          p1: const <String, String>{'喜好': '喜欢咖啡和深夜聊天'},
          p2: const <String, String>{'状态': '平静'},
        ),
      );
      if (initialized.isErr) {
        throw StateError(
          'persona fixture failed: ${initialized.failureOrNull}',
        );
      }
    }
    final port = _ChatPort();
    final chat = StatelessOwnerChat(
      db: db,
      cipher: cipher,
      clock: clock,
      chat: port.call,
    );
    return _Fixture._(
      directory: directory,
      db: db,
      cipher: cipher,
      clock: clock,
      chat: chat,
      port: port,
    );
  }

  StatelessCallBrain brain({int maxReplyChars = 500}) => StatelessCallBrain(
    database: db,
    chat: chat,
    maxReplyChars: maxReplyChars,
  );

  Future<void> close() async {
    await db.close();
    await directory.delete(recursive: true);
  }
}

Future<Result<String>> _reply(StatelessCallBrain brain, {String? userText}) =>
    brain.reply(
      ownerAccountId: _owner,
      ai: _aiId,
      conversationId: _dm,
      userText: userText ?? '今天有点累',
      requestId: 'call_test_1',
    );

void main() {
  late _Fixture f;

  tearDown(() async {
    await f.close();
  });

  test('uses owner chat binding + stored persona and returns bounded reply',
      () async {
    f = await _Fixture.create();
    final result = await _reply(f.brain());
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    expect(result.value, '好的，我在听。');
    final call = f.port.calls.single;
    expect(call['ownerId'], _owner);
    expect(call['ai'], _ai);
    expect(call['expectedProviderId'], 'p1');
    expect(call['expectedModel'], 'model-1');
    expect(call['maxTokens'], 256);
    final turns = (call['turns']! as List).cast<Map<String, Object?>>();
    expect(turns.first['role'], 'system');
    expect(turns.first['content'], contains(defaultCallEngineRules));
    expect(turns.first['content'], contains('Saved persona'));
    expect(turns.last['role'], 'user');
    expect(turns.last['content'], '今天有点累');
  });

  test('vision summary enters only this turn as unverified context', () async {
    f = await _Fixture.create();
    final result = await f.brain().reply(
      ownerAccountId: _owner,
      ai: _aiId,
      conversationId: _dm,
      userText: '你看到了什么',
      visionSummary: '画面里有一杯咖啡。',
      requestId: 'call_vision_1',
    );
    expect(result.isOk, isTrue);
    final turns = (f.port.calls.single['turns']! as List)
        .cast<Map<String, Object?>>();
    expect(turns.last['content'], contains(visionSummaryPrefix));
    expect(turns.last['content'], contains('画面里有一杯咖啡。'));
    expect(turns.last['content'], contains('你看到了什么'));
  });

  test('long model replies are truncated to the bounded TTS length', () async {
    f = await _Fixture.create();
    f.port.text = '好' * 40;
    final result = await _reply(f.brain(maxReplyChars: 10));
    expect(result.isOk, isTrue);
    expect(result.value, '好' * 10);
  });

  test('empty user text is rejected without a model call', () async {
    f = await _Fixture.create();
    final result = await _reply(f.brain(), userText: '   ');
    expect(result.isErr, isTrue);
    expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    expect(f.port.calls, isEmpty);
  });

  test('invalid owner / conversation identifiers fail closed', () async {
    f = await _Fixture.create();
    final badOwner = await f.brain().reply(
      ownerAccountId: 'bad id',
      ai: _aiId,
      conversationId: _dm,
      userText: 'hi',
      requestId: 'call_bad_1',
    );
    expect(badOwner.failureOrNull?.code, FailureCode.invalidArgument);
    final badConversation = await f.brain().reply(
      ownerAccountId: _owner,
      ai: _aiId,
      conversationId: 'bad id',
      userText: 'hi',
      requestId: 'call_bad_2',
    );
    expect(badConversation.failureOrNull?.code, FailureCode.invalidArgument);
    expect(f.port.calls, isEmpty);
  });

  test('missing chat binding surfaces the failure before any model call',
      () async {
    f = await _Fixture.create(withBinding: false);
    final result = await _reply(f.brain());
    expect(result.isErr, isTrue);
    expect(result.failureOrNull?.code, FailureCode.notFound);
    expect(f.port.calls, isEmpty);
  });

  test('missing persona fails honestly (no fabricated reply)', () async {
    f = await _Fixture.create(withPersona: false);
    final result = await _reply(f.brain());
    expect(result.isErr, isTrue);
    expect(result.failureOrNull?.code, FailureCode.notFound);
    expect(f.port.calls, isEmpty);
  });

  test('model failure is propagated without retry or fallback', () async {
    f = await _Fixture.create();
    f.port.failure = const Failure(FailureCode.modelUnavailable, '上游不可用');
    final result = await _reply(f.brain());
    expect(result.isErr, isTrue);
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
    expect(f.port.calls, hasLength(1));
  });

  test('buildCallBrain requires a chat runtime', () async {
    f = await _Fixture.create();
    final absent = buildCallBrain(
      database: f.db,
      cipher: f.cipher,
      clock: f.clock,
      chat: null,
    );
    expect(absent, isNull);
    final present = buildCallBrain(
      database: f.db,
      cipher: f.cipher,
      clock: f.clock,
      chat: f.chat,
    );
    expect(present, isA<StatelessCallBrain>());
  });

  test('model reply that is only whitespace is rejected', () async {
    f = await _Fixture.create();
    f.port.text = '   ';
    final result = await _reply(f.brain());
    expect(result.isErr, isTrue);
    expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
  });

  for (final reason in ['length', 'content_filter', 'tool_calls', 'unknown']) {
    test('$reason terminal is never spoken aloud', () async {
      f = await _Fixture.create();
      f.port.finishReason = reason;
      final result = await _reply(f.brain());
      expect(result.isErr, isTrue);
      expect(result.failureOrNull?.code, FailureCode.modelUnavailable);
      expect(f.port.calls, hasLength(1));
    });
  }
}
