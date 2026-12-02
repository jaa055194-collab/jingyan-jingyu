/// CR-10 记忆博物馆服务契约：真实 SQLite + AES-GCM。
///
/// 防止 AI 提议绕过批准、ownerOnly 泄漏给 AI 查看者、撤下后重新出现、
/// 未确认来源被当成已确认来源、跨 owner 串数据与配文明文落库。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/creative/museum/museum_migrations.dart';
import 'package:jingyu_host/src/creative/museum/museum_service.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _migrations = [...allMigrations, ...accountsMigrations, museumMigration];

void main() {
  late Directory directory;
  late String databasePath;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late MuseumService service;
  var nextId = 0;

  Future<void> human(String id) => db.execute(
    '''INSERT INTO account
    (id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
    VALUES(?,?,'human',0,0,'test',0,0)''',
    [id, id],
  );

  Future<void> ai(String id, String ownerId) async {
    await db.execute(
      '''INSERT INTO account
      (id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
      VALUES(?,?,'ai',0,0,NULL,0,0)''',
      [id, id],
    );
    await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)', [
      id,
      ownerId,
    ]);
  }

  MuseumService makeService() => MuseumService(
    database: db,
    cipher: cipher,
    clock: clock,
    newId: () => 'exhibit-${++nextId}',
    writeAudit: SqliteAuditLog.recordInTransaction,
  );

  Future<Map<String, Object?>> proposeByAi({
    String owner = 'owner',
    String aiId = 'ai-one',
    String sourceKind = 'memory',
    String sourceId = 'memory-1',
    bool sourceConfirmed = true,
    String caption = '那天我们第一次一起看海',
    String privacy = 'both',
  }) async {
    final result = await service.proposeByAi(
      ownerAccountId: owner,
      aiAccountId: aiId,
      sourceKind: sourceKind,
      sourceId: sourceId,
      sourceConfirmed: sourceConfirmed,
      caption: caption,
      privacy: privacy,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<Map<String, Object?>> onWall({
    String owner = 'owner',
    String aiId = 'ai-one',
    String sourceKind = 'memory',
    String sourceId = 'memory-1',
    String caption = '那天我们第一次一起看海',
    String privacy = 'both',
  }) async {
    final proposed = await proposeByAi(
      owner: owner,
      aiId: aiId,
      sourceKind: sourceKind,
      sourceId: sourceId,
      caption: caption,
      privacy: privacy,
    );
    final result = await service.approve(
      ownerAccountId: owner,
      exhibitId: proposed['id']! as String,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('museum-service-');
    databasePath = '${directory.path}/museum.sqlite';
    db = await SqliteDatabase.open(databasePath, migrations: _migrations);
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 3));
    clock = FakeClock(DateTime.utc(2026, 12, 2, 2));
    nextId = 0;
    service = makeService();
    await human('owner');
    await human('other');
    await ai('ai-one', 'owner');
    await ai('ai-other', 'other');
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test('AI proposal stays off wall until owner approval', () async {
    final proposed = await proposeByAi();
    expect(proposed['id'], 'exhibit-1');
    expect(proposed['status'], 'proposed');
    expect(proposed['proposedBy'], 'ai');
    expect(proposed['sourceKind'], 'memory');
    expect(proposed['sourceId'], 'memory-1');
    expect(proposed['sourceRef'], 'memory:memory-1');
    expect(proposed['sourceConfirmed'], isTrue);
    expect(proposed['caption'], '那天我们第一次一起看海');
    expect(proposed['privacy'], 'both');
    expect(proposed['approvedAt'], isNull);

    for (final viewer in MuseumViewer.values) {
      final wall = await service.listWallFor(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        viewer: viewer,
      );
      expect(wall.value, isEmpty, reason: '$viewer');
    }
    expect(
      (await service.listExhibits(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
      )).value.single['status'],
      'proposed',
    );

    clock.advance(const Duration(minutes: 1));
    final approved = await service.approve(
      ownerAccountId: 'owner',
      exhibitId: 'exhibit-1',
    );
    expect(approved.isOk, isTrue, reason: '${approved.failureOrNull}');
    expect(approved.value['status'], 'onWall');
    expect(approved.value['approvedAt'], '2026-12-02T02:01:00.000Z');
    for (final viewer in MuseumViewer.values) {
      final wall = await service.listWallFor(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        viewer: viewer,
      );
      expect(wall.value.single['id'], 'exhibit-1', reason: '$viewer');
      expect(wall.value.single['caption'], '那天我们第一次一起看海');
    }
  });

  test(
    'owner proposal is explicitly self-approved and goes directly on wall',
    () async {
      final result = await service.proposeByOwner(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        sourceKind: 'album',
        sourceId: 'album-1',
        sourceConfirmed: true,
        caption: '本人亲自挑选的相册记忆',
        privacy: 'both',
      );
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      expect(result.value['proposedBy'], 'owner');
      expect(result.value['status'], 'onWall');
      expect(result.value['sourceKind'], 'album');
      expect(result.value['approvedAt'], result.value['createdAt']);
      expect(
        (await service.approve(
          ownerAccountId: 'owner',
          exhibitId: result.value['id']! as String,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
    },
  );

  test('ownerOnly wall item is hidden from the AI viewer', () async {
    await onWall(
      sourceKind: 'moment',
      sourceId: 'moment-1',
      privacy: 'ownerOnly',
      caption: '只留给自己的配文',
    );
    final ownerWall = await service.listWallFor(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-one',
      viewer: MuseumViewer.owner,
    );
    expect(ownerWall.value.single['privacy'], 'ownerOnly');
    final aiWall = await service.listWallFor(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-one',
      viewer: MuseumViewer.ai,
    );
    expect(aiWall.value, isEmpty);
    // owner 的管理列表仍可见，墙面过滤不是误删数据。
    expect(
      (await service.listExhibits(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
      )).value,
      hasLength(1),
    );
  });

  test(
    'remove takes an exhibit off wall and terminal transitions reject reuse',
    () async {
      final pending = await proposeByAi();
      expect(
        (await service.remove(
          ownerAccountId: 'owner',
          exhibitId: pending['id']! as String,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
      final approved = await service.approve(
        ownerAccountId: 'owner',
        exhibitId: 'exhibit-1',
      );
      expect(approved.isOk, isTrue);
      expect(
        (await service.approve(
          ownerAccountId: 'owner',
          exhibitId: 'exhibit-1',
        )).failureOrNull?.code,
        FailureCode.conflict,
      );

      clock.advance(const Duration(minutes: 3));
      final removed = await service.remove(
        ownerAccountId: 'owner',
        exhibitId: 'exhibit-1',
      );
      expect(removed.isOk, isTrue, reason: '${removed.failureOrNull}');
      expect(removed.value['status'], 'removed');
      expect(removed.value['removedAt'], '2026-12-02T02:03:00.000Z');
      expect(
        (await service.listWallFor(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          viewer: MuseumViewer.owner,
        )).value,
        isEmpty,
      );
      for (final result in [
        await service.approve(ownerAccountId: 'owner', exhibitId: 'exhibit-1'),
        await service.remove(ownerAccountId: 'owner', exhibitId: 'exhibit-1'),
      ]) {
        expect(result.failureOrNull?.code, FailureCode.conflict);
      }
    },
  );

  test(
    'invalid source caption privacy and unconfirmed attestation are rejected',
    () async {
      final inputs = <Result<Map<String, Object?>>>[
        await service.proposeByAi(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          sourceKind: 'chat',
          sourceId: 'source-1',
          sourceConfirmed: true,
          caption: 'ok',
          privacy: 'both',
        ),
        await service.proposeByAi(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          sourceKind: 'memory',
          sourceId: 'bad/id',
          sourceConfirmed: true,
          caption: 'ok',
          privacy: 'both',
        ),
        await service.proposeByAi(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          sourceKind: 'memory',
          sourceId: 'source-1',
          sourceConfirmed: false,
          caption: 'ok',
          privacy: 'both',
        ),
        await service.proposeByAi(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          sourceKind: 'memory',
          sourceId: 'source-1',
          sourceConfirmed: true,
          caption: ' ',
          privacy: 'both',
        ),
        await service.proposeByAi(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          sourceKind: 'memory',
          sourceId: 'source-1',
          sourceConfirmed: true,
          caption: '文' * 1001,
          privacy: 'both',
        ),
        await service.proposeByAi(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          sourceKind: 'memory',
          sourceId: 'source-1',
          sourceConfirmed: true,
          caption: 'ok',
          privacy: 'friends',
        ),
      ];
      expect(
        inputs.map((result) => result.failureOrNull?.code),
        everyElement(FailureCode.invalidArgument),
      );
      expect(await db.query('SELECT id FROM museum_exhibits'), isEmpty);
      expect(
        (await service.listWallFor(
          ownerAccountId: 'owner',
          aiAccountId: 'bad/id',
          viewer: MuseumViewer.owner,
        )).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
    },
  );

  test(
    'foreign disabled AI and cross-owner writes are isolated as not found',
    () async {
      for (final target in ['ai-other', 'other', 'missing']) {
        final result = await service.proposeByAi(
          ownerAccountId: 'owner',
          aiAccountId: target,
          sourceKind: 'memory',
          sourceId: 'memory-1',
          sourceConfirmed: true,
          caption: 'ok',
          privacy: 'both',
        );
        expect(result.failureOrNull?.code, FailureCode.notFound);
      }
      await db.execute('UPDATE account SET disabled=1 WHERE id=?', ['ai-one']);
      final disabled = await service.proposeByAi(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        sourceKind: 'memory',
        sourceId: 'memory-1',
        sourceConfirmed: true,
        caption: 'ok',
        privacy: 'both',
      );
      expect(disabled.failureOrNull?.code, FailureCode.notFound);
      await db.execute('UPDATE account SET disabled=0 WHERE id=?', ['ai-one']);

      final proposed = await proposeByAi();
      final id = proposed['id']! as String;
      for (final result in [
        await service.listExhibits(
          ownerAccountId: 'other',
          aiAccountId: 'ai-one',
        ),
        await service.listWallFor(
          ownerAccountId: 'other',
          aiAccountId: 'ai-one',
          viewer: MuseumViewer.owner,
        ),
        await service.approve(ownerAccountId: 'other', exhibitId: id),
        await service.remove(ownerAccountId: 'other', exhibitId: id),
      ]) {
        expect(result.failureOrNull?.code, FailureCode.notFound);
      }
      expect(
        (await db.query('SELECT status FROM museum_exhibits')).single['status'],
        'proposed',
      );
    },
  );

  test(
    'caption ciphertext and onWall state survive a real SQLite restart',
    () async {
      await onWall(caption: '加密配文：鲸落与海风');
      final rawBefore = (await db.query(
        'SELECT * FROM museum_exhibits',
      )).single;
      expect(rawBefore['caption'] as String, startsWith('v1:'));
      expect(rawBefore['caption'] as String, isNot(contains('鲸落与海风')));
      expect(rawBefore['source_ref'], 'memory:memory-1');
      expect(rawBefore['source_confirmed'], 1);
      final audit = await db.query(
        "SELECT * FROM audit_log WHERE target_kind='museum_exhibit'",
      );
      expect(audit.map((row) => row['action']), [
        'museum.propose',
        'museum.approve',
      ]);
      expect(jsonEncode(audit), isNot(contains('鲸落与海风')));

      await db.close();
      db = await SqliteDatabase.open(databasePath, migrations: _migrations);
      service = makeService();
      final wall = await service.listWallFor(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        viewer: MuseumViewer.owner,
      );
      expect(wall.isOk, isTrue, reason: '${wall.failureOrNull}');
      expect(wall.value.single['status'], 'onWall');
      expect(wall.value.single['caption'], '加密配文：鲸落与海风');
      expect(
        (await db.query(
          'SELECT caption FROM museum_exhibits',
        )).single['caption'],
        rawBefore['caption'],
      );
      expect(
        await db.query(
          'SELECT version FROM schema_migrations WHERE version=809',
        ),
        hasLength(1),
      );
    },
  );
}
