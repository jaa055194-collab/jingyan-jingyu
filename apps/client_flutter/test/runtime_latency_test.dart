import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import 'runtime_auth_test.dart' show Fixture;

const _group = 'group';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'a peer message reaches the open chat without waiting for the slow refresh',
    () async {
      final host = await _Host.start();
      final runtime = await host.open();
      await runtime.selectConversation(_group);
      runtime.setChatVisible(true);
      expect(runtime.messages, isEmpty);
      final listReadsBefore = host.conversationListReads;

      host.appendPeerMessage('peer hello');
      final elapsed = Stopwatch()..start();
      await _waitFor(
        () => runtime.messages.any((message) => message.text == 'peer hello'),
        timeout: const Duration(seconds: 4),
      );
      elapsed.stop();

      expect(runtime.messages.single.text, 'peer hello');
      expect(
        elapsed.elapsed,
        lessThan(const Duration(seconds: 3)),
        reason: 'the foreground read must not wait for the 15 s full refresh',
      );
      expect(
        host.conversationListReads,
        listReadsBefore,
        reason: 'a full refresh (host info + list) is not needed to receive',
      );
    },
  );

  test(
    'a locked or backgrounded app does not keep reading the open chat',
    () async {
      final host = await _Host.start();
      final runtime = await host.open();
      await runtime.selectConversation(_group);
      runtime.setChatVisible(true);
      host.appendPeerMessage('while visible');
      await _waitFor(
        () =>
            runtime.messages.any((message) => message.text == 'while visible'),
        timeout: const Duration(seconds: 4),
      );

      // Background: the same lifecycle callback the platform binding invokes.
      runtime.didChangeAppLifecycleState(AppLifecycleState.paused);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      final reads = host.syncReads;
      host.appendPeerMessage('while backgrounded');
      await Future<void>.delayed(const Duration(milliseconds: 2600));
      expect(host.syncReads, reads, reason: 'no background polling');
      expect(
        runtime.messages.any((message) => message.text == 'while backgrounded'),
        isFalse,
      );
    },
  );

  test('a covered chat is left to the periodic refresh', () async {
    final host = await _Host.start();
    final runtime = await host.open();
    await runtime.selectConversation(_group);
    runtime.setChatVisible(false);
    final reads = host.syncReads;
    host.appendPeerMessage('while covered');
    await Future<void>.delayed(const Duration(milliseconds: 2600));
    expect(host.syncReads, reads, reason: 'no polling without a visible chat');
    expect(
      runtime.messages.any((message) => message.text == 'while covered'),
      isFalse,
    );
  });

  test(
    'appearance preferences apply in one notification and persist',
    () async {
      final host = await _Host.start();
      final runtime = await host.open();
      final notifications = <String>[];
      runtime.addListener(() {
        notifications.add('busy=${runtime.busy}');
      });

      await runtime.setFontScale(1.3);
      expect(runtime.fontScale, 1.3);
      expect(runtime.busy, isFalse);
      expect(notifications, [
        'busy=false',
      ], reason: 'one immediate rebuild, not a busy-start and busy-end pair');

      await runtime.setThemeMode(ThemeMode.dark);
      expect(runtime.themeMode, ThemeMode.dark);
      expect(notifications, ['busy=false', 'busy=false']);

      // The next launch reads the same device settings section.
      final settings = jsonDecode(
        await File('${host.fixture.root.path}/settings.json').readAsString(),
      ) as Map<String, Object?>;
      final preferences = settings['preferences'] as Map<String, Object?>;
      expect(preferences['fontScale'], 1.3);
      expect(preferences['theme'], 'dark');
    },
  );
}

Future<void> _waitFor(
  bool Function() condition, {
  required Duration timeout,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

class _Host {
  _Host(this.fixture);

  final Fixture fixture;
  final _messages = <String, List<Map<String, Object?>>>{};
  int conversationListReads = 0;
  int syncReads = 0;

  static Future<_Host> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = _Host(fixture);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    return host;
  }

  Future<ClientRuntime> open() async {
    final runtime = ClientRuntime();
    addTearDown(runtime.dispose);
    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    expect(runtime.authenticated, isTrue);
    expect(runtime.online, isTrue);
    return runtime;
  }

  void appendPeerMessage(String text) {
    final rows = _messages.putIfAbsent(_group, () => []);
    final seq = rows.length + 1;
    rows.add({
      'conversationId': _group,
      'messageId': 'peer-$seq',
      'seq': seq,
      'senderId': 'bob',
      'kind': MessageKind.text.wire,
      'body': {'text': text},
      'sentAt': '2026-12-03T00:00:00Z',
    });
  }

  Future<void> serve(HttpRequest request) async {
    switch ((request.method, request.uri.path)) {
      case ('GET', Routes.hostInfo):
        return fixture.reply(request, {'error': 'forbidden'}, status: 403);
      case ('GET', Routes.conversations):
        conversationListReads++;
        return fixture.reply(request, {
          'conversations': [
            {'id': _group, 'name': 'Group', 'ownerAccountId': 'alice'},
          ],
        });
      case ('GET', Routes.directConversations):
        return fixture.reply(request, {'conversations': []});
      case ('GET', '/api/v1/conversations/$_group/sync'):
        syncReads++;
        final after = int.parse(request.uri.queryParameters['afterSeq']!);
        return fixture.reply(request, {
          'messages': [
            for (final row
                in _messages[_group] ?? const <Map<String, Object?>>[])
              if ((row['seq'] as int) > after) row,
          ],
          'hasMore': false,
        });
      case ('POST', '/api/v1/conversations/$_group/messages'):
        // A submit only acknowledges; the canonical row is read back by sync.
        return fixture.reply(request, {'duplicate': false});
      case ('POST', '/api/v1/conversations/$_group/ack'):
        return fixture.reply(request, {});
      default:
        return fixture.reply(request, {'error': 'not_found'}, status: 404);
    }
  }
}
