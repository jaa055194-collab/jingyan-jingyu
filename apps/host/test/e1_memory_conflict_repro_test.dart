/// E1 开工前复现（未提交，仅用于证实 GPT 指出的必验缺陷与两组对照）：
/// 目标端已存在同 ID 会话/消息（会话冲突 → 消息换新 ID）时，导入的记忆来源
/// 链接仍按原始 messageId 在目标 messages 表里查找，可能误挂到目标已有旧消息。
///
/// 对照 1：源消息保留，目标预置同 ID、正文不同的旧消息 + 会话冲突改名 →
///   记忆必须指向新副本，重启及二次导出后仍可追溯。
/// 对照 2：源消息命中删除水位 → 换号前按源 ID 过滤，移除链接且不误挂目标旧消息。
@Timeout(Duration(minutes: 8))
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'lifecycle_test_support.dart';

Future<void> _seedOwnerAi(
  Database db, {
  required String owner,
  required String aiAccount,
  required String profile,
}) async {
  await db.execute(
    '''INSERT INTO account
       (id, display_name, kind, is_admin, disabled, password_hash, failed_passwords, locked_until)
       VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)''',
    [aiAccount, aiAccount],
  );
  await db.execute(
    'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
    [aiAccount, owner],
  );
  await db.execute('INSERT INTO ai_profile (id, account_id) VALUES (?, ?)', [
    profile,
    aiAccount,
  ]);
}

Future<void> _seedMemory(
  Database db,
  ColumnCipher cipher, {
  required String id,
  required String owner,
  required String profile,
  required String text,
  required List<String> messageIds,
  required Clock clock,
}) async {
  final scope = 'private:$profile:$owner';
  await db.execute(
    '''INSERT INTO encrypted_memory
       (id, owning_operator_id, ai_profile_id, source_account_id,
        about_account_id, scope_key, tier, status, evidence,
        encrypted_body, created_at, capture_key)
       VALUES (?, ?, ?, ?, ?, ?, 't0', 'active', 'userStated', ?, ?, NULL)''',
    [
      id,
      owner,
      profile,
      owner,
      owner,
      scope,
      cipher.encrypt(text, aad: jsonEncode([owner, profile, scope, id])),
      clock.now().toUtc().toIso8601String(),
    ],
  );
  for (final messageId in messageIds) {
    await db.execute('INSERT INTO memory_source_messages VALUES (?, ?)', [
      id,
      messageId,
    ]);
  }
}

String _sha256Hex(String content) =>
    sha256.convert(utf8.encode(content)).toString();

Future<Map<String, Object?>> _export(Host host, String token) async => okObject(
  await lifecyclePost(host, Routes.lifecycleExport, token: token, body: {}),
);

Future<Map<String, Object?>> _import(
  Host host,
  String token,
  Map<String, String> files,
) async => okObject(
  await lifecyclePost(
    host,
    Routes.lifecycleImport,
    token: token,
    body: importBody('personaAndConversations', files),
  ),
);

void main() {
  test('对照1：源消息保留 + 目标同 ID 正文不同旧消息 + 会话冲突改名 → 记忆指向新副本，重启与二次导出可追溯', () async {
    final sourceDir = await Directory.systemTemp.createTemp('e1-repro-src-');
    final targetDir = await Directory.systemTemp.createTemp('e1-repro-dst-');
    addTearDown(() async {
      if (await sourceDir.exists()) await sourceDir.delete(recursive: true);
      if (await targetDir.exists()) await targetDir.delete(recursive: true);
    });
    final clock = FakeClock(DateTime.utc(2026, 12, 23, 9));

    final sourceHost = await buildLifecycleTestHost(sourceDir, clock: clock);
    var sourceRunning = true;
    addTearDown(() async {
      if (sourceRunning) await sourceHost.shutdown();
    });
    final (sourceId, sourceToken) = await bootstrapLifecycleAdmin(sourceHost);
    final sourceDb = lifecycleDatabase(sourceHost);
    final sourceCipher = sourceHost.registry.services.get<ColumnCipher>();
    await _seedOwnerAi(
      sourceDb,
      owner: sourceId.value,
      aiAccount: 'ai-src',
      profile: 'profile-src',
    );
    final groupId = await createLifecycleGroup(
      sourceHost,
      sourceToken,
      name: 'E1 复现群',
    );
    final sourceMessageId = await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-repro-1',
      'E1 复现消息',
    );
    await _seedMemory(
      sourceDb,
      sourceCipher,
      id: 'mem-e1-repro',
      owner: sourceId.value,
      profile: 'profile-src',
      text: 'E1 复现记忆',
      messageIds: [sourceMessageId],
      clock: clock,
    );
    final filesOriginal = bundleFiles(await _export(sourceHost, sourceToken));
    await sourceHost.shutdown();
    sourceRunning = false;

    // A 先导入「同 ID、正文不同」的变体包：把消息正文改掉并重新签名校验和。
    final filesForA = <String, String>{
      for (final entry in filesOriginal.entries)
        entry.key: entry.value.replaceAll('E1 复现消息', 'A 的旧消息'),
    };
    final resigned = resignBundle(filesForA, sha256Hex: _sha256Hex);

    final target = await buildLifecycleTestHost(targetDir, clock: clock);
    var targetRunning = true;
    addTearDown(() async {
      if (targetRunning) await target.shutdown();
    });
    final (ownerA, tokenA) = await bootstrapLifecycleAdmin(target);
    final (ownerB, tokenB) = await createLifecycleHuman(target, tokenA, 'B');
    final targetDb = lifecycleDatabase(target);
    await _seedOwnerAi(
      targetDb,
      owner: ownerA.value,
      aiAccount: 'ai-a',
      profile: 'profile-a',
    );
    await _seedOwnerAi(
      targetDb,
      owner: ownerB.value,
      aiAccount: 'ai-b',
      profile: 'profile-b',
    );

    final aReport = await _import(target, tokenA, resigned);
    expect(aReport['conflicts'], isEmpty);
    final aMessage = await targetDb.query(
      'SELECT message_id, body FROM messages WHERE conversation_id = ?',
      [groupId],
    );
    expect(aMessage.single['message_id'], sourceMessageId);
    final targetCipher = target.registry.services.get<ColumnCipher>();
    final aBody = targetCipher.decrypt(
      aMessage.single['body']! as String,
      aad: 'messages:body:$sourceMessageId',
    );
    expect(aBody.value, contains('A 的旧消息'));

    final bReport = await _import(target, tokenB, filesOriginal);
    final conflicts = (bReport['conflicts']! as List)
        .cast<Map<String, Object?>>();
    final bConversationId =
        conflicts.singleWhere((c) => c['kind'] == 'conversation')['newId']!
            as String;
    final bNewMessageId =
        conflicts.singleWhere((c) => c['kind'] == 'message')['newId']!
            as String;
    expect(bNewMessageId, isNot(sourceMessageId));
    final bConversationMessages = await targetDb.query(
      'SELECT message_id FROM messages WHERE conversation_id = ?',
      [bConversationId],
    );
    expect(bConversationMessages.map((r) => r['message_id']), [bNewMessageId]);

    final bMemories = await targetDb.query(
      'SELECT id FROM encrypted_memory WHERE owning_operator_id = ?',
      [ownerB.value],
    );
    expect(bMemories, hasLength(1));
    final bMemoryId = bMemories.single['id']! as String;
    final links = await targetDb.query(
      'SELECT source_message_id FROM memory_source_messages WHERE memory_id = ?',
      [bMemoryId],
    );
    final linkIds = [
      for (final row in links) row['source_message_id']! as String,
    ];
    // ignore: avoid_print
    print(
      'E1-REPRO-A: sourceMessageId=$sourceMessageId newConv=$bConversationId '
      'newMessageId=$bNewMessageId bMemoryId=$bMemoryId links=$linkIds',
    );

    // 重启宿主并用 B 身份二次导出：记忆来源链接应仍指向 B 的新消息。
    await target.shutdown();
    targetRunning = false;
    final reopened = await buildLifecycleTestHost(targetDir, clock: clock);
    addTearDown(reopened.shutdown);
    final reopenedBToken = await loginLifecycleAccount(
      reopened,
      AccountId.parse(ownerB.value),
      'reopen-b',
    );
    final reexported = bundleFiles(await _export(reopened, reopenedBToken));
    final memoriesJson = objectOf(jsonDecode(reexported['memories.json']!));
    final reexportedMemories = (memoriesJson['memories']! as List)
        .cast<Map<String, Object?>>();
    final reexportedMemory = reexportedMemories.singleWhere(
      (m) => m['text'] == 'E1 复现记忆',
    );
    final exportedLinks = (reexportedMemory['sourceMessageIds']! as List)
        .cast<String>();
    // ignore: avoid_print
    print('E1-REPRO-A reexport: links=$exportedLinks');
    expect(exportedLinks, [bNewMessageId], reason: '二次导出时记忆来源应是 B 的新消息 ID');

    // 大规模断言放在最后：main 上先在此失败（RED）。
    expect(linkIds, [
      bNewMessageId,
    ], reason: 'B 的记忆来源应映射到 B 的新消息 ID，而不是目标端 A 的同 ID 旧消息');
  });

  test('对照2：源消息命中删除水位 → 按源 ID 过滤，不误挂目标同 ID 旧消息', () async {
    final sourceDir = await Directory.systemTemp.createTemp('e1-repro2-src-');
    final targetDir = await Directory.systemTemp.createTemp('e1-repro2-dst-');
    addTearDown(() async {
      if (await sourceDir.exists()) await sourceDir.delete(recursive: true);
      if (await targetDir.exists()) await targetDir.delete(recursive: true);
    });
    final clock = FakeClock(DateTime.utc(2026, 12, 23, 10));

    final sourceHost = await buildLifecycleTestHost(sourceDir, clock: clock);
    var sourceRunning = true;
    addTearDown(() async {
      if (sourceRunning) await sourceHost.shutdown();
    });
    final (sourceId, sourceToken) = await bootstrapLifecycleAdmin(sourceHost);
    final sourceDb = lifecycleDatabase(sourceHost);
    final sourceCipher = sourceHost.registry.services.get<ColumnCipher>();
    await _seedOwnerAi(
      sourceDb,
      owner: sourceId.value,
      aiAccount: 'ai-src',
      profile: 'profile-src',
    );
    final groupId = await createLifecycleGroup(
      sourceHost,
      sourceToken,
      name: 'E1 水位群',
    );
    final deletedMessageId = await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-wm-1',
      '将被删除的源消息',
    );
    await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-wm-2',
      '保留的源消息',
    );
    await _seedMemory(
      sourceDb,
      sourceCipher,
      id: 'mem-e1-repro',
      owner: sourceId.value,
      profile: 'profile-src',
      text: 'E1 复现记忆',
      messageIds: [deletedMessageId],
      clock: clock,
    );
    // 删除前导出（给 A 预置同 ID 旧消息）：此时消息仍在。
    final filesBeforeDelete = bundleFiles(
      await _export(sourceHost, sourceToken),
    );
    // 构造「源消息命中删除水位/不在包内」的包：会话里去掉被删消息，但记忆仍引用它。
    // 说明：真实删除流程里 memory_source_messages 是指向 messages 的非级联外键，
    // 删除消息前会先清掉这些边（sqlite_departure_store.dart:397-414），所以
    // 只有旧包/删除中途崩溃/被过滤的包才可能出现这种状态，导入侧必须兜底。
    final afterDelete = <String, String>{...filesBeforeDelete};
    final chatPath = afterDelete.keys.singleWhere(
      (p) => p.startsWith('conversations/') && p.endsWith('.jsonl'),
    );
    final keptLines = afterDelete[chatPath]!
        .split('\n')
        .where((l) => l.trim().isNotEmpty && !l.contains(deletedMessageId))
        .toList();
    expect(keptLines, hasLength(1));
    expect(keptLines.single, contains('保留的源消息'));
    afterDelete[chatPath] = keptLines.join('\n');
    final filesAfterDelete = resignBundle(afterDelete, sha256Hex: _sha256Hex);
    final memAfter = objectOf(jsonDecode(filesAfterDelete['memories.json']!));
    final exportedMemory = (memAfter['memories']! as List)
        .cast<Map<String, Object?>>()
        .singleWhere((m) => m['text'] == 'E1 复现记忆');
    expect((exportedMemory['sourceMessageIds']! as List).cast<String>(), [
      deletedMessageId,
    ], reason: '导出记忆仍带不在包内的源消息 ID，导入时必须按源 ID 过滤而不是按目标存在性查找');
    await sourceHost.shutdown();
    sourceRunning = false;

    final target = await buildLifecycleTestHost(targetDir, clock: clock);
    addTearDown(target.shutdown);
    final (ownerA, tokenA) = await bootstrapLifecycleAdmin(target);
    final (ownerB, tokenB) = await createLifecycleHuman(target, tokenA, 'B');
    final targetDb = lifecycleDatabase(target);
    await _seedOwnerAi(
      targetDb,
      owner: ownerA.value,
      aiAccount: 'ai-a',
      profile: 'profile-a',
    );
    await _seedOwnerAi(
      targetDb,
      owner: ownerB.value,
      aiAccount: 'ai-b',
      profile: 'profile-b',
    );
    // A 预置与源同 ID 的会话/消息（内容来自删除前的包）。
    expect(
      (await _import(target, tokenA, filesBeforeDelete))['conflicts'],
      isEmpty,
    );
    final aMessages = await targetDb.query(
      'SELECT message_id FROM messages WHERE conversation_id = ? ORDER BY seq',
      [groupId],
    );
    expect(aMessages.map((r) => r['message_id']), contains(deletedMessageId));

    // B 导入删除后的包：会话冲突改名；源消息已被删除，不应挂到 A 的同 ID 旧消息。
    final bReport = await _import(target, tokenB, filesAfterDelete);
    final conflicts = (bReport['conflicts']! as List)
        .cast<Map<String, Object?>>();
    final bConversationId =
        conflicts.singleWhere((c) => c['kind'] == 'conversation')['newId']!
            as String;
    final bMessages = await targetDb.query(
      'SELECT message_id FROM messages WHERE conversation_id = ? ORDER BY seq',
      [bConversationId],
    );
    expect(bMessages, hasLength(1), reason: 'B 只应导入未删除的那条消息');
    final bMemories = await targetDb.query(
      'SELECT id FROM encrypted_memory WHERE owning_operator_id = ?',
      [ownerB.value],
    );
    expect(bMemories, hasLength(1));
    final bMemoryId = bMemories.single['id']! as String;
    final links = await targetDb.query(
      'SELECT source_message_id FROM memory_source_messages WHERE memory_id = ?',
      [bMemoryId],
    );
    final linkIds = [
      for (final row in links) row['source_message_id']! as String,
    ];
    // ignore: avoid_print
    print(
      'E1-REPRO-B: deletedSourceMessageId=$deletedMessageId newConv=$bConversationId '
      'bMemoryId=$bMemoryId links=$linkIds targetAHasIt='
      '${aMessages.map((r) => r['message_id']).toList()}',
    );
    expect(
      linkIds,
      isEmpty,
      reason: '源消息已命中删除水位，导入应移除该来源链接，不能误挂目标端 A 的同 ID 旧消息',
    );
  });

  test('对照3：源消息仍在旧包内但原 ID 命中目标删除水位 → 换号前过滤，禁止重新分配 ID 复活已删除消息', () async {
    final sourceDir = await Directory.systemTemp.createTemp('e1-repro3-src-');
    final targetDir = await Directory.systemTemp.createTemp('e1-repro3-dst-');
    addTearDown(() async {
      if (await sourceDir.exists()) await sourceDir.delete(recursive: true);
      if (await targetDir.exists()) await targetDir.delete(recursive: true);
    });
    final clock = FakeClock(DateTime.utc(2026, 12, 23, 11));

    final sourceHost = await buildLifecycleTestHost(sourceDir, clock: clock);
    var sourceRunning = true;
    addTearDown(() async {
      if (sourceRunning) await sourceHost.shutdown();
    });
    final (sourceId, sourceToken) = await bootstrapLifecycleAdmin(sourceHost);
    final sourceDb = lifecycleDatabase(sourceHost);
    final sourceCipher = sourceHost.registry.services.get<ColumnCipher>();
    await _seedOwnerAi(
      sourceDb,
      owner: sourceId.value,
      aiAccount: 'ai-src',
      profile: 'profile-src',
    );
    final groupId = await createLifecycleGroup(
      sourceHost,
      sourceToken,
      name: 'E1 水位顺序群',
    );
    final watermarkMessageId = await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-wm-order-1',
      '将被过滤的源消息',
    );
    final keptMessageId = await sendLifecycleMessage(
      sourceHost,
      sourceToken,
      groupId,
      'e1-wm-order-2',
      '应保留的源消息',
    );
    await _seedMemory(
      sourceDb,
      sourceCipher,
      id: 'mem-e1-repro',
      owner: sourceId.value,
      profile: 'profile-src',
      text: 'E1 复现记忆',
      messageIds: [watermarkMessageId],
      clock: clock,
    );
    final files = bundleFiles(await _export(sourceHost, sourceToken));
    await sourceHost.shutdown();
    sourceRunning = false;

    final target = await buildLifecycleTestHost(targetDir, clock: clock);
    addTearDown(target.shutdown);
    final (ownerA, tokenA) = await bootstrapLifecycleAdmin(target);
    final (ownerB, tokenB) = await createLifecycleHuman(target, tokenA, 'B');
    final targetDb = lifecycleDatabase(target);
    final targetCipher = target.registry.services.get<ColumnCipher>();
    await _seedOwnerAi(
      targetDb,
      owner: ownerA.value,
      aiAccount: 'ai-a',
      profile: 'profile-a',
    );
    await _seedOwnerAi(
      targetDb,
      owner: ownerB.value,
      aiAccount: 'ai-b',
      profile: 'profile-b',
    );
    // A 预置同 ID 会话/消息（B 导入时会话冲突 → 触发 ID 重分配路径）。
    expect((await _import(target, tokenA, files))['conflicts'], isEmpty);
    // B 侧对源消息原 ID 记录删除水位/墓碑（与 A 的活消息并存）。
    await DeleteWatermarkStore(database: targetDb, clock: clock).recordDeletion(
      ownerId: ownerB.value,
      scopeKey: groupId,
      kind: DeleteWatermarkKind.message,
      itemId: watermarkMessageId,
      sequence: 1,
    );

    final bReport = await _import(target, tokenB, files);
    final conflicts = (bReport['conflicts']! as List)
        .cast<Map<String, Object?>>();
    final bConversationId =
        conflicts.singleWhere((c) => c['kind'] == 'conversation')['newId']!
            as String;
    final bMessages = await targetDb.query(
      'SELECT message_id, seq, body FROM messages WHERE conversation_id = ? ORDER BY seq',
      [bConversationId],
    );
    // ignore: avoid_print
    print(
      'E1-REPRO-C: watermarkMessageId=$watermarkMessageId keptMessageId=$keptMessageId '
      'newConv=$bConversationId bMessages=${bMessages.map((r) => r['message_id']).toList()}',
    );

    final bMemories = await targetDb.query(
      'SELECT id FROM encrypted_memory WHERE owning_operator_id = ?',
      [ownerB.value],
    );
    expect(bMemories, hasLength(1));
    final bMemoryId = bMemories.single['id']! as String;
    final links = await targetDb.query(
      'SELECT source_message_id FROM memory_source_messages WHERE memory_id = ?',
      [bMemoryId],
    );
    final linkIds = [
      for (final row in links) row['source_message_id']! as String,
    ];
    // ignore: avoid_print
    print('E1-REPRO-C links=$linkIds bMemoryId=$bMemoryId');

    // 水位记录必须保留，不得被导入清除。
    final tombstones = await targetDb.query(
      "SELECT item_id FROM owner_delete_tombstones WHERE kind='message' AND item_id = ?",
      [watermarkMessageId],
    );
    expect(tombstones, hasLength(1), reason: '导入不得清除目标删除水位/墓碑');
    // A 的会话不受影响。
    final aMessages = await targetDb.query(
      'SELECT message_id FROM messages WHERE conversation_id = ?',
      [groupId],
    );
    expect(aMessages, hasLength(2));

    expect(
      bMessages,
      hasLength(1),
      reason:
          '命中目标删除水位的源消息必须在换号前过滤，禁止通过重新分配 ID 复活；'
          '只应导入未命中水位的那条消息',
    );
    // GPT 11:37 明确断言：B 的新会话最终 1 条消息、seq=1、head=1。
    final bMessage = bMessages.single;
    expect(bMessage['seq'], 1, reason: '过滤后唯一保留消息应连续重排为 seq=1');
    final bHeads = await targetDb.query(
      'SELECT seq FROM message_heads WHERE conversation_id = ?',
      [bConversationId],
    );
    expect(bHeads.single['seq'], 1, reason: '过滤重排后 head 必须为 1');
    final bMessageId = bMessage['message_id']! as String;
    final bBody = targetCipher.decrypt(
      bMessage['body']! as String,
      aad: 'messages:body:$bMessageId',
    );
    expect(bBody.value, contains('应保留的源消息'));
    expect(bBody.value, isNot(contains('将被过滤的源消息')));
    expect(
      linkIds,
      isEmpty,
      reason: '命中删除水位的来源链接必须移除并记录原因，不能挂到 A 的同 ID 旧消息或复活副本',
    );
  });
}
