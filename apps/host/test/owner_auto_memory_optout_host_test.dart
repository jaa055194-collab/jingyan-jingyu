/// A-08 默认宿主 observer 级回归：经默认装配的 AcceptedMessageFanout
/// （rules → ownerReplies → ownerAutoMemory → sticky）接收主人私聊文本后，
/// “别记”正文不得出现在数据库任何地方——不落 encrypted_memory、不建来源
/// 索引、不写检索/审计日志；阳性对照“记住…”仍被正常采集。
///
/// 真实 buildHost 默认模块图 + 真实 loopback HTTP + 真实 SQLite；
/// 无模型 worker（B2 诚实降级）、无外网、无真实用户数据。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'dispatch_idle_support.dart';

const _owner = 'optout-owner';
const _ai = 'optout-ai';
const _profile = 'optout-profile';
const _marker = '鲸鱼秘密-7391';
const _optOutText = '别记我的密码是 $_marker';
const _keepText = '记住我喜欢桂花';

void main() {
  test(
    'default host observer: 别记正文零落库且全库无明文，阳性对照仍采集',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'memory-optout-host-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final clock = FakeClock(DateTime.utc(2026, 12, 4, 10));
      final host = await buildHost(
        config: HostConfig(dataDir: directory.path),
        clock: clock,
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = serve(server, host.pipeline);
      final http = HttpClient()..findProxy = ((_) => 'DIRECT');
      addTearDown(() async {
        http.close(force: true);
        await server.close(force: true);
        await serving;
        final errors = await host.shutdown();
        expect(errors, isEmpty);
      });
      final db = host.registry.services.get<Database>();

      // 种子：owner + 本人 AI（含设备 bearer）。
      final random = Random.secure();
      final token = base64UrlEncode(
        List.generate(16, (_) => random.nextInt(256)),
      ).replaceAll('=', '');
      final now = clock.now().millisecondsSinceEpoch;
      String digest(String value) =>
          sha256.convert(utf8.encode(value)).toString();
      await host.auth.store.transaction((state) {
        state.accounts[_owner] = {
          'id': _owner,
          'displayName': 'Synthetic owner',
          'kind': 'human',
          'isAdmin': false,
          'disabled': false,
          'passwordHash': 'unused-fixture',
          'failedPasswords': 0,
          'lockedUntil': 0,
        };
        state.accounts[_ai] = {
          'id': _ai,
          'displayName': 'Synthetic AI',
          'kind': 'ai',
          'operator': _owner,
          'isAdmin': false,
          'disabled': false,
          'passwordHash': null,
          'failedPasswords': 0,
          'lockedUntil': 0,
        };
        state.devices['$_owner-device'] = {
          'id': '$_owner-device',
          'account': _owner,
          'deviceName': 'synthetic-device',
          'accessHash': digest(token),
          'refreshHash': digest('refresh-$token'),
          'accessExpires': now + const Duration(days: 30).inMilliseconds,
          'refreshExpires': now + const Duration(days: 60).inMilliseconds,
          'lastUsedAt': now,
        };
        return null;
      });
      await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [
        _profile,
        _ai,
      ]);

      Future<Map<String, Object?>> call(
        String method,
        String path, {
        Object? body,
        int expectedStatus = 200,
      }) async {
        final request = await http.openUrl(
          method,
          Uri.parse('http://127.0.0.1:${server.port}$path'),
        );
        request.followRedirects = false;
        request.headers.set('authorization', 'Bearer $token');
        if (body != null) {
          request.headers.contentType = ContentType.json;
          request.add(utf8.encode(jsonEncode(body)));
        }
        final response = await request.close();
        expect(response.statusCode, expectedStatus, reason: '$method $path');
        final bytes = await response.expand((chunk) => chunk).toList();
        return (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>();
      }

      // 开通本人 AI 私聊授权 + 模型绑定（TEST-NET 地址，不会真正出站）。
      final grant = await call(
        'POST',
        '/api/v1/ai-profiles/$_profile/direct-conversation',
        body: {'expectedRevision': 0},
      );
      final conversation = grant['conversationId']! as String;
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

      // 开启自动记忆。
      const settingsPath =
          '/api/v1/ai-profiles/$_profile/owner-auto-memory/settings';
      final settings = await call('GET', settingsPath);
      final target = settings['target']! as Map;
      await call(
        'PUT',
        settingsPath,
        body: {
          'expectedRevision': settings['revision'],
          'enabled': true,
          'expectedTargetToken': target['token'],
        },
      );

      Future<void> send(String clientId, String text) async {
        final accepted = await call(
          'POST',
          Routes.messages.replaceFirst('{conversationId}', conversation),
          body: {
            'clientMsgId': clientId,
            'kind': 'text',
            'body': {'text': text},
          },
        );
        expect(accepted['duplicate'], false);
        await waitForDispatchIdle(host);
      }

      // 先发送禁采文本，再发送阳性对照（证明 observer 确实跑过）。
      await send('optout-1', _optOutText);
      await send('optout-2', _keepText);

      // 等阳性对照落库（fanout 异步执行），最多 30 秒。
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      var captured = await db.query('SELECT * FROM encrypted_memory');
      while (captured.isEmpty) {
        if (DateTime.now().isAfter(deadline)) {
          fail('阳性对照未被采集，observer 链路未生效，无法证明禁采断言非空转');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        captured = await db.query('SELECT * FROM encrypted_memory');
      }
      // 给禁采文本的（错误）写入留出同样的时间窗，再断言总量。
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(
        await db.query('SELECT * FROM encrypted_memory'),
        hasLength(1),
        reason: '禁采文本不得产生第二条记忆',
      );
      expect(
        await db.query('SELECT * FROM memory_source_messages'),
        hasLength(1),
        reason: '禁采文本不得产生来源索引',
      );

      // 全库扫描：禁采 marker 与阳性正文都不得以明文出现在任何表。
      final tables = await db.query(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
      );
      for (final table in tables) {
        final name = table['name']! as String;
        final dump = jsonEncode(await db.query('SELECT * FROM "$name"'));
        expect(dump, isNot(contains(_marker)), reason: '$name 含禁采明文');
        expect(dump, isNot(contains('喜欢桂花')), reason: '$name 含记忆明文');
      }
      print('A08_HOST_OK optOutZeroWrite,positiveControlCaptured,dbScanClean');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}