import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/context/request_context_assembler.dart';
import 'package:jingyu_host/src/ai/context/request_time_snapshot.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/stateless_owner_chat.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/voice/call_brain.dart';
import 'package:test/test.dart';

const _owner = 'owner';
const _dm = 'dm-ai-owner';
final _ai = AiId.parse('profile');

const _migrations = <Migration>[
  ...allMigrations,
  ...accountsMigrations,
  aiIdentityMigration,
  privateConversationMigration,
  ...modelsMigrations,
  bindingMigration,
  ...usageMigrations,
  budgetTimezoneMigration,
  ...personaMigrations,
  ownerAiDirectMigration,
  friendshipMigration,
  ...messagesMigrations,
];

final class _Fixture {
  _Fixture(this.db, this.cipher, this.clock);
  final SqliteDatabase db;
  final AesGcmColumnCipher cipher;
  final FakeClock clock;
  final List<List<ChatTurn>> calls = <List<ChatTurn>>[];

  StatelessOwnerChat chat() => StatelessOwnerChat(
    db: db,
    cipher: cipher,
    clock: clock,
    chat:
        ({
          required ownerId,
          required ai,
          required turns,
          required requestId,
          required layer,
          required context,
          maxTokens,
          expectedProviderId,
          expectedModel,
        }) async {
          calls.add(List<ChatTurn>.from(turns));
          return Ok(
            ChatCompletion(
              text: '好的',
              inputTokens: 3,
              outputTokens: 2,
              totalTokens: 5,
            ),
          );
        },
  );

  static Future<_Fixture> create() async {
    final directory = await Directory.systemTemp.createTemp('t1-paths-');
    final db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: _migrations,
    );
    final cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    final clock = FakeClock(DateTime.utc(2026, 12, 16, 16));
    for (final owner in [_owner]) {
      await db.execute(
        "INSERT INTO account VALUES (?, 'Owner', 'human', 0, 0, 'h', 0, 0)",
        [owner],
      );
    }
    await db.execute(
      "INSERT INTO account VALUES ('ai', 'AI', 'ai', 0, 0, NULL, 0, 0)",
    );
    await db.execute("INSERT INTO ai_operator VALUES ('ai', 'owner')");
    await db.execute("INSERT INTO ai_profile VALUES ('profile', 'ai')");
    await db.execute(
      "INSERT INTO direct_conversations VALUES ('$_dm', 'ai', 'owner', 0)",
    );
    await db.execute(
      "INSERT INTO providers (owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities) "
      "VALUES ('owner','p1','Provider','https://api.example.com/v1','sealed','sk-***',1,'[\"chat\",\"vision\"]')",
    );
    final bound = await BindingMatrix.forOwner(
      _owner,
      db,
    ).set(_ai, ProviderCapability.chat, providerId: 'p1', model: 'model-1');
    if (bound.isErr) {
      throw StateError('binding fixture failed: ${bound.failureOrNull}');
    }
    final personas = SqlitePersonaService.forOwner(
      ownerId: _owner,
      actorAccountId: _owner,
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final initialized = await personas.initialize(
      _ai,
      initial: PersonaLayers(
        p0: const <String, String>{'identity': 'Nora'},
        p1: const <String, String>{'style': 'warm'},
        p2: const <String, String>{'mood': 'calm'},
      ),
    );
    if (initialized.isErr) {
      throw StateError('persona fixture failed: ${initialized.failureOrNull}');
    }
    final budget = await BudgetConfiguration.forOwner(
      ownerId: _owner,
      db: db,
      clock: clock,
    ).configure(
      _ai,
      UsageBudget(
        dailyTokens: 100,
        layerLimits: {
          for (final layer in BudgetLayer.values)
            layer: layer == BudgetLayer.b2DeepChat ? 100 : 0,
        },
        capabilityLimits: {
          for (final cap in ProviderCapability.values)
            cap: cap == ProviderCapability.chat ? 100 : 0,
        },
      ),
      offsetMinutes: 480,
    );
    if (budget.isErr) {
      throw StateError('budget fixture failed: ${budget.failureOrNull}');
    }
    return _Fixture(db, cipher, clock);
  }

  Future<void> close() async {
    await db.close();
    cipher.dispose();
  }
}

RequestTimeSnapshot _directSnapshot(
  String requestId, {
  DateTime? fixedAtUtc,
  int? cutoff = 42,
  int? auth = 7,
  String? zone = 'Asia/Shanghai',
  int? offset = 480,
}) => RequestTimeSnapshot.create(
  fixedAtUtc: fixedAtUtc ?? DateTime.utc(2026, 12, 16, 16),
  inputs: RequestTimeInputs(
    scope: _dm,
    requestId: requestId,
    ianaZone: zone,
    utcOffsetMinutes: offset,
    historyCutoffSeq: cutoff,
    lastMessageAtUtc: cutoff == null ? null : DateTime.utc(2026, 12, 16, 15, 50),
    lastDeliveredAtUtc: cutoff == null ? null : DateTime.utc(2026, 12, 16, 12, 30),
    authorizationVersion: auth,
    authorizationSource: auth == null ? null : 'owner_ai_direct_grant',
  ),
);

void main() {
  late _Fixture fixture;

  setUp(() async {
    fixture = await _Fixture.create();
  });

  tearDown(() async {
    await fixture.close();
  });

  group('direct path (StatelessOwnerChat)', () {
    test('renders compact history time, dynamic tail and measures prefix hits', () async {
      final chat = fixture.chat();
      final first = _directSnapshot('r-direct-1');
      final firstResult = await chat.chat(
        ownerId: _owner,
        ai: _ai,
        conversationId: _dm,
        requestId: 'r-direct-1',
        system: 'Engine rules.',
        input: '你好',
        expectedProviderId: 'p1',
        expectedModel: 'model-1',
        maxTokens: 64,
        history: const [
          ChatTurn(role: 'user', content: '在吗'),
          ChatTurn(role: 'assistant', content: '在的'),
        ],
        historyTimes: [
          DateTime.utc(2026, 12, 16, 15, 50),
          DateTime.utc(2026, 12, 16, 15, 51),
        ],
        timeSnapshot: first,
      );
      expect(firstResult.isOk, isTrue, reason: firstResult.failureOrNull?.message);
      final turns = fixture.calls.single;
      expect(turns.first.role, 'system');
      expect(turns.first.content, startsWith('Engine rules.'));
      // History turns carry compact local time and keep their user/assistant roles.
      expect(turns[turns.length - 4].content, '[12-16 23:50] 在吗');
      expect(turns[turns.length - 3].content, '[12-16 23:51] 在的');
      // Dynamic tail sits after history and immediately before the live input.
      final tail = turns[turns.length - 2];
      expect(tail.role, 'user');
      expect(tail.content, renderRequestTimeTail(first, channel: RequestChannel.direct));
      expect(tail.content, contains('入口：直聊'));
      expect(tail.content, contains('当前本地时间：2026-12-17 00:00（周四）'));
      expect(tail.content, contains('时区：Asia/Shanghai（IANA，UTC+08:00）'));
      expect(tail.content, contains('历史截止：seq < 42'));
      expect(tail.content, contains('授权版本：owner_ai_direct_grant revision=7'));
      expect(tail.content, contains('地点：未知（未提供，不依据时区推断）'));
      expect(turns.last.content, '你好');
      expect(chat.prefixCache.stats['requests'], 1);
      expect(chat.prefixCache.stats['hits'], 0);
      expect(chat.prefixCache.stats['misses'], 1);

      // A later request with the same stable prefix hits the prefix cache even
      // though the clock and the dynamic tail changed.
      fixture.clock.advance(const Duration(minutes: 10));
      final second = _directSnapshot(
        'r-direct-2',
        fixedAtUtc: DateTime.utc(2026, 12, 16, 16, 10),
      );
      final secondResult = await chat.chat(
        ownerId: _owner,
        ai: _ai,
        conversationId: _dm,
        requestId: 'r-direct-2',
        system: 'Engine rules.',
        input: '还在吗',
        expectedProviderId: 'p1',
        expectedModel: 'model-1',
        maxTokens: 64,
        history: const [
          ChatTurn(role: 'user', content: '在吗'),
          ChatTurn(role: 'assistant', content: '在的'),
        ],
        historyTimes: [
          DateTime.utc(2026, 12, 16, 15, 50),
          DateTime.utc(2026, 12, 16, 15, 51),
        ],
        timeSnapshot: second,
      );
      expect(secondResult.isOk, isTrue);
      final tail2 = fixture.calls.last[fixture.calls.last.length - 2];
      expect(tail2.content, renderRequestTimeTail(second, channel: RequestChannel.direct));
      expect(tail2.content, contains('当前本地时间：2026-12-17 00:10（周四）'));
      expect(chat.prefixCache.stats, {
        'requests': 2,
        'hits': 1,
        'misses': 1,
        'reusedBytes': utf8
            .encode(fixture.calls.first.first.content)
            .length,
      });
    });

    test('legacy snapshot and untimed history are marked unknown, no place guessed', () async {
      final chat = fixture.chat();
      final legacy = _directSnapshot(
        'r-direct-legacy',
        cutoff: null,
        auth: null,
        zone: null,
        offset: null,
      );
      final result = await chat.chat(
        ownerId: _owner,
        ai: _ai,
        conversationId: _dm,
        requestId: 'r-direct-legacy',
        system: 'Engine rules.',
        input: '你好',
        expectedProviderId: 'p1',
        expectedModel: 'model-1',
        maxTokens: 64,
        history: const [
          ChatTurn(role: 'user', content: '旧消息'),
          ChatTurn(role: 'assistant', content: '旧回复'),
        ],
        timeSnapshot: legacy,
      );
      expect(result.isOk, isTrue);
      final turns = fixture.calls.single;
      expect(turns[turns.length - 4].content, '[时间未知] 旧消息');
      expect(turns[turns.length - 3].content, '[时间未知] 旧回复');
      expect(turns[turns.length - 2].content, contains('【当前时间与授权证据｜入口：直聊】'));
      expect(turns[turns.length - 2].content, isNot(contains('[时间未知]')));
      final tail = turns[turns.length - 2].content;
      expect(tail, contains('当前 UTC：2026-12-16T16:00:00.000Z'));
      expect(tail, contains('当前本地时间：未知（缺少时区偏移，不推断）'));
      expect(tail, contains('时区：未知（缺少 IANA 时区与偏移，不推断）'));
      expect(tail, contains('历史截止：未知（旧数据无截止序号）'));
      expect(tail, contains('授权版本：未知（旧数据无授权版本，不推断）'));
      expect(tail, contains('地点：未知（未提供，不依据时区推断）'));
      expect(tail, isNot(contains('上海')));
      expect(tail, isNot(contains('Shanghai')));
      expect(tail, isNot(contains('+08:00')));
    });

    test('without a snapshot the request shape and cache counters stay unchanged', () async {
      final chat = fixture.chat();
      final result = await chat.chat(
        ownerId: _owner,
        ai: _ai,
        conversationId: _dm,
        requestId: 'r-plain',
        system: 'Engine rules.',
        input: '你好',
        expectedProviderId: 'p1',
        expectedModel: 'model-1',
        maxTokens: 64,
        history: const [
          ChatTurn(role: 'user', content: '在吗'),
          ChatTurn(role: 'assistant', content: '在的'),
        ],
      );
      expect(result.isOk, isTrue);
      expect(fixture.calls.single, hasLength(4));
      expect(
        fixture.calls.single.map((turn) => turn.content),
        isNot(contains(contains('【当前时间与授权证据'))),
      );
      expect(chat.prefixCache.stats['requests'], 0);
    });
  });

  group('voice path (StatelessCallBrain)', () {
    test('uses the same snapshot semantics with the voice channel and grant revision', () async {
      await fixture.db.execute(
        "INSERT INTO owner_ai_direct_grants "
        "(owner_account_id,ai_profile_id,ai_account_id,conversation_id,enabled,revision,updated_at) "
        "VALUES ('owner','profile','ai','$_dm',1,5,0)",
      );
      fixture.clock.set(DateTime.utc(2026, 12, 16, 16, 30));
      final chat = fixture.chat();
      final brain = StatelessCallBrain(
        database: fixture.db,
        chat: chat,
        requestTimeClock: RequestTimeClock(clock: fixture.clock),
        authorizationVersionResolver:
            ({
              required ownerAccountId,
              required aiProfileId,
              required conversationId,
            }) async {
              final grant = await fixture.db.transaction(
                (tx) => OwnerAiDirectConsent.resolveInTx(
                  tx,
                  ownerAccountId: ownerAccountId,
                  conversationId: conversationId,
                ),
              );
              if (grant != null &&
                  grant.aiProfileId == aiProfileId &&
                  grant.ownerAccountId == ownerAccountId) {
                return grant.revision;
              }
              return null;
            },
      );
      final reply = await brain.reply(
        ownerAccountId: _owner,
        ai: _ai,
        conversationId: _dm,
        userText: '在吗',
        requestId: 'voice1',
      );
      expect(reply.isOk, isTrue, reason: reply.failureOrNull?.message);
      final turns = fixture.calls.single;
      final expected = RequestTimeSnapshot.create(
        fixedAtUtc: DateTime.utc(2026, 12, 16, 16, 30),
        inputs: const RequestTimeInputs(
          scope: _dm,
          requestId: 'voice1',
          utcOffsetMinutes: 480,
          authorizationVersion: 5,
          authorizationSource: 'owner_ai_direct_grant',
        ),
      );
      final tail = turns[turns.length - 2];
      expect(tail.role, 'user');
      expect(tail.content, renderRequestTimeTail(expected, channel: RequestChannel.voice));
      expect(tail.content, contains('入口：语音'));
      expect(tail.content, contains('当前本地时间：2026-12-17 00:30（周四）'));
      expect(tail.content, contains('时区：未知（旧数据仅有偏移 UTC+08:00，IANA 未知）'));
      expect(tail.content, contains('授权版本：owner_ai_direct_grant revision=5'));
      expect(tail.content, contains('历史截止：未知（旧数据无截止序号）'));
      expect(tail.content, contains('地点：未知（未提供，不依据时区推断）'));
      expect(turns.last.content, '在吗');
      // Same snapshot body as a direct request would render.
      expect(
        tail.content.replaceFirst('入口：语音', '入口：直聊'),
        renderRequestTimeTail(expected, channel: RequestChannel.direct),
      );
    });
  });

  group('proactive path (OwnerModelProactive.composeTurns)', () {
    test('appends the same evidence tail for the proactive channel', () async {
      final messages = SqliteMessageStore(
        database: fixture.db,
        cipher: fixture.cipher,
        clock: fixture.clock,
      );
      final proactive = OwnerModelProactive(
        database: fixture.db,
        messages: messages,
        clock: fixture.clock,
        chat:
            ({
              required ownerId,
              required ai,
              required turns,
              required requestId,
              required layer,
              required context,
              maxTokens,
              expectedProviderId,
              expectedModel,
            }) async => Ok(
              ChatCompletion(
                text: '早安',
                inputTokens: 1,
                outputTokens: 1,
                totalTokens: 2,
              ),
            ),
        requestTimeClock: RequestTimeClock(clock: fixture.clock),
      );
      final fixedAt = DateTime.utc(2026, 12, 16, 16, 30);
      final snapshot = RequestTimeSnapshot.create(
        fixedAtUtc: fixedAt,
        inputs: RequestTimeInputs(
          scope: _dm,
          requestId: 'mp_owner/profile/2026-12-17',
          ianaZone: 'Asia/Shanghai',
          utcOffsetMinutes: 480,
          lastMessageAtUtc: DateTime.utc(2026, 12, 16, 15, 50),
          lastDeliveredAtUtc: DateTime.utc(2026, 12, 16, 12, 30),
          authorizationVersion: 7,
          authorizationSource: 'owner_ai_direct_grant',
        ),
      );
      final selected = await proactive.composeTurns(
        ownerId: _owner,
        ai: _ai,
        now: fixedAt,
        snapshot: snapshot,
      );
      expect(selected.turns, hasLength(2));
      expect(selected.turns.first.role, 'system');
      expect(selected.turns.first.content, contains('给主人发一句简短主动问候'));
      final tail = selected.turns.last;
      expect(tail.role, 'user');
      expect(tail.content, renderRequestTimeTail(snapshot, channel: RequestChannel.proactive));
      expect(tail.content, contains('入口：主动'));
      expect(tail.content, contains('当前本地时间：2026-12-17 00:30（周四）'));
      expect(tail.content, contains('最近消息：40 分钟前（2026-12-16 23:50）'));
      expect(tail.content, contains('上次送达：4 小时前（2026-12-16 20:30）'));
      expect(tail.content, contains('授权版本：owner_ai_direct_grant revision=7'));

      // Without a snapshot the legacy single system turn is byte-identical.
      final legacy = await proactive.composeTurns(
        ownerId: _owner,
        ai: _ai,
        now: fixedAt,
      );
      expect(legacy.turns, hasLength(1));
      expect(legacy.turns.single.role, 'system');
    });
  });
}
