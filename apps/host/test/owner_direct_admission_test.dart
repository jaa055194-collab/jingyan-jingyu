import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/ai/social_level/sqlite_social_level_store.dart';
import 'package:jingyu_host/src/brain/owner_direct_admission.dart';
import 'package:jingyu_host/src/models/budget_gate.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late Host host;
  late Database db;
  late OwnerDirectAdmission admission;
  late StoredMessage incoming;
  final clock = FakeClock(DateTime.utc(2026, 11, 16, 12));

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('owner-direct-admission-');
    host = await buildHost(
      config: HostConfig(dataDir: dir.path),
      clock: clock,
    );
    db = host.registry.services.get<Database>();
    for (final row in [
      "INSERT INTO account VALUES('owner','Synthetic owner','human',1,0,'fixture',0,0)",
      "INSERT INTO account VALUES('human','Synthetic human','human',0,0,'fixture',0,0)",
      "INSERT INTO account VALUES('ai','Synthetic AI','ai',0,0,NULL,0,0)",
    ]) {
      await db.execute(row);
    }
    await db.execute("INSERT INTO ai_operator VALUES('ai','owner')");
    await db.execute("INSERT INTO ai_profile VALUES('profile','ai')");
    await db.execute(
      "INSERT INTO social_conversations VALUES('group','owner','Synthetic group','all',0)",
    );
    for (final member in ['owner', 'human', 'ai']) {
      await db.execute('INSERT INTO social_members VALUES(?,?,0,1)', [
        'group',
        member,
      ]);
    }
    await db.execute('INSERT INTO ai_social_levels VALUES(?,?,?,?)', [
      'owner',
      'profile',
      'L1',
      clock.now().toIso8601String(),
    ]);
    await db.execute(
      'INSERT INTO usage_budget(owner_id,ai_id,daily_tokens,layer_limits,capability_limits,offset_minutes) VALUES(?,?,?,?,?,?)',
      [
        'owner',
        'profile',
        '100',
        jsonEncode({for (final l in BudgetLayer.values) l.name: '0'}),
        jsonEncode({
          for (final c in [
            'chat',
            'chatFast',
            'vision',
            'imageGen',
            'tts',
            'asr',
            'embedding',
          ])
            c: c == 'chatFast' ? '100' : '0',
        }),
        480,
      ],
    );
    incoming = (await host.registry.services.get<MessageStore>().append(
      conversationId: 'group',
      senderId: 'human',
      clientMsgId: 'one',
      kind: MessageKind.text,
      body: {'text': '你好', 'mentionAccountIds': ['ai']},
    )).value.message;
    final levels = SqliteSocialLevelStore(database: db, clock: clock);
    admission = OwnerDirectAdmission(
      database: db,
      socialLevel: ({required owner, required ai}) async {
        final result = await levels.get(owner: owner, ai: ai);
        return result.valueOrNull?.level?.wire;
      },
    );
  });

  tearDown(() async {
    await host.shutdown();
    await dir.delete(recursive: true);
  });

  test('admission resolves the current owner and profile', () async {
    final binding = await admission.resolve(
      (
        messageId: incoming.messageId,
        conversationId: incoming.conversationId,
        senderId: incoming.senderId,
        seq: incoming.seq,
      ),
      'ai',
    );

    expect(binding?.owner, 'owner');
    expect(binding?.profile.value, 'profile');
  });

  test('missing or L0 social level rejects admission', () async {
    await db.execute('DELETE FROM ai_social_levels');
    expect(
      await admission.resolve(
        (
          messageId: incoming.messageId,
          conversationId: incoming.conversationId,
          senderId: incoming.senderId,
          seq: incoming.seq,
        ),
        'ai',
      ),
      isNull,
    );

    await db.execute('INSERT INTO ai_social_levels VALUES(?,?,?,?)', [
      'owner',
      'profile',
      'L0',
      clock.now().toIso8601String(),
    ]);
    expect(
      await admission.resolve(
        (
          messageId: incoming.messageId,
          conversationId: incoming.conversationId,
          senderId: incoming.senderId,
          seq: incoming.seq,
        ),
        'ai',
      ),
      isNull,
    );
  });

  test('edited human source no longer admits a direct reply', () async {
    await host.registry.services.get<MessageStore>().edit(
      conversationId: 'group',
      messageId: incoming.messageId,
      senderId: 'human',
      body: {'text': 'edited'},
    );

    expect(
      await admission.resolve(
        (
          messageId: incoming.messageId,
          conversationId: incoming.conversationId,
          senderId: incoming.senderId,
          seq: incoming.seq,
        ),
        'ai',
      ),
      isNull,
    );
  });

  test('budget gate applies the configured offset across civil-day boundary', () async {
    clock.set(DateTime.utc(2026, 11, 16, 20));
    final gate = BudgetGate(database: db, clock: clock);

    final day = await gate.inspect(
      (owner: 'owner', profile: AiId.parse('profile')),
    );

    expect(day?.date, '2026-11-17');
    expect(day?.offsetMinutes, 480);
  });

  test('missing budget configuration fails closed', () async {
    await db.execute('DELETE FROM usage_budget');
    final gate = BudgetGate(database: db, clock: clock);

    expect(
      await gate.inspect((owner: 'owner', profile: AiId.parse('profile'))),
      isNull,
    );
  });

  test('invalid timezone configuration fails closed', () async {
    await db.execute('UPDATE usage_budget SET offset_minutes=NULL');
    final gate = BudgetGate(database: db, clock: clock);

    expect(
      await gate.inspect((owner: 'owner', profile: AiId.parse('profile'))),
      isNull,
    );
  });
}
