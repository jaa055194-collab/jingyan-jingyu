@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'message_store_contract.dart';

void main() {
  messageStoreContract('内存', () => InMemoryMessageStore());

  group('UrlGuard（NFR-05）', () {
    Future<List<InternetAddress>> publicDns(String host) async => [
      InternetAddress('93.184.216.34'),
    ];
    Future<List<InternetAddress>> rebindDns(String host) async => [
      InternetAddress('10.0.0.5'),
    ];

    test('拒绝非 http(s) 协议', () async {
      final guard = UrlGuard(resolver: publicDns);
      for (final url in [
        'ftp://example.com',
        'file:///etc/passwd',
        'gopher://x',
      ]) {
        expect(
          (await guard.check(url)).failureOrNull?.code,
          FailureCode.forbidden,
          reason: url,
        );
      }
    });

    test('拒绝 localhost、环回、私有与保留地址字面量', () async {
      final guard = UrlGuard(resolver: publicDns);
      for (final url in [
        'http://localhost:8080',
        'http://127.0.0.1',
        'http://10.1.2.3',
        'http://172.20.0.1',
        'http://192.168.1.1',
        'http://169.254.169.254',
        'http://100.100.1.1',
        'http://0.0.0.0',
        'http://[::1]',
        'http://[fd00::1]',
        'http://[fe80::1]',
        'http://[::ffff:127.0.0.1]',
      ]) {
        expect((await guard.check(url)).isErr, isTrue, reason: url);
      }
    });

    test('DNS 解析到私有地址时拒绝（防 rebinding）', () async {
      final guard = UrlGuard(resolver: rebindDns);
      expect(
        (await guard.check('https://evil.example')).failureOrNull?.code,
        FailureCode.forbidden,
      );
    });

    test('公网地址放行', () async {
      final guard = UrlGuard(resolver: publicDns);
      final result = await guard.check('https://api.example.com/v1');
      expect(result.isOk, isTrue);
      expect(result.value.host, 'api.example.com');
    });
  });

  group('审计', () {
    test('拒绝正文与密钥字段', () {
      AuditEntry make(Map<String, Object?> meta) => AuditEntry(
        at: DateTime.utc(2026),
        actorId: 'u1',
        action: 'message.recall',
        targetKind: 'message',
        targetId: 'm1',
        meta: meta,
      );
      expect(() => make({'text': '正文'}), throwsArgumentError);
      expect(() => make({'apiKey': 'sk-x'}), throwsArgumentError);
      expect(() => make({'nested': <String, Object?>{}}), throwsArgumentError);
      expect(make({'seq': 3, 'ok': true}).meta['seq'], 3);
    });
  });

  group('宿主装配与 HTTP 管线', () {
    late Host host;
    late Directory dataDir;
    late AccountId adminId;
    late AccountId userId;
    late String token;
    late String adminToken;
    late DeviceId deviceId;
    late String conversation;
    late String privateConversation;
    const password = 'test-password-123';

    setUpAll(() async {
      dataDir = await Directory.systemTemp.createTemp('jingyu-host-accounts-');
      host = await buildHost(
        config: HostConfig(dataDir: dataDir.path),
        clock: FakeClock(DateTime.utc(2026, 11, 13, 6)),
      );
      adminId = (await host.auth.bootstrapAdmin(
        displayName: 'Root',
        password: password,
      )).value;
      final login = (await host.auth.login(
        adminId,
        password,
        deviceName: 'bootstrap',
      )).value;
      final session = (await host.auth.scope(login.accessToken)).value;
      userId = (await session.accounts.createHuman(
        displayName: 'User',
        password: password,
      )).value;
      final conversations = host.registry.services.get<ConversationService>();
      conversation = (await conversations.createGroup(
        ownerAccountId: userId.value,
        name: 'Test group',
      )).value.id;
      privateConversation = (await conversations.createGroup(
        ownerAccountId: userId.value,
        name: 'Private group',
      )).value.id;
    });

    setUp(() async {
      final user = (await host.auth.login(
        userId,
        password,
        deviceName: 'test',
      )).value;
      token = user.accessToken;
      deviceId = user.deviceId;
      adminToken = (await host.auth.login(
        adminId,
        password,
        deviceName: 'admin',
      )).value.accessToken;
    });

    tearDownAll(() async {
      await host.shutdown();
      await dataDir.delete(recursive: true);
    });

    Map<String, String> authed() => {'authorization': 'Bearer $token'};
    String path(String pattern, String conv) =>
        pattern.replaceFirst('{conversationId}', conv);

    test('默认宿主只接受已登录设备提交的诊断事件', () async {
      final event = ClientDiagnosticEvent(
        atMs: DateTime.utc(2026, 11, 13, 6).millisecondsSinceEpoch,
        module: 'app',
        code: 'ready',
        version: '1.3.2+15',
      );
      Future<HostResponse> send(
        Map<String, String> headers,
        Map<String, Object> payload,
      ) => host.pipeline.handle(
        HostRequest(
          method: 'POST',
          path: Routes.clientDiagnostics,
          headers: headers,
          body: {
            'events': [payload],
          },
        ),
      );
      expect((await send({}, event.toUploadJson())).status, 401);
      expect((await send(authed(), event.toJson())).status, 400);
      expect((await send(authed(), event.toUploadJson())).json, {'accepted': 1});
    });

    test('health 公开可用', () async {
      final res = await host.pipeline.handle(
        HostRequest(method: 'GET', path: Routes.health),
      );
      expect(res.status, 200);
    });

    test('Android 可匿名读取宿主协议与已装配功能模块', () async {
      final res = await host.pipeline.handle(
        HostRequest(method: 'GET', path: Routes.hostCompatibility),
      );
      expect(res.status, 200);
      expect(res.json, isA<Map<String, Object?>>());
      final metadata = res.json as Map<String, Object?>;
      expect(metadata.keys, {
        'hostVersion',
        'protocolVersion',
        'modules',
        'agentExecution',
      });
      expect(metadata['agentExecution'], 'retired');
      expect(metadata['hostVersion'], '0.1.0');
      expect(metadata['protocolVersion'], protocolVersion);
      expect(metadata['modules'], isA<List<Object?>>());
      final modules = metadata['modules'] as List<Object?>;
      expect(
        modules,
        containsAll(<String>[
          'accounts',
          'messages',
          'social',
          'group_tools',
          'voice',
          'voice_sessions',
          'moments',
          'world',
          'companion',
          'sticky_notes',
        ]),
      );
      expect(metadata, isNot(contains('services')));
      expect(metadata, isNot(contains('isHostMachine')));
    });

    test('host 信息只给管理员且管理响应不包含消息正文', () async {
      const secretBody = 'private message body excluded from admin metadata';
      final sent = await host.pipeline.handle(
        HostRequest(
          method: 'POST',
          path: path(Routes.messages, privateConversation),
          headers: authed(),
          body: {
            'clientMsgId': 'private-1',
            'kind': 'text',
            'body': {'text': secretBody},
          },
        ),
      );
      expect(sent.status, 200);
      final user = await host.pipeline.handle(
        HostRequest(method: 'GET', path: Routes.hostInfo, headers: authed()),
      );
      expect(user.status, 403);
      final escalation = await host.pipeline.handle(
        HostRequest(
          method: 'POST',
          path: Routes.adminAccounts,
          headers: authed(),
          body: {
            'displayName': 'Escalated',
            'password': password,
            'isAdmin': true,
          },
        ),
      );
      expect(escalation.status, 403);
      final admin = await host.pipeline.handle(
        HostRequest(
          method: 'GET',
          path: Routes.hostInfo,
          headers: {'authorization': 'Bearer $adminToken'},
        ),
      );
      expect(admin.status, 200);
      expect((admin.json as Map)['modules'], [
        'system',
        'storage',
        'accounts',
        'admin_audit',
        'admin_usage',
        'messages',
        'attachments',
        'social',
        'group_tools',
        'moments',
        'message_seq_gap_upgrade',
        'reference_upgrade',
        'world',
        'models',
        'owner_files',
        'agent_history',
        'agent_execution',
        'memory_recall_maintenance',
        'voice',
        'voice_sessions',
        'social_level',
        'group_rules',
        'owner_ai_reply_status',
        'owner_reply_preferences',
        'owner_memory_notes',
        'owner_auto_memory',
        'owner_semantic_memory',
        'owner_history_backfill',
        'owner_about_me_context',
        'owner_memory_library',
        'owner_conversation_summary',
        'owner_visibility',
        'owner_noreply',
        'owner_meme_library',
        'owner_history_context',
        'owner_recall_authorization',
        'owner_diary_material',
        'owner_image_vision',
        'companion',
        'sticky_notes',
        'brain',
        'android_private_chat',
        'owner_rule_greeting',
        'owner_model_proactive',
        'persona',
        'life',
        'image_producers',
        'creative_authorization',
        'goals',
        'creative_reports',
        'creative_radio',
        'time_capsules',
        'canvas',
        'voicemail',
        'mood',
        'hosting',
        'gifts',
        'museum',
        'theater',
        'lifecycle',
        'app_update',
        'vrm',
        'owner_direct_turns',
        'documents',
        'document_delivery',
        // R3/N2 push bindings, delivery timeline and receipts.
        'push',
        'organism',
        'client_diagnostics',
      ]);
      final metadata = await host.pipeline.handle(
        HostRequest(
          method: 'GET',
          path: Routes.adminAccounts,
          headers: {'authorization': 'Bearer $adminToken'},
        ),
      );
      expect(metadata.status, 200);
      expect(
        jsonEncode([admin.json, metadata.json]),
        isNot(contains(secretBody)),
      );
      expect((admin.json as Map)['isHostMachine'], isFalse);
      final anonymous = await host.pipeline.handle(
        HostRequest(
          method: 'GET',
          path: Routes.hostInfo,
          principal: Principal(
            accountId: adminId.value,
            deviceId: deviceId.value,
            isAdmin: true,
          ),
        ),
      );
      expect(anonymous.status, 401);
    });

    // Reuse the real account/device fixture while varying trusted deployment
    // configuration, without opening a second database for each identity case.
    Future<Pipeline> systemPipeline(HostConfig config) async {
      final registry = Registry()..register(SystemModule(config: config));
      await registry.boot();
      addTearDown(registry.shutdown);
      return Pipeline(
        router: registry.router,
        authenticate: DbAuthenticator(host.auth).call,
      );
    }

    test('仅配置中指定的管理员设备被标记为宿主机', () async {
      final admin = (await host.auth.authenticate(adminToken))!;
      final configured = await systemPipeline(
        HostConfig.fromEnvironment({
          'JINGYU_HOST_ACCOUNT_ID': admin.accountId,
          'JINGYU_HOST_DEVICE_ID': admin.deviceId,
        }),
      );
      final matching = await configured.handle(
        HostRequest(
          method: 'GET',
          path: Routes.hostInfo,
          headers: {'authorization': 'Bearer $adminToken'},
        ),
      );
      expect(matching.status, 200);
      expect((matching.json as Map)['isHostMachine'], isTrue);

      final otherDevice = (await host.auth.login(
        adminId,
        password,
        deviceName: 'other admin device',
      )).value;
      final other = await configured.handle(
        HostRequest(
          method: 'GET',
          path: Routes.hostInfo,
          headers: {'authorization': 'Bearer ${otherDevice.accessToken}'},
          query: {'isHostMachine': 'true', 'deviceId': admin.deviceId},
          principal: admin,
        ),
      );
      expect(other.status, 200);
      expect((other.json as Map)['isHostMachine'], isFalse);

      final wrongAccount = await systemPipeline(
        HostConfig(hostAccountId: userId.value, hostDeviceId: admin.deviceId),
      );
      final mismatched = await wrongAccount.handle(
        HostRequest(
          method: 'GET',
          path: Routes.hostInfo,
          headers: {'authorization': 'Bearer $adminToken'},
        ),
      );
      expect(mismatched.status, 200);
      expect((mismatched.json as Map)['isHostMachine'], isFalse);

      final friendConfigured = await systemPipeline(
        HostConfig(hostAccountId: userId.value, hostDeviceId: deviceId.value),
      );
      final friend = await friendConfigured.handle(
        HostRequest(
          method: 'GET',
          path: Routes.hostInfo,
          headers: authed(),
          principal: admin,
        ),
      );
      expect(friend.status, 403);

      final session = (await host.auth.scope(adminToken)).value;
      expect(
        (await session.devices.revoke(
          adminId,
          DeviceId.parse(admin.deviceId),
        )).isOk,
        isTrue,
      );
      final revoked = await configured.handle(
        HostRequest(
          method: 'GET',
          path: Routes.hostInfo,
          headers: {'authorization': 'Bearer $adminToken'},
          principal: admin,
        ),
      );
      expect(revoked.status, 401);
    });

    test('不完整或空白的宿主身份配置不会授予能力', () async {
      final admin = (await host.auth.authenticate(adminToken))!;
      for (final env in <Map<String, String>>[
        {'JINGYU_HOST_ACCOUNT_ID': admin.accountId},
        {'JINGYU_HOST_DEVICE_ID': admin.deviceId},
        {'JINGYU_HOST_ACCOUNT_ID': '', 'JINGYU_HOST_DEVICE_ID': ''},
        {'JINGYU_HOST_ACCOUNT_ID': ' ', 'JINGYU_HOST_DEVICE_ID': ' '},
      ]) {
        final configured = await systemPipeline(
          HostConfig.fromEnvironment(env),
        );
        final response = await configured.handle(
          HostRequest(
            method: 'GET',
            path: Routes.hostInfo,
            headers: {'authorization': 'Bearer $adminToken'},
          ),
        );
        expect(response.status, 200);
        expect((response.json as Map)['isHostMachine'], isFalse);
      }
    });

    test('模型进程路径与宿主身份配置可同时读取', () {
      final config = HostConfig.fromEnvironment({
        'JINGYU_MODEL_WORKER_EXECUTABLE': 'trusted-dart',
        'JINGYU_MODEL_WORKER_PATH': 'trusted-worker.dart',
        'JINGYU_HOST_ACCOUNT_ID': adminId.value,
        'JINGYU_HOST_DEVICE_ID': deviceId.value,
      });
      expect(config.modelWorkerExecutable, 'trusted-dart');
      expect(config.modelWorkerPath, 'trusted-worker.dart');
      expect(config.hostAccountId, adminId.value);
      expect(config.hostDeviceId, deviceId.value);
    });

    test(
      'authenticated per-device ack is monotonic, head-clamped and membership-scoped',
      () async {
        final ackConversation =
            (await host.registry.services
                    .get<ConversationService>()
                    .createGroup(
                      ownerAccountId: userId.value,
                      name: 'ACK group',
                    ))
                .value
                .id;
        Future<HostResponse> send(String bearer, Object? body) =>
            host.pipeline.handle(
              HostRequest(
                method: 'POST',
                path: path(Routes.messageAck, ackConversation),
                headers: {'authorization': 'Bearer $bearer'},
                body: body,
              ),
            );
        final anonymousAck = await host.pipeline.handle(
          HostRequest(
            method: 'POST',
            path: path(Routes.messageAck, ackConversation),
            body: {'seq': 0},
          ),
        );
        expect(anonymousAck.status, 401);

        final otherDevice = (await host.auth.login(
          userId,
          password,
          deviceName: 'second device',
        )).value;
        Future<HostResponse> post(String id) => host.pipeline.handle(
          HostRequest(
            method: 'POST',
            path: path(Routes.messages, ackConversation),
            headers: authed(),
            body: {
              'clientMsgId': id,
              'kind': 'text',
              'body': {'text': id},
            },
          ),
        );
        await post('ack-one');
        await post('ack-two');

        expect((await send(token, {'seq': 2})).status, 200);
        expect((await send(otherDevice.accessToken, {'seq': 1})).json, {
          'acknowledgedSeq': 1,
        });
        expect((await send(token, {'seq': 1})).json, {'acknowledgedSeq': 2});
        expect((await send(token, {'seq': 999})).json, {'acknowledgedSeq': 2});

        for (final body in [
          null,
          [],
          {},
          {'seq': '2'},
          {'seq': 1.5},
          {'seq': -1},
          {'seq': 1, 'deviceId': 'spoof'},
        ]) {
          expect((await send(token, body)).status, 400, reason: '$body');
        }
        expect((await send('revoked', {'seq': 1})).status, 401);

        final group =
            (await host.registry.services
                    .get<ConversationService>()
                    .createGroup(
                      ownerAccountId: adminId.value,
                      name: 'Other group',
                    ))
                .value
                .id;
        final denied = await host.pipeline.handle(
          HostRequest(
            method: 'POST',
            path: path(Routes.messageAck, group),
            headers: authed(),
            body: {'seq': 1},
          ),
        );
        expect(denied.status, 404);
      },
    );

    test('message ack requires an authenticated session', () async {
      final anonymous = await host.pipeline.handle(
        HostRequest(
          method: 'POST',
          path: path(Routes.messageAck, conversation),
          body: {'seq': 0},
        ),
      );
      expect(anonymous.status, 401);
    });

    test('发送 → 幂等重发 → 差集同步', () async {
      Future<HostResponse> post(String cmid) => host.pipeline.handle(
        HostRequest(
          method: 'POST',
          path: path(Routes.messages, conversation),
          headers: authed(),
          body: {
            'clientMsgId': cmid,
            'kind': 'text',
            'body': {'text': '刚浇完花'},
          },
        ),
      );

      final first = await post('cm-1');
      expect(first.status, 200);
      expect((first.json as Map)['duplicate'], isFalse);
      final again = await post('cm-1');
      expect((again.json as Map)['duplicate'], isTrue);
      await post('cm-2');

      final sync = await host.pipeline.handle(
        HostRequest(
          method: 'GET',
          path: path(Routes.sync, conversation),
          query: const {'afterSeq': '0'},
          headers: authed(),
        ),
      );
      final messages = (sync.json as Map)['messages'] as List;
      expect(messages.map((m) => (m as Map)['seq']), [1, 2]);
    });

    test(
      'joined history is enforced through default authenticated HTTP assembly',
      () async {
        final created = await host.pipeline.handle(
          HostRequest(
            method: 'POST',
            path: Routes.conversations,
            headers: authed(),
            body: {'name': 'Joined group', 'historyVisibility': 'joined'},
          ),
        );
        expect(created.status, 200);
        final id = (created.json as Map)['id'] as String;
        Future<HostResponse> post(String key) => host.pipeline.handle(
          HostRequest(
            method: 'POST',
            path: path(Routes.messages, id),
            headers: authed(),
            body: {
              'clientMsgId': key,
              'kind': 'text',
              'body': {'text': key},
            },
          ),
        );
        expect((await post('before-join-1')).status, 200);
        expect((await post('before-join-2')).status, 200);
        Future<HostResponse> sync(
          Map<String, String> headers, {
          int afterSeq = 0,
        }) => host.pipeline.handle(
          HostRequest(
            method: 'GET',
            path: path(Routes.sync, id),
            headers: headers,
            query: {'afterSeq': '$afterSeq', 'limit': '1'},
          ),
        );
        final adminHeaders = {'authorization': 'Bearer $adminToken'};
        final denied = await sync(adminHeaders);
        expect(denied.status, 404);
        expect(denied.json, isNot(contains('firstVisibleSeq')));

        final ownerPage = await sync(authed());
        expect(ownerPage.status, 200);
        final ownerData = ownerPage.json as Map;
        expect(ownerData.keys, unorderedEquals(['messages', 'hasMore']));
        expect((ownerData['messages'] as List).map((m) => (m as Map)['seq']), [
          1,
        ]);
        final joined = await host.pipeline.handle(
          HostRequest(
            method: 'POST',
            path: Routes.conversationMembers.replaceFirst(
              '{conversationId}',
              id,
            ),
            headers: authed(),
            body: {'accountId': adminId.value},
          ),
        );
        expect(joined.status, 200);

        Future<void> expectJoinedPage({
          int afterSeq = 0,
          required List<int> sequences,
          required List<String> texts,
          required bool hasMore,
        }) async {
          final response = await sync(adminHeaders, afterSeq: afterSeq);
          expect(response.status, 200);
          final data = response.json as Map;
          final messages = (data['messages'] as List)
              .cast<Map<String, Object?>>();
          expect(data['firstVisibleSeq'], 3, reason: 'afterSeq=$afterSeq');
          expect(messages.map((message) => message['seq']), sequences);
          expect(
            messages.map((message) => (message['body'] as Map)['text']),
            texts,
          );
          expect(data['hasMore'], hasMore);
        }

        await expectJoinedPage(sequences: [], texts: [], hasMore: false);
        expect((await post('after-join-1')).status, 200);
        expect((await post('after-join-2')).status, 200);
        await expectJoinedPage(
          sequences: [3],
          texts: ['after-join-1'],
          hasMore: true,
        );
        await expectJoinedPage(
          afterSeq: 3,
          sequences: [4],
          texts: ['after-join-2'],
          hasMore: false,
        );
        await expectJoinedPage(
          afterSeq: 4,
          sequences: [],
          texts: [],
          hasMore: false,
        );
        final lists = await host.pipeline.handle(
          HostRequest(
            method: 'GET',
            path: Routes.conversations,
            headers: {'authorization': 'Bearer $adminToken'},
          ),
        );
        expect(lists.status, 200);
        expect(
          ((lists.json as Map)['conversations'] as List).any(
            (c) => (c as Map)['id'] == id,
          ),
          isTrue,
        );
      },
    );

    test('未登录 401；坏请求体 400；吊销后立即失效', () async {
      final anon = await host.pipeline.handle(
        HostRequest(method: 'POST', path: path(Routes.messages, conversation)),
      );
      expect(anon.status, 401);
      final bad = await host.pipeline.handle(
        HostRequest(
          method: 'POST',
          path: path(Routes.messages, conversation),
          headers: authed(),
          body: {'kind': 'nope'},
        ),
      );
      expect(bad.status, 400);
      final revoke = await host.pipeline.handle(
        HostRequest(
          method: 'POST',
          path: Routes.authDeviceRevoke.replaceFirst(
            '{deviceId}',
            deviceId.value,
          ),
          headers: authed(),
        ),
      );
      expect(revoke.status, 200);
      final revoked = await host.pipeline.handle(
        HostRequest(
          method: 'GET',
          path: path(Routes.sync, conversation),
          headers: authed(),
        ),
      );
      expect(revoked.status, 401);
    });
  });

  group('真实端口冒烟', () {
    test('transport peer ignores spoofed forwarding headers', () async {
      final router = Router()
        ..get(
          '/peer/{id}',
          (request) async => HostResponse.ok({'peer': request.remoteAddress}),
          access: Access.public,
        );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = serve(
        server,
        Pipeline(router: router, authenticate: (_) async => null),
      );
      final client = HttpClient();
      try {
        for (var i = 0; i < 5; i++) {
          final request = await client.get(
            '127.0.0.1',
            server.port,
            '/peer/$i',
          );
          request.headers.set('x-forwarded-for', '203.0.113.8');
          request.headers.set('forwarded', 'for=203.0.113.9');
          final response = await request.close();
          expect(response.statusCode, 200);
          final payload =
              jsonDecode(await utf8.decoder.bind(response).join()) as Map;
          expect(payload['peer'], '127.0.0.1', reason: 'request $i');
        }
      } finally {
        client.close(force: true);
        await server.close(force: true);
        await serving;
      }
    });
    test('transport peer survives reading a JSON POST body', () async {
      final router = Router()
        ..post(
          '/peer/{id}',
          (request) async => HostResponse.ok({
            'peer': request.remoteAddress,
            'body': request.body,
          }),
          access: Access.public,
        );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = serve(
        server,
        Pipeline(router: router, authenticate: (_) async => null),
      );
      final client = HttpClient();
      try {
        final request = await client.post('127.0.0.1', server.port, '/peer/42');
        request.headers.contentType = ContentType.json;
        request.headers.set('x-forwarded-for', '203.0.113.8');
        request.headers.set('forwarded', 'for=203.0.113.9');
        request.write(jsonEncode({'accountId': 'test-account'}));
        final response = await request.close();
        expect(response.statusCode, 200);
        final payload =
            jsonDecode(await utf8.decoder.bind(response).join()) as Map;
        expect(payload['body'], {'accountId': 'test-account'});
        expect(payload['peer'], '127.0.0.1');
      } finally {
        client.close(force: true);
        await server.close(force: true);
        await serving;
      }
    });
    test('HttpServer 上 health 返回 200', () async {
      final dataDir = await Directory.systemTemp.createTemp('jingyu-health-');
      final host = await buildHost(config: HostConfig(dataDir: dataDir.path));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = serve(server, host.pipeline);
      final client = HttpClient();
      try {
        final req = await client.get('127.0.0.1', server.port, Routes.health);
        final res = await req.close();
        expect(res.statusCode, 200);
        await res.drain<void>();
      } finally {
        client.close(force: true);
        await server.close(force: true);
        await serving;
        await host.shutdown();
        await dataDir.delete(recursive: true);
      }
    });
  });
}
