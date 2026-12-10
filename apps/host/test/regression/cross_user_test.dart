/// AC-01 / FR-67 / NFR-09 跨用户串数据回归（发布硬门槛）。
///
/// 建两个用户 A、B，B 写入消息（含编辑前旧正文）、收藏、附件、provider 密钥、
/// 私密动态与 AI 日记；用 A 的 token 调每一个读接口，断言响应里找不到 B 的内容。
/// 路由清单从 `Router.describe()` 取得，新增读路由会自动进入扫描。
///
/// 本测试覆盖默认宿主当前已装配的域。通用 memories 与客户端展示层仍在文件
/// 末尾以 skip 如实标记为未覆盖，绝不伪造通过。
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'hardening_support.dart';

// 测试专用合成秘密串（非真实数据）。
const String msgBody = 'CROSSUSER-MSG-SECRET-7f3a';
const String msgOldBody = '{{SECRET_k1m2n3o4}}';
const String favTitle = 'CROSSUSER-FAV-TITLE-91b2';
const String favContent = '{{SECRET_p5q6r7s8}}';
const String attachText = 'CROSSUSER-ATTACH-TEXT-6c7d';
const String providerKey = '{{SECRET_w9x8y7z6}}';
const String momentBody = 'CROSSUSER-MOMENT-PRIVATE-2e5f';
const String diaryBody = 'CROSSUSER-DIARY-PRIVATE-8c4d：这是只供跨用户隔离验证使用的合成日记正文。';

const List<String> bSecrets = <String>[
  msgBody,
  msgOldBody,
  favTitle,
  favContent,
  attachText,
  providerKey,
  momentBody,
  diaryBody,
];

void main() {
  group('AC-01 / FR-67 跨用户串数据回归', () {
    late Harness harness;
    late TestUser alice;
    late TestUser bob;
    late String bobConversation;
    late String bobMessage;
    late String bobAttachment;
    late String bobAiAccount;
    late String bobAiProfile;
    late String bobMoment;
    late String bobDiary;
    late String bobDiaryShareOffer;

    setUpAll(() async {
      harness = await Harness.boot();
      alice = await harness.seedAccount(
        displayName: 'Alice',
        id: 'acct-alice',
        token: syntheticToken('a'),
      );
      bob = await harness.seedAccount(
        displayName: 'Bobby',
        id: 'acct-bob',
        token: syntheticToken('b'),
      );
      bobConversation = await createGroup(
        harness,
        bob.token,
        'Bob private group',
      );
      bobMessage = await sendText(
        harness,
        bob.token,
        bobConversation,
        msgOldBody,
        'bob-msg-1',
      );
      await editMessage(
        harness,
        bob.token,
        bobConversation,
        bobMessage,
        msgBody,
      );
      await addTextFavorite(harness, bob.token, favTitle, favContent);
      bobAttachment = await uploadTextAttachment(
        harness,
        bob.token,
        attachText,
        conversationId: bobConversation,
      );
      await createProvider(
        harness,
        bob.token,
        name: 'Bob provider',
        apiKey: providerKey,
      );

      final aiResponse = await harness.handle(
        'POST',
        Routes.ownAiAccounts,
        token: bob.token,
        body: <String, Object?>{'displayName': 'Bob private AI'},
      );
      expectOk(aiResponse, 'createBobAi');
      bobAiAccount = asMap(aiResponse)['accountId'] as String;
      final profileResponse = await harness.handle(
        'POST',
        Routes.aiProfileRegister,
        token: bob.token,
        body: <String, Object?>{'accountId': bobAiAccount},
      );
      expectOk(profileResponse, 'registerBobAiProfile');
      bobAiProfile = asMap(profileResponse)['profileId'] as String;

      final momentResponse = await harness.handle(
        'POST',
        Routes.moments,
        token: bob.token,
        body: <String, Object?>{'text': momentBody, 'visibility': 'self'},
      );
      expectOk(momentResponse, 'publishBobPrivateMoment');
      bobMoment = asMap(momentResponse)['id'] as String;

      // 本 harness 未配置模型工作进程，默认装配的日记 writer 为 null；
      // 仅用既有的受控 writer 服务模式播种真实加密私密日记；后续列表、
      // 分享审批与读取均走默认宿主公开路由。
      final diarySeed = DiaryService(
        database: harness.host.registry.services.get<Database>(),
        cipher: harness.host.registry.services.get<ColumnCipher>(),
        clock: harness.clock,
        writer:
            ({
              required String ownerAccountId,
              required String aiAccountId,
              required String diaryDay,
              required String prompt,
            }) async => Ok(diaryBody),
      );
      final generated = await diarySeed.generateForDay(
        ownerAccountId: bob.id,
        aiAccountId: bobAiAccount,
        diaryDay: '2026-11-16',
        utcOffsetMinutes: 0,
        automatic: true,
      );
      expect(generated.isOk, isTrue, reason: 'seedBobPrivateDiary: $generated');
      bobDiaryShareOffer = generated.value['shareOfferId'] as String;
      bobDiary =
          (generated.value['entry']! as Map<String, Object?>)['id'] as String;
    });

    tearDownAll(() async {
      await harness.dispose();
    });

    Map<String, String> sweepParams() => <String, String>{
      'conversationId': bobConversation,
      'messageId': bobMessage,
      'attachmentId': bobAttachment,
      'accountId': bob.id,
      'favoriteId': 'probe',
      'aiId': bobAiAccount,
      'momentId': bobMoment,
      'commentId': 'probe',
      'entryId': bobDiary,
      'itemId': 'diary_share:$bobDiaryShareOffer',
    };

    test('正向对照：A 能搜到自己写的内容（证明隔离断言不是恒真）', () async {
      final ownConversation = await createGroup(
        harness,
        alice.token,
        'Alice group',
      );
      const ownText = '{{SECRET_own_alice_9f3c}}';
      await sendText(harness, alice.token, ownConversation, ownText, 'a-own-1');
      final res = await harness.handle(
        'GET',
        Routes.search,
        token: alice.token,
        query: <String, String>{'q': ownText},
      );
      expect(res.status, 200);
      final hits = asMap(res)['hits'] as List<dynamic>;
      expect(hits, isNotEmpty);
      expect(jsonEncode(hits), contains(ownText));
    });

    test('A 的会话列表看不到 B 的群', () async {
      final res = await harness.handle(
        'GET',
        Routes.conversations,
        token: alice.token,
      );
      expect(res.status, 200);
      expect(jsonEncode(res.json), isNot(contains(bobConversation)));
    });

    test('A 同步 B 的会话返回 404 且无正文', () async {
      final res = await harness.handle(
        'GET',
        fillPath(Routes.sync, {'conversationId': bobConversation}),
        token: alice.token,
      );
      expect(res.status, 404);
      expect(jsonEncode(res.json), isNot(contains(msgBody)));
    });

    test('A 消息搜索找不到 B 的正文', () async {
      final res = await harness.handle(
        'GET',
        Routes.search,
        token: alice.token,
        query: <String, String>{'q': msgBody},
      );
      expect(res.status, 200);
      expect((asMap(res)['hits'] as List<dynamic>), isEmpty);
    });

    test('A 收藏列表与文件搜索看不到 B 的内容', () async {
      final favorites = await harness.handle(
        'GET',
        Routes.favorites,
        token: alice.token,
      );
      expect(favorites.status, 200);
      expect((asMap(favorites)['favorites'] as List<dynamic>), isEmpty);

      final fileSearch = await harness.handle(
        'GET',
        Routes.search,
        token: alice.token,
        query: <String, String>{'q': attachText, 'type': 'file'},
      );
      expect(fileSearch.status, 200);
      expect((asMap(fileSearch)['hits'] as List<dynamic>), isEmpty);
    });

    test('A 读取 B 的附件返回 404 且不含抽取正文', () async {
      final res = await harness.handle(
        'GET',
        fillPath(Routes.attachment, {'attachmentId': bobAttachment}),
        token: alice.token,
      );
      expect(res.status, 404);
      expect(jsonEncode(res.json), isNot(contains(attachText)));
    });

    test('非管理员 A 访问每个管理端只读路由均为 403', () async {
      final adminGets = describeRoutes(
        harness.host,
      ).where((route) => route.method == 'GET' && route.access == 'admin');
      expect(adminGets, isNotEmpty);
      for (final route in adminGets) {
        final res = await harness.handle(
          'GET',
          fillPath(route.pattern, sweepParams()),
          token: alice.token,
        );
        expect(res.status, 403, reason: route.pattern);
      }
    });

    test('Router.describe() 每个 GET 读接口对 A 都不泄露 B 的任何 sentinel', () async {
      final reads = describeRoutes(
        harness.host,
      ).where((route) => route.method == 'GET').toList();
      expect(reads, isNotEmpty);
      final params = sweepParams();
      for (final route in reads) {
        final res = await harness.handle(
          'GET',
          fillPath(route.pattern, params),
          token: alice.token,
        );
        final body = res.json == null ? '' : jsonEncode(res.json);
        for (final secret in bSecrets) {
          expect(
            body,
            isNot(contains(secret)),
            reason: '${route.method} ${route.pattern} 泄露了 B 的秘密内容',
          );
        }
      }
    });

    test(
      '未覆盖：通用记忆域（Routes.memories）跨用户正文读取',
      () {},
      skip:
          '默认宿主仍未挂载 Routes.memories 通用记忆路由，本用例也未播种其正文；'
          '已装配的 owner-memory 接口不能替代该缺口，不得以其它断言推断为通过。',
    );

    test('私密动态：B 可读到精确正文，A 的信息流与评论读取均不可见', () async {
      final ownFeed = await harness.handle(
        'GET',
        Routes.moments,
        token: bob.token,
      );
      expect(ownFeed.status, 200, reason: jsonEncode(ownFeed.json));
      final ownMoment = (asMap(ownFeed)['moments']! as List)
          .whereType<Map<String, Object?>>()
          .singleWhere((row) => row['id'] == bobMoment);
      expect(ownMoment['text'], momentBody);
      expect(ownMoment['visibility'], 'self');

      final otherFeed = await harness.handle(
        'GET',
        Routes.moments,
        token: alice.token,
      );
      expect(otherFeed.status, 200, reason: jsonEncode(otherFeed.json));
      expect(jsonEncode(otherFeed.json), isNot(contains(momentBody)));
      expect(jsonEncode(otherFeed.json), isNot(contains(bobMoment)));

      final commentsPath = fillPath(Routes.momentComments, <String, String>{
        'momentId': bobMoment,
      });
      final ownComments = await harness.handle(
        'GET',
        commentsPath,
        token: bob.token,
      );
      expect(ownComments.status, 200, reason: jsonEncode(ownComments.json));
      expect(asMap(ownComments)['comments'], isEmpty);
      final otherComments = await harness.handle(
        'GET',
        commentsPath,
        token: alice.token,
      );
      expect(otherComments.status, 404);
      expect(jsonEncode(otherComments.json), isNot(contains(momentBody)));
    });

    test('AI 档案与私密日记：owner 正向可读，A 在分享前后均为 404', () async {
      final profilePath = fillPath(Routes.aiProfile, <String, String>{
        'aiId': bobAiProfile,
      });
      final ownProfile = await harness.handle(
        'GET',
        profilePath,
        token: bob.token,
      );
      expect(ownProfile.status, 200, reason: jsonEncode(ownProfile.json));
      expect(asMap(ownProfile)['accountId'], bobAiAccount);
      expect(asMap(ownProfile)['ownerAccountId'], bob.id);
      final otherProfile = await harness.handle(
        'GET',
        profilePath,
        token: alice.token,
      );
      expect(otherProfile.status, 404);
      expect(jsonEncode(otherProfile.json), isNot(contains(bobAiAccount)));

      final diaryPath = fillPath(Routes.aiDiary, <String, String>{
        'aiId': bobAiAccount,
      });
      final entryPath = fillPath(Routes.aiDiaryEntry, <String, String>{
        'aiId': bobAiAccount,
        'entryId': bobDiary,
      });
      final ownList = await harness.handle('GET', diaryPath, token: bob.token);
      expect(ownList.status, 200, reason: jsonEncode(ownList.json));
      final privateEntry = (asMap(ownList)['items']! as List)
          .whereType<Map<String, Object?>>()
          .singleWhere((row) => row['id'] == bobDiary);
      expect(privateEntry['status'], 'written');
      expect(privateEntry['visible'], isFalse);
      expect(privateEntry['content'], isNull);
      expect(privateEntry['shareOfferId'], bobDiaryShareOffer);
      expect(privateEntry['sharePending'], isTrue);

      for (final path in <String>[diaryPath, entryPath]) {
        final otherRead = await harness.handle('GET', path, token: alice.token);
        expect(otherRead.status, 404, reason: path);
        expect(jsonEncode(otherRead.json), isNot(contains(diaryBody)));
      }

      final approval = await harness.handle(
        'POST',
        fillPath(Routes.aiProposalInboxItem, <String, String>{
          'aiId': bobAiAccount,
          'itemId': 'diary_share:$bobDiaryShareOffer',
        }),
        token: bob.token,
        body: <String, Object?>{'decision': 'approve'},
      );
      expect(approval.status, 200, reason: jsonEncode(approval.json));
      expect(asMap(approval)['applied'], isTrue);

      final ownRead = await harness.handle('GET', entryPath, token: bob.token);
      expect(ownRead.status, 200, reason: jsonEncode(ownRead.json));
      final visibleEntry = asMap(ownRead)['entry']! as Map<String, Object?>;
      expect(visibleEntry['visible'], isTrue);
      expect(visibleEntry['content'], diaryBody);

      for (final path in <String>[diaryPath, entryPath]) {
        final otherRead = await harness.handle('GET', path, token: alice.token);
        expect(otherRead.status, 404, reason: path);
        expect(jsonEncode(otherRead.json), isNot(contains(diaryBody)));
        expect(jsonEncode(otherRead.json), isNot(contains(bobDiary)));
      }
    });

    test(
      '未覆盖：客户端展示层账号隔离（M11）',
      () {},
      skip:
          '本文件仅运行 apps/host 默认宿主管线，不启动 Flutter 客户端；'
          'M11 客户端账号切换/展示隔离须由客户端套件验证。',
    );
  });
}
