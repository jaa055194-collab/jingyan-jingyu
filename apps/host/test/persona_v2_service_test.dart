import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/ai/persona/reply_policy.dart';
import 'package:jingyu_host/src/ai/persona/skipped_messages.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

/// W1：人格卡 v2 在加密存储/历史/CAS 中的兼容，以及回不回策略与略过记录服务。
void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqlitePersonaService owner;
  late SqlitePersonaService ai;
  final profile = AiId.parse('profile');

  PersonaLayers legacyLayers() => PersonaLayers(
    p0: {'name': 'Nora', 'role': '伴侣'},
    p1: {'style': 'warm'},
    p2: {'mood': 'calm'},
  );

  PersonaCardV2 v2Block({
    ReplyPolicy policy = ReplyPolicy.judge,
    bool forceAfterSkips = true,
    String habit = '句尾爱用“呀”',
  }) => PersonaCardV2(
    voice: PersonaVoiceV2(
      samples: [
        for (var i = 0; i < 5; i++)
          PersonaVoiceSample.fromJson({'user': '你第$i句', 'ai': '她第$i句'}),
      ],
      habits: [habit],
      avoid: const ['作为一个 AI'],
    ),
    life: PersonaLifeV2(
      routine: '七点起，十一点睡',
      hobbies: [
        PersonaHobby.fromJson({'name': '养多肉', 'unit': '株'}),
      ],
      places: const ['家', '街区'],
      smallThings: const ['楼下的猫又来了'],
    ),
    proactive: PersonaProactiveV2(
      closeness: 4,
      rememberWhen: const ['你考试结束那天'],
    ),
    reply: PersonaReplyV2(policy: policy, forceAfterSkips: forceAfterSkips),
  );

  Future<PersonaCard> initialize({PersonaCardV2? v2}) async {
    final result = await owner.initialize(
      profile,
      initial: PersonaLayers(
        p0: legacyLayers().p0,
        p1: legacyLayers().p1,
        p2: legacyLayers().p2,
        v2: v2,
      ),
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('persona-v2-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        aiIdentityMigration,
        ...personaMigrations,
      ],
    );
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i + 1));
    clock = FakeClock(DateTime.utc(2026, 11, 30, 8));
    for (final id in ['owner', 'other', 'ai']) {
      await db.execute("INSERT INTO account VALUES(?,?,?,0,0,?,0,0)", [
        id,
        id,
        id == 'ai' ? 'ai' : 'human',
        id == 'ai' ? null : 'fixture',
      ]);
    }
    for (final id in ['other_ai']) {
      await db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
        id,
        id,
      ]);
    }
    await db.execute("INSERT INTO ai_operator VALUES('ai','owner')");
    await db.execute("INSERT INTO ai_operator VALUES('other_ai','other')");
    await db.execute("INSERT INTO ai_profile VALUES('profile','ai')");
    await db.execute(
      "INSERT INTO ai_profile VALUES('other_profile','other_ai')",
    );
    owner = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'owner',
      database: db,
      cipher: cipher,
      clock: clock,
    );
    ai = SqlitePersonaService.forOwner(
      ownerId: 'owner',
      actorAccountId: 'ai',
      database: db,
      cipher: cipher,
      clock: clock,
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  group('人格卡 v2 存储/历史/CAS', () {
    test('初始化带 v2：加密卡 JSON 顶层 v2，当前卡与历史都可读回', () async {
      final card = await initialize(v2: v2Block());
      expect(card.version, 1);
      expect(card.v2, isNotNull);
      expect(card.layers.v2!.voice!.samples, hasLength(5));
      expect(card.layers.v2!.reply.policy, ReplyPolicy.judge);
      final current = (await owner.current(profile)).value;
      expect(current.layers.v2!.life!.hobbies.single.unit, '株');
      expect(current.layers.toJson().keys, ['p0', 'p1', 'p2', 'v2']);
      final changes = (await owner.history(profile)).value;
      expect(changes.single.after.v2!.proactive!.closeness, 4);
    });

    test('旧卡（无 v2）照常读取，导出仍是三键', () async {
      final card = await initialize();
      expect(card.v2, isNull);
      final current = (await owner.current(profile)).value;
      expect(current.layers.v2, isNull);
      expect(current.layers.toJson().keys, ['p0', 'p1', 'p2']);
      // 旧卡仍可编辑 p 层并保持无 v2。
      final edit = await owner.edit(
        profile,
        PersonaDiff(p1: {'style': 'concise'}),
        expectedVersion: 1,
        reason: 'legacy edit',
      );
      expect(edit.isOk, isTrue);
      expect((await owner.current(profile)).value.v2, isNull);
    });

    test('editV2 走 CAS 并写 edit 历史；回滚恢复到旧 v2 快照', () async {
      await initialize(v2: v2Block());
      final next = v2Block(policy: ReplyPolicy.always, habit: '句尾爱用“啦”');
      final changed = await owner.editV2(
        profile,
        next,
        expectedVersion: 1,
        reason: '人格卡 v2 编辑',
      );
      expect(changed.isOk, isTrue, reason: '${changed.failureOrNull}');
      expect(changed.value.kind, PersonaChangeKind.edit);
      expect(changed.value.version, 2);
      final current = (await owner.current(profile)).value;
      expect(current.layers.v2!.reply.policy, ReplyPolicy.always);
      // Stale revision conflicts.
      final stale = await owner.editV2(
        profile,
        v2Block(),
        expectedVersion: 1,
        reason: 'stale',
      );
      expect(stale.failureOrNull?.code, FailureCode.conflict);
      // Same content conflicts instead of appending a no-op version.
      final same = await owner.editV2(
        profile,
        next,
        expectedVersion: 2,
        reason: 'noop',
      );
      expect(same.failureOrNull?.code, FailureCode.conflict);
      // Revert the edit: the v2 block returns to the version-1 snapshot.
      final reverted = await owner.revert(
        profile,
        changed.value.id,
        expectedVersion: 2,
        reason: '回滚人格卡 v2',
      );
      expect(reverted.isOk, isTrue, reason: '${reverted.failureOrNull}');
      final restored = (await owner.current(profile)).value;
      expect(restored.layers.v2!.reply.policy, ReplyPolicy.judge);
      expect(restored.layers.v2!.voice!.habits, ['句尾爱用“呀”']);
    });

    test('PATCH diff 可整块写入/移除 v2，且 history diff 可解析', () async {
      await initialize();
      final added = await owner.edit(
        profile,
        PersonaDiff(v2: v2Block(), replaceV2: true),
        expectedVersion: 1,
        reason: 'add v2',
      );
      expect(added.isOk, isTrue);
      expect((await owner.current(profile)).value.v2, isNotNull);
      final removed = await owner.edit(
        profile,
        PersonaDiff(replaceV2: true),
        expectedVersion: 2,
        reason: 'remove v2',
      );
      expect(removed.isOk, isTrue);
      expect((await owner.current(profile)).value.v2, isNull);
      final history = (await owner.history(profile)).value;
      expect(history.last.diff.replaceV2, isTrue);
      expect(history.last.diff.v2, isNull);
      expect(history[1].diff.v2, isNotNull);
    });

    test('核心身份保护在写入入口：AI 不得用 replaceV2 间接改写身份载体，owner 仍可', () async {
      await initialize(v2: v2Block());
      for (final diff in [
        PersonaDiff(v2: v2Block(policy: ReplyPolicy.always), replaceV2: true),
        // 整块移除 v2 同样禁止。
        PersonaDiff(replaceV2: true),
        // 混合补丁原子拒绝：replaceV2 + P2 一起拒，P2 不得部分落库。
        PersonaDiff(
          p2: {'mood': 'blocked'},
          v2: v2Block(habit: '句尾爱用“啦”'),
          replaceV2: true,
        ),
      ]) {
        expect(
          (await ai.selfIterate(
            profile,
            diff,
            expectedVersion: 1,
            reason: 'review',
            evidenceIds: ['e1'],
          )).failureOrNull?.code,
          FailureCode.forbidden,
          reason: '${diff.toJson()}',
        );
      }
      // editV2 本身也是 owner-only。
      expect(
        (await ai.editV2(
          profile,
          v2Block(policy: ReplyPolicy.always),
          expectedVersion: 1,
          reason: 'review',
        )).failureOrNull?.code,
        FailureCode.forbidden,
      );
      // 版本、历史与现有内容都不能留下半条变更。
      final current = (await owner.current(profile)).value;
      expect(current.version, 1);
      expect(current.layers.p2['mood'], 'calm');
      expect(current.layers.v2!.reply.policy, ReplyPolicy.judge);
      expect(current.layers.v2!.voice!.habits, ['句尾爱用“呀”']);
      expect((await owner.history(profile)).value, hasLength(1));
      // 正例：owner 整块替换不受影响。
      final edited = await owner.edit(
        profile,
        PersonaDiff(v2: v2Block(policy: ReplyPolicy.always), replaceV2: true),
        expectedVersion: 1,
        reason: 'owner v2 replacement',
      );
      expect(edited.isOk, isTrue, reason: '${edited.failureOrNull}');
      // 正例：AI 的 P2 自迭代（LifePersonaSync 心跳链路形态）仍可写入。
      final p2 = await ai.selfIterate(
        profile,
        PersonaDiff(p2: {'mood': 'happy'}),
        expectedVersion: 2,
        reason: '生活引擎心跳',
        evidenceIds: ['activity_1'],
      );
      expect(p2.isOk, isTrue, reason: '${p2.failureOrNull}');
      final after = (await owner.current(profile)).value;
      expect(after.layers.p2['mood'], 'happy');
      expect(after.layers.v2!.reply.policy, ReplyPolicy.always);
    });

    test('新内容写路径执行单值 2000 码点与整卡 64KiB 限额', () async {
      final long = '啊' * 2001;
      final tooLong = await owner.initialize(
        profile,
        initial: PersonaLayers(
          p0: {'name': long},
          p1: {'style': 'warm'},
          p2: {'mood': 'calm'},
        ),
      );
      expect(tooLong.failureOrNull?.code, FailureCode.invalidArgument);
      final longValue = '啊' * 2000;
      final oversizedV2 = PersonaCardV2(
        voice: PersonaVoiceV2(
          samples: [
            for (var i = 0; i < 20; i++)
              PersonaVoiceSample.fromJson({'user': longValue, 'ai': longValue}),
          ],
        ),
      );
      final oversized = await owner.initialize(
        profile,
        initial: PersonaLayers(
          p0: {'name': 'Nora'},
          p1: {'style': 'warm'},
          p2: {'mood': 'calm'},
          v2: oversizedV2,
        ),
      );
      expect(oversized.failureOrNull?.code, FailureCode.invalidArgument);
      // A single 2000-code-point value alone is still within limits.
      expect(
        (await owner.initialize(
          AiId.parse('profile'),
          initial: PersonaLayers(
            p0: {'name': longValue},
            p1: {'style': 'warm'},
            p2: {'mood': 'calm'},
          ),
        )).isOk,
        isTrue,
      );
    });
  });

  group('回不回策略服务', () {
    test('旧卡默认 judge+强制回；写 always/关闭强制回并写 reply-policy 历史', () async {
      await initialize();
      final policies = PersonaReplyPolicyService(persona: owner);
      final initial = (await policies.read(profile)).value;
      expect(initial.policy, ReplyPolicy.judge);
      expect(initial.forceAfterSkips, isTrue);
      expect(initial.revision, 1);
      expect(initial.skippedSinceReply, 0);

      final written = await policies.write(
        profile,
        policy: ReplyPolicy.always,
        forceAfterSkips: false,
        expectedRevision: 1,
      );
      expect(written.isOk, isTrue, reason: '${written.failureOrNull}');
      expect(written.value.policy, ReplyPolicy.always);
      expect(written.value.forceAfterSkips, isFalse);
      expect(written.value.revision, 2);
      final card = (await owner.current(profile)).value;
      expect(card.v2!.reply.policy, ReplyPolicy.always);
      expect(card.v2!.reply.forceAfterSkips, isFalse);
      final history = (await owner.history(profile)).value;
      expect(history.last.kind, PersonaChangeKind.edit);
      expect(history.last.reason, 'reply-policy');

      // Stale revision without a separate read is rejected by CAS.
      final stale = await policies.write(
        profile,
        policy: ReplyPolicy.judge,
        forceAfterSkips: true,
        expectedRevision: 1,
      );
      expect(stale.failureOrNull?.code, FailureCode.conflict);
    });

    test('已有 v2 的其他字段在写 reply 时保持不变', () async {
      await initialize(v2: v2Block());
      final policies = PersonaReplyPolicyService(persona: owner);
      final written = await policies.write(
        profile,
        policy: ReplyPolicy.always,
        forceAfterSkips: true,
        expectedRevision: 1,
      );
      expect(written.isOk, isTrue);
      final card = (await owner.current(profile)).value;
      expect(card.v2!.voice!.habits, ['句尾爱用“呀”']);
      expect(card.v2!.life!.routine, '七点起，十一点睡');
      expect(card.v2!.reply.policy, ReplyPolicy.always);
    });
  });

  group('略过消息记录（Migration 613）', () {
    late SkippedMessagesStore skips;
    const conversation = 'direct_1';

    Future<void> record(String reason, {String excerpt = '哈哈哈'}) =>
        db.transaction(
          (tx) => skips.recordInTx(
            tx,
            ai: profile,
            conversationId: conversation,
            senderAccountId: 'owner',
            policy: ReplyPolicy.judge,
            reason: reason,
            excerpt: excerpt,
          ),
        );

    setUp(() async {
      await initialize(v2: v2Block());
      skips = SkippedMessagesStore.forOwner(
        ownerId: 'owner',
        database: db,
        cipher: cipher,
        clock: clock,
      );
    });

    test('streak 连续累加、回复后归零，密文落盘且 API 可见', () async {
      await record('纯表情');
      await record('重复刷屏');
      await record('不想接话');
      expect((await skips.currentStreak(profile)).value, 3);
      final page = (await skips.list(profile)).value;
      expect(page.total, 3);
      expect(page.items.map((item) => item.reason), ['不想接话', '重复刷屏', '纯表情']);
      expect(page.items.first.policy, ReplyPolicy.judge);
      expect(page.items.first.at, clock.now().toUtc());
      expect(page.items.first.senderAccountId, 'owner');
      expect(page.items.first.conversationId, conversation);
      // At rest: reason/excerpt are AES-GCM strings, never plaintext.
      final rows = await db.query(
        'SELECT encrypted_reason,encrypted_excerpt FROM ai_skipped_messages',
      );
      for (final row in rows) {
        expect((row['encrypted_reason'] as String).startsWith('v1:'), isTrue);
        expect((row['encrypted_excerpt'] as String).startsWith('v1:'), isTrue);
        expect((row['encrypted_reason'] as String).contains('纯表情'), isFalse);
      }
      // A reply resets the chain; the next skip starts at 1 again.
      await db.transaction(
        (tx) => skips.noteReplyInTx(
          tx,
          ai: profile,
          conversationId: conversation,
          senderAccountId: 'owner',
        ),
      );
      expect((await skips.currentStreak(profile)).value, 0);
      await record('新一轮');
      expect((await skips.currentStreak(profile)).value, 1);
      // Answered rows stay visible in the owner-facing list.
      expect((await skips.list(profile)).value.total, 4);
    });

    test('limit 有界、清空返回条数、跨 owner 隔离', () async {
      for (var i = 0; i < 3; i++) {
        await record('reason_$i');
      }
      expect(
        (await skips.list(profile, limit: 0)).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
      expect(
        (await skips.list(profile, limit: 101)).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
      final limited = (await skips.list(profile, limit: 2)).value;
      expect(limited.items, hasLength(2));
      expect(limited.total, 3);
      expect((await skips.clear(profile)).value, 3);
      expect((await skips.list(profile)).value.total, 0);
      final other = SkippedMessagesStore.forOwner(
        ownerId: 'other',
        database: db,
        cipher: cipher,
        clock: clock,
      );
      expect(
        (await other.currentStreak(profile)).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await other.list(profile)).failureOrNull?.code,
        FailureCode.notFound,
      );
    });

    test('状态表有界：每个 owner/AI 最多保留 1000 行', () async {
      for (var i = 0; i < SkippedMessagesStore.maxRetained + 5; i++) {
        await record('r$i');
      }
      final count = await db.query(
        'SELECT COUNT(*) AS n FROM ai_skipped_messages WHERE owner_id=? AND ai_profile_id=?',
        ['owner', 'profile'],
      );
      expect(count.single['n'], SkippedMessagesStore.maxRetained);
      final newest = (await skips.list(profile, limit: 1)).value.items.single;
      expect(newest.reason, 'r${SkippedMessagesStore.maxRetained + 4}');
    });
  });
}
