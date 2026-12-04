/// A-08 回归（审计 P0）：主人明确说“别记/别外传”的正文必须**禁止采集**——
/// 不是降级到 T2，也不是 pending 落库。闸门必须在任何校验、计数、加密、
/// 落库、索引与日志之前对可信原文执行；命中即零写入。
///
/// 需求口径：`jingyu_core/memory.dart` 载明的需求方答复（2026-11-13 第 7 条）
/// ——“别记”意味着禁止采集。本文件用真实 SQLite + 真实消息接收链路
/// （OwnerAiDirectIncoming.append → captureAccepted）逐变体验证。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_store.dart';
import 'package:jingyu_host/src/ai/memory/owner_auto_memory.dart';
import 'package:jingyu_host/src/ai/memory/owner_auto_memory_migration.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_authorization.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_incoming.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'opt-owner';
const _ai = 'opt-ai';
const _profile = 'opt-profile';

const _migrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  ownerAiDirectSourceMigration,
  ...socialMigrations,
  friendshipMigration,
  privateConversationMigration,
  ownerAiDirectMigration,
  ...modelsMigrations,
  aiIdentityMigration,
  bindingMigration,
  ...memoryMigrations,
  ownerAutoMemoryMigration,
];

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async {
    await f.close();
    await f.directory.delete(recursive: true);
  });

  test('别记/别外传及其中文变体一律零采集、零索引、零日志', () async {
    await f.prepareEnabled();
    final variants = <String>[
      '别记这个',
      '别记下来',
      '别记录我的密码',
      '别记住这件事',
      '不要记',
      '不要记下来',
      '不要记录',
      '不要记住',
      '不准记录',
      '不许记',
      '禁止记录',
      '别存',
      '不要存这个',
      '别保存',
      '不要保存这个',
      '别外传',
      '不要外传',
      '别往外传',
      '别外泄',
      '不要外泄',
      '别泄露',
      '不要泄露',
      '别告诉别人',
      '不要告诉别人',
      '别跟别人说',
      '不要跟别人说',
      '別記', // 繁体
      '別記錄',
      '不要記錄',
      '別外傳',
      '不要外傳',
      '别 记 这 个', // 空白分隔变体同样不得绕过
    ];
    for (var i = 0; i < variants.length; i++) {
      f.clock.advance(const Duration(seconds: 1));
      final message = await f.accept('opt-$i', variants[i]);
      await f.capture(message);
      expect(
        await f.db.query('SELECT * FROM encrypted_memory'),
        isEmpty,
        reason: '变体被采集：${variants[i]}',
      );
      expect(
        await f.db.query('SELECT * FROM memory_source_messages'),
        isEmpty,
        reason: '变体产生来源索引：${variants[i]}',
      );
    }
    // 除设置审计外，采集路径不得新增任何日志/审计行。
    final audit = jsonEncode(await f.db.query('SELECT * FROM audit_log'));
    for (final variant in variants) {
      expect(audit, isNot(contains(variant)), reason: '日志泄露正文：$variant');
    }
    expect(
      await f.db.query(
        "SELECT * FROM audit_log WHERE action NOT LIKE 'owner_auto_memory.settings'",
      ),
      isEmpty,
    );
  });

  test('记忆指令与禁采同时出现时禁采优先（不是 T0/T1/T2）', () async {
    await f.prepareEnabled();
    final mixed = <String>[
      '记住这个但别外传',
      '别忘了明天的约定，别记下来',
      '以后别记录我的行程',
      '记住我喜欢桂花，不要存',
    ];
    for (var i = 0; i < mixed.length; i++) {
      f.clock.advance(const Duration(seconds: 1));
      final message = await f.accept('mix-$i', mixed[i]);
      await f.capture(message);
    }
    expect(await f.db.query('SELECT * FROM encrypted_memory'), isEmpty);
    expect(await f.db.query('SELECT * FROM memory_source_messages'), isEmpty);
  });

  test('阳性对照：普通记忆指令与日常文本仍按既有规则采集', () async {
    await f.prepareEnabled();
    final t0 = await f.accept('keep-t0', '记住我喜欢桂花');
    await f.capture(t0);
    f.clock.advance(const Duration(seconds: 1));
    final t1 = await f.accept('keep-t1', '我最近睡得很晚');
    await f.capture(t1);
    f.clock.advance(const Duration(seconds: 1));
    final dontForget = await f.accept('keep-t2', '别忘了明天的约定');
    await f.capture(dontForget);

    final rows = await f.db.query(
      'SELECT tier,status FROM encrypted_memory ORDER BY created_at,id',
    );
    expect(rows, hasLength(3));
    expect(rows[0]['tier'], 't0');
    expect(rows[0]['status'], 'active');
    expect(rows[1]['tier'], 't1');
    expect(rows[1]['status'], 'pending');
    expect(rows[2]['tier'], 't0');
    expect(rows[2]['status'], 'active');
  });

  test('MemoryStore.capture 的 opt-out 闸门在真实库上零写入', () async {
    await f.prepareEnabled();
    final store = MemoryStore(
      database: f.db,
      cipher: f.cipher,
      clock: f.clock,
      authorizer: const OwnerPrivateMemoryAuthorization(),
    );
    final result = await store.capture(
      MemoryCandidate(
        owningOperatorId: _owner,
        aiProfileId: _profile,
        sourceAccountId: _owner,
        aboutAccountId: _owner,
        scopeKey: 'private:$_profile:$_owner',
        sourceMessageIds: const ['m1'],
        body: '别记这个',
        overlappingTiers: const [MemoryTier.t0],
        evidence: EvidenceLevel.userStated,
        userOptedOut: true,
      ),
    );
    expect(result.isOk, isTrue);
    expect(result.value, isNull);
    expect(await f.db.query('SELECT * FROM encrypted_memory'), isEmpty);
    expect(await f.db.query('SELECT * FROM memory_source_messages'), isEmpty);
  });
}

final class _Fixture {
  _Fixture(this.directory, this.clock);
  final Directory directory;
  final FakeClock clock;
  final tokens = <String, String>{};
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late OwnerAutoMemory autoMemory;
  late OwnerAiDirectIncoming incoming;
  String? conversationId;

  static Future<_Fixture> create() async {
    final directory = await Directory.systemTemp.createTemp(
      'owner-memory-optout-',
    );
    final clock = FakeClock(DateTime.utc(2026, 1, 1, 9));
    final f = _Fixture(directory, clock);
    f.db = await SqliteDatabase.open(
      '${directory.path}/memory.sqlite',
      migrations: _migrations,
    );
    f.cipher = AesGcmColumnCipher(List.filled(32, 7));
    f.autoMemory = OwnerAutoMemory(
      database: f.db,
      cipher: f.cipher,
      clock: clock,
    );
    f.incoming = OwnerAiDirectIncoming(
      database: f.db,
      messages: SqliteMessageStore(
        database: f.db,
        cipher: f.cipher,
        clock: clock,
      ),
    );

    await f.db.execute("INSERT INTO account VALUES(?,?,'human',?,0,'test-only',0,0)", [
      _owner,
      _owner,
      0,
    ]);
    await f.db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      _ai,
      'Fixture',
    ]);
    await f.db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await f.db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);

    final random = Random.secure();
    String hash(String raw) => sha256.convert(utf8.encode(raw)).toString();
    final token = base64UrlEncode(
      List.generate(16, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
    f.tokens[_owner] = token;
    final now = clock.now();
    final expires = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
    await f.db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
      '$_owner-device',
      _owner,
      'Test device',
      hash(token),
      expires,
      now.millisecondsSinceEpoch,
    ]);
    await f.db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
      '$_owner-device',
      hash('refresh-$token'),
      expires,
    ]);
    return f;
  }

  Future<void> prepareEnabled() async {
    final consent = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).open(ownerId: _owner, aiProfileId: _profile, expectedRevision: 0);
    expect(consent.isOk, isTrue, reason: consent.failureOrNull?.message);
    conversationId = consent.value['conversationId']! as String;

    await db.execute(
      '''
INSERT INTO providers(owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities)
VALUES(?,?,?,?,?,?,?,?)''',
      [
        _owner,
        'provider-a',
        'Synthetic',
        'https://192.0.2.1/v1',
        'encrypted-key',
        'mask',
        1,
        '["chat"]',
      ],
    );
    await db.execute(
      '''
INSERT INTO model_bindings(owner_id,ai_profile_id,capability,provider_id,model)
VALUES(?,?,?,?,?)''',
      [_owner, _profile, 'chat', 'provider-a', 'fixture-model'],
    );

    final settings = await autoMemory.readSettings(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
    );
    expect(settings.isOk, isTrue, reason: settings.failureOrNull?.message);
    final target = settings.value['target']! as Map;
    final enabled = await autoMemory.setEnabled(
      owner: _owner,
      device: '$_owner-device',
      bearer: tokens[_owner]!,
      ai: AiId.parse(_profile),
      expectedRevision: settings.value['revision']! as int,
      enabled: true,
      expectedTargetToken: target['token']! as String,
    );
    expect(enabled.isOk, isTrue, reason: enabled.failureOrNull?.message);
  }

  Future<StoredMessage> accept(String clientId, String text) async {
    final result = await incoming.append(
      conversationId: conversationId!,
      senderId: _owner,
      clientMsgId: clientId,
      kind: MessageKind.text,
      body: {'text': text},
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value.message;
  }

  Future<void> capture(StoredMessage message) =>
      autoMemory.captureAccepted(message);

  Future<void> close() async {
    await db.close();
    cipher.dispose();
  }
}