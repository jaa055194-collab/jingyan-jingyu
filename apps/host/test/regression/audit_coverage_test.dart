/// 审计全覆盖回归（默认宿主可执行子集）。
///
/// 目标：规定动作都要写审计。本文件对默认宿主当前已实现、且能在无外部依赖的
/// 条件下稳定触发的动作，逐一触发并通过 `audit_log` 表断言对应审计条目存在
/// （action + actor + targetKind + targetId + meta 精确匹配）。
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';

import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'hardening_support.dart';

Future<bool> hasAudit(
  Harness harness,
  String action,
  String targetKind,
  String targetId,
) async {
  final rows = await harness.auditRows();
  return rows.any(
    (row) =>
        row['action'] == action &&
        row['target_kind'] == targetKind &&
        row['target_id'] == targetId,
  );
}

/// 读取含 actor/meta 的最新匹配审计行；默认 `auditRows()` 只投影三个字段。
Future<Map<String, Object?>?> auditEntry(
  Harness harness,
  String action,
  String targetKind,
  String targetId,
) async {
  final db = harness.host.registry.services.get<Database>();
  final rows = await db.query(
    'SELECT actor_id, action, target_kind, target_id, meta FROM audit_log '
    'WHERE action = ? AND target_kind = ? AND target_id = ? '
    'ORDER BY id DESC LIMIT 1',
    [action, targetKind, targetId],
  );
  return rows.isEmpty ? null : rows.single;
}

/// 断言动作、执行者、目标三元组与审计 meta 精确落库。
Future<void> expectAudit(
  Harness harness, {
  required String action,
  required String targetKind,
  required String targetId,
  required String actor,
  required Map<String, Object?> meta,
}) async {
  final entry = await auditEntry(harness, action, targetKind, targetId);
  expect(entry, isNotNull, reason: '$action $targetKind/$targetId 未写审计');
  expect(entry!['actor_id'], actor);
  expect(jsonDecode(entry['meta'] as String), meta);
}

/// 经默认 HTTP 管线创建当前 operator 的 AI 账号并注册 AI 档案。
Future<({String accountId, String profileId})> registerAiProfile(
  Harness harness,
  TestUser owner,
  String displayName,
) async {
  final accountResponse = await harness.handle(
    'POST',
    Routes.ownAiAccounts,
    token: owner.token,
    body: <String, Object?>{'displayName': displayName},
  );
  expectOk(accountResponse, 'create own AI account');
  final accountId = asMap(accountResponse)['accountId'] as String;
  final profileResponse = await harness.handle(
    'POST',
    Routes.aiProfileRegister,
    token: owner.token,
    body: <String, Object?>{'accountId': accountId},
  );
  expectOk(profileResponse, 'register AI profile');
  final profileId = asMap(profileResponse)['profileId'] as String;
  return (accountId: accountId, profileId: profileId);
}

Future<TestUser> seedFriend(Harness harness, String id, String tokenMarker) =>
    harness.seedAccount(
      displayName: 'Audit $id',
      id: id,
      token: syntheticToken(tokenMarker),
    );

/// 预算路由要求完整枚举投影；这是手工列出的完整契约输入。
Map<String, Object?> completeBudgetBody() => <String, Object?>{
  'dailyTokens': 120,
  'layerLimits': <String, Object?>{
    'b0Life': 10,
    'b1FastBrain': 15,
    'b2DeepChat': 60,
    'b3Proactive': 10,
    'b4Maintenance': 5,
  },
  'capabilityLimits': <String, Object?>{
    'chat': 40,
    'chatFast': 0,
    'vision': 0,
    'imageGen': 0,
    'tts': 0,
    'asr': 0,
    'embedding': 0,
  },
  'offsetMinutes': 480,
};

void main() {
  group('规定动作写入审计', () {
    late Harness harness;
    late TestUser owner;

    setUpAll(() async {
      harness = await Harness.boot();
      owner = await harness.seedAccount(
        displayName: 'Owner',
        id: 'acct-owner',
        token: syntheticToken('o'),
      );
    });

    tearDownAll(() async {
      await harness.dispose();
    });

    test('message.edit 写审计（不含正文）', () async {
      final conversation = await createGroup(
        harness,
        owner.token,
        'edit group',
      );
      final messageId = await sendText(
        harness,
        owner.token,
        conversation,
        'before edit',
        'audit-edit-1',
      );
      await editMessage(
        harness,
        owner.token,
        conversation,
        messageId,
        'after edit',
      );
      expect(
        await hasAudit(harness, 'message.edit', 'message', messageId),
        isTrue,
      );
    });

    test('message.recall 写审计', () async {
      final conversation = await createGroup(
        harness,
        owner.token,
        'recall group',
      );
      final messageId = await sendText(
        harness,
        owner.token,
        conversation,
        'recall me',
        'audit-recall-1',
      );
      await recallMessage(harness, owner.token, conversation, messageId);
      expect(
        await hasAudit(harness, 'message.recall', 'message', messageId),
        isTrue,
      );
    });

    test('provider.create 写审计', () async {
      final providerId = await createProvider(
        harness,
        owner.token,
        name: 'audit provider',
        apiKey: 'k',
      );
      expect(
        await hasAudit(harness, 'provider.create', 'provider', providerId),
        isTrue,
      );
    });

    test('group.name.set 写审计', () async {
      final conversation = await createGroup(
        harness,
        owner.token,
        'name group',
      );
      final response = await harness.handle(
        'PUT',
        fillPath(Routes.groupName, {'conversationId': conversation}),
        token: owner.token,
        body: <String, Object?>{'name': 'Renamed group'},
      );
      expectOk(response, 'group rename');
      expect(
        await hasAudit(harness, 'group.name.set', 'conversation', conversation),
        isTrue,
      );
    });

    test('group.announcement.set 写审计', () async {
      final conversation = await createGroup(
        harness,
        owner.token,
        'announce group',
      );
      final response = await harness.handle(
        'PUT',
        fillPath(Routes.groupAnnouncement, {'conversationId': conversation}),
        token: owner.token,
        body: <String, Object?>{'text': 'hello all'},
      );
      expectOk(response, 'group announcement');
      expect(
        await hasAudit(
          harness,
          'group.announcement.set',
          'conversation',
          conversation,
        ),
        isTrue,
      );
    });

    test('topic.create 写审计', () async {
      final conversation = await createGroup(
        harness,
        owner.token,
        'topic group',
      );
      final root = await sendText(
        harness,
        owner.token,
        conversation,
        'root topic message',
        'audit-topic-root',
      );
      final response = await harness.handle(
        'POST',
        fillPath(Routes.groupTopics, {'conversationId': conversation}),
        token: owner.token,
        body: <String, Object?>{'rootMessageId': root},
      );
      expectOk(response, 'topic create');
      final topicId = asMap(response)['id'] as String;
      expect(await hasAudit(harness, 'topic.create', 'topic', topicId), isTrue);
    });

    test('topic.reference.associate 写审计', () async {
      final conversation = await createGroup(
        harness,
        owner.token,
        'topic ref group',
      );
      final root = await sendText(
        harness,
        owner.token,
        conversation,
        'root for reference',
        'audit-topic-ref-root',
      );
      final created = await harness.handle(
        'POST',
        fillPath(Routes.groupTopics, {'conversationId': conversation}),
        token: owner.token,
        body: <String, Object?>{'rootMessageId': root},
      );
      expectOk(created, 'topic create for reference');
      final topicId = asMap(created)['id'] as String;
      final reply = await sendText(
        harness,
        owner.token,
        conversation,
        'reply under topic',
        'audit-topic-ref-reply',
      );
      final response = await harness.handle(
        'POST',
        fillPath(Routes.topicReferences, {'topicId': topicId}),
        token: owner.token,
        body: <String, Object?>{'messageId': reply},
      );
      expectOk(response, 'topic reference associate');
      expect(
        await hasAudit(harness, 'topic.reference.associate', 'topic', topicId),
        isTrue,
      );
    });

    test('budget.configure 写审计', () async {
      final ai = await registerAiProfile(harness, owner, 'Budget AI');
      final response = await harness.handle(
        'PUT',
        fillPath(Routes.aiBudget, {'aiId': ai.profileId}),
        token: owner.token,
        body: completeBudgetBody(),
      );
      expectOk(response, 'budget configure');
      await expectAudit(
        harness,
        action: 'budget.configure',
        targetKind: 'ai_profile',
        targetId: ai.profileId,
        actor: owner.id,
        meta: <String, Object?>{'offsetMinutes': 480},
      );
    });

    test('binding.set / binding.clear 写审计', () async {
      final ai = await registerAiProfile(harness, owner, 'Binding AI');
      final providerId = await createProvider(
        harness,
        owner.token,
        name: 'audit binding provider',
        apiKey: 'k',
      );
      final bindingPath = fillPath(Routes.aiBinding, {
        'aiId': ai.profileId,
        'capability': 'chat',
      });
      final setResponse = await harness.handle(
        'PUT',
        bindingPath,
        token: owner.token,
        body: <String, Object?>{
          'providerId': providerId,
          'model': 'audit-model',
        },
      );
      expectOk(setResponse, 'binding set');
      await expectAudit(
        harness,
        action: 'binding.set',
        targetKind: 'model_binding',
        targetId: '${ai.profileId}:chat',
        actor: owner.id,
        meta: <String, Object?>{},
      );
      final clearResponse = await harness.handle(
        'DELETE',
        bindingPath,
        token: owner.token,
      );
      expectOk(clearResponse, 'binding clear');
      await expectAudit(
        harness,
        action: 'binding.clear',
        targetKind: 'model_binding',
        targetId: '${ai.profileId}:chat',
        actor: owner.id,
        meta: <String, Object?>{},
      );
    });

    test('direct.open 写审计', () async {
      final friend = await seedFriend(harness, 'acct-audit-direct', 'd');
      final request = await harness.handle(
        'POST',
        fillPath(Routes.friendRequest, {'accountId': friend.id}),
        token: owner.token,
      );
      expectOk(request, 'direct friend request');
      final accept = await harness.handle(
        'POST',
        fillPath(Routes.friendAccept, {'accountId': owner.id}),
        token: friend.token,
      );
      expectOk(accept, 'direct friend accept');
      final response = await harness.handle(
        'POST',
        Routes.directConversations,
        token: owner.token,
        body: <String, Object?>{'accountId': friend.id},
      );
      expectOk(response, 'direct open');
      final conversationId = asMap(response)['id'] as String;
      await expectAudit(
        harness,
        action: 'direct.open',
        targetKind: 'conversation',
        targetId: conversationId,
        actor: owner.id,
        meta: <String, Object?>{},
      );
    });

    test('friendship.request / friendship.accept 写审计', () async {
      final friend = await seedFriend(harness, 'acct-audit-accept', 'a');
      final request = await harness.handle(
        'POST',
        fillPath(Routes.friendRequest, {'accountId': friend.id}),
        token: owner.token,
      );
      expectOk(request, 'friend request');
      await expectAudit(
        harness,
        action: 'friendship.request',
        targetKind: 'account',
        targetId: friend.id,
        actor: owner.id,
        meta: <String, Object?>{},
      );
      final accept = await harness.handle(
        'POST',
        fillPath(Routes.friendAccept, {'accountId': owner.id}),
        token: friend.token,
      );
      expectOk(accept, 'friend accept');
      await expectAudit(
        harness,
        action: 'friendship.accept',
        targetKind: 'account',
        targetId: owner.id,
        actor: friend.id,
        meta: <String, Object?>{},
      );
    });

    test('friendship.deny 写审计', () async {
      final requester = await seedFriend(harness, 'acct-audit-deny', 'n');
      final request = await harness.handle(
        'POST',
        fillPath(Routes.friendRequest, {'accountId': owner.id}),
        token: requester.token,
      );
      expectOk(request, 'denied friend request');
      await expectAudit(
        harness,
        action: 'friendship.request',
        targetKind: 'account',
        targetId: owner.id,
        actor: requester.id,
        meta: <String, Object?>{},
      );
      final deny = await harness.handle(
        'POST',
        fillPath(Routes.friendDeny, {'accountId': requester.id}),
        token: owner.token,
      );
      expectOk(deny, 'friend deny');
      await expectAudit(
        harness,
        action: 'friendship.deny',
        targetKind: 'account',
        targetId: requester.id,
        actor: owner.id,
        meta: <String, Object?>{},
      );
    });

    test('friendship.block 写审计', () async {
      final target = await seedFriend(harness, 'acct-audit-block', 'b');
      final response = await harness.handle(
        'POST',
        fillPath(Routes.friendBlock, {'accountId': target.id}),
        token: owner.token,
      );
      expectOk(response, 'friend block');
      await expectAudit(
        harness,
        action: 'friendship.block',
        targetKind: 'account',
        targetId: target.id,
        actor: owner.id,
        meta: <String, Object?>{},
      );
    });

    test('ai.social_level.configure 写审计', () async {
      final ai = await registerAiProfile(harness, owner, 'Social AI');
      final response = await harness.handle(
        'PUT',
        fillPath(Routes.aiSocialLevel, {'aiId': ai.profileId}),
        token: owner.token,
        body: <String, Object?>{'level': 'L1'},
      );
      expectOk(response, 'social level configure');
      await expectAudit(
        harness,
        action: 'ai.social_level.configure',
        targetKind: 'ai_profile',
        targetId: ai.profileId,
        actor: owner.id,
        meta: <String, Object?>{'level': 'L1'},
      );
    });

    test(
      'group.owner.transfer / group.member.remove / group.ai.withdraw 写审计',
      () async {
        final participant = await seedFriend(harness, 'acct-audit-member', 'm');
        final ai = await registerAiProfile(harness, owner, 'Group AI');
        final conversation = await createGroup(
          harness,
          owner.token,
          'audit management group',
        );
        for (final accountId in [participant.id, ai.accountId]) {
          final added = await harness.handle(
            'POST',
            fillPath(Routes.conversationMembers, {
              'conversationId': conversation,
            }),
            token: owner.token,
            body: <String, Object?>{'accountId': accountId},
          );
          expectOk(added, 'add group member $accountId');
        }
        final withdraw = await harness.handle(
          'POST',
          fillPath(Routes.groupAiWithdraw, {
            'conversationId': conversation,
            'accountId': ai.accountId,
          }),
          token: owner.token,
        );
        expectOk(withdraw, 'group AI withdraw');
        await expectAudit(
          harness,
          action: 'group.ai.withdraw',
          targetKind: 'conversation',
          targetId: conversation,
          actor: owner.id,
          meta: <String, Object?>{'targetAccountId': ai.accountId},
        );
        final transfer = await harness.handle(
          'PUT',
          fillPath(Routes.groupOwner, {'conversationId': conversation}),
          token: owner.token,
          body: <String, Object?>{'accountId': participant.id},
        );
        expectOk(transfer, 'group owner transfer');
        await expectAudit(
          harness,
          action: 'group.owner.transfer',
          targetKind: 'conversation',
          targetId: conversation,
          actor: owner.id,
          meta: <String, Object?>{'targetAccountId': participant.id},
        );
        final removed = await harness.handle(
          'DELETE',
          fillPath(Routes.groupMember, {
            'conversationId': conversation,
            'accountId': owner.id,
          }),
          token: participant.token,
        );
        expectOk(removed, 'group member remove');
        await expectAudit(
          harness,
          action: 'group.member.remove',
          targetKind: 'conversation',
          targetId: conversation,
          actor: participant.id,
          meta: <String, Object?>{'targetAccountId': owner.id},
        );
      },
    );
  });
}
