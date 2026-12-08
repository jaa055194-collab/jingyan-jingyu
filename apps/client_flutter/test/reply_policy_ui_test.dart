import 'package:client_flutter/features/ai_config/reply_policy_card.dart';
import 'package:client_flutter/features/ai_config/skipped_messages_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/reply_policy_api.dart';
import 'package:client_flutter/net/skipped_messages_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _ai = 'profile-a';
const _policyPath = '/api/v1/ai-profiles/profile-a/reply-policy';
const _skippedPath = '/api/v1/ai-profiles/profile-a/skipped-messages';

Map<String, Object?> policyJson({
  String policy = 'judge',
  bool force = true,
  int revision = 0,
  int skipped = 0,
}) => {
  'policy': policy,
  'forceAfterSkips': force,
  'revision': revision,
  'skippedSinceReply': skipped,
};

Map<String, Object?> skippedJson({
  Object? id = 1,
  String at = '2026-11-30T02:00:00.000Z',
  String reason = '这条像重复刷屏',
}) => {
  'id': id,
  'at': at,
  'conversationId': 'conversation-1',
  'senderAccountId': 'account-1',
  'reason': reason,
  'policy': 'judge',
};

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://reply-ui.invalid'), 'synthetic');

  Map<String, Object?> policy = policyJson();
  List<Map<String, Object?>> skipped = [skippedJson()];
  final policyWrites = <Map<String, Object?>>[];
  final clearCalls = <String>[];

  /// Injected read failures: a [HostRequestException] for 4xx/5xx, a
  /// [FormatException] for an unparseable host response, or a [StateError]
  /// for a transport-level failure.
  Object? policyReadError;
  Object? skippedReadError;

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    if (path == _policyPath) {
      final error = policyReadError;
      if (error != null) throw error;
      return policy;
    }
    throw HostRequestException(
      const Failure(FailureCode.notFound, 'synthetic'),
    );
  }

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    if (path != _skippedPath) {
      throw HostRequestException(
        const Failure(FailureCode.notFound, 'synthetic'),
      );
    }
    final error = skippedReadError;
    if (error != null) throw error;
    return {'items': skipped, 'total': skipped.length};
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (path == _policyPath && method == 'PUT') {
      policyWrites.add(Map.unmodifiable(body!));
      if (body['expectedRevision'] != policy['revision']) {
        throw HostRequestException(
          const Failure(FailureCode.conflict, 'synthetic'),
        );
      }
      policy = {
        'policy': body['policy'],
        'forceAfterSkips': body['forceAfterSkips'],
        'revision': (policy['revision']! as int) + 1,
        'skippedSinceReply': policy['skippedSinceReply'],
      };
      return policy;
    }
    if (path == _skippedPath && method == 'DELETE') {
      clearCalls.add(path);
      final count = skipped.length;
      skipped = [];
      return {'cleared': count};
    }
    throw HostRequestException(
      const Failure(FailureCode.invalidArgument, 'synthetic'),
    );
  }
}

Finder _key(String id) => find.byKey(Key(id));

Future<void> _tap(WidgetTester tester, String id) async {
  final finder = _key(id);
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _pumpCard(WidgetTester tester, _FakeConnection host) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ReplyPolicyCard(
            api: ReplyPolicyApi(host),
            skippedMessages: SkippedMessagesApi(host),
            profileId: _ai,
            aiLabel: '示例 A',
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  late _FakeConnection host;
  setUp(() {
    host = _FakeConnection();
  });
  tearDown(() async {
    await host.close();
  });

  testWidgets('reads current policy then saves an explicit change', (t) async {
    await _pumpCard(t, host);
    expect(find.text('尚未读取宿主回不回设置。'), findsOneWidget);
    await _tap(t, 'reply-policy-read');
    expect(find.textContaining('当前策略：她自己判断'), findsOneWidget);
    expect(find.textContaining('自上次回复以来没有略过记录'), findsOneWidget);

    await _tap(t, 'reply-policy-always');
    expect(t.widget<FilledButton>(_key('reply-policy-save')).onPressed, isNotNull);
    await _tap(t, 'reply-policy-save');
    expect(find.text('确认改为「每句都回」？'), findsOneWidget);
    expect(host.policyWrites, isEmpty);
    await _tap(t, 'reply-policy-cancel');
    expect(host.policyWrites, isEmpty);

    await _tap(t, 'reply-policy-save');
    await _tap(t, 'reply-policy-confirm');
    expect(host.policyWrites.single, {
      'policy': 'always',
      'forceAfterSkips': true,
      'expectedRevision': 0,
    });
    expect(find.text('回不回设置已保存。'), findsOneWidget);
  });

  testWidgets('conflict is reported and requires re-read', (t) async {
    await _pumpCard(t, host);
    await _tap(t, 'reply-policy-read');
    // Simulate another writer advancing the revision behind the page.
    host.policy = {...host.policy, 'revision': 3};
    await _tap(t, 'reply-policy-always');
    await _tap(t, 'reply-policy-save');
    await _tap(t, 'reply-policy-confirm');
    expect(find.textContaining('策略已被其他操作修改'), findsOneWidget);
    expect(find.textContaining('请重新读取并再次确认'), findsOneWidget);
  });

  testWidgets('force-after-skips can be turned off and saved', (t) async {
    await _pumpCard(t, host);
    await _tap(t, 'reply-policy-read');
    await _tap(t, 'reply-policy-force');
    await _tap(t, 'reply-policy-save');
    await _tap(t, 'reply-policy-confirm');
    expect(host.policyWrites.single['forceAfterSkips'], false);
  });

  testWidgets('opens the skipped messages list with time and reason', (t) async {
    await _pumpCard(t, host);
    await _tap(t, 'reply-policy-read');
    await _tap(t, 'reply-policy-skipped');
    expect(find.text('她略过的消息 · 示例 A'), findsOneWidget);
    expect(find.textContaining('这条像重复刷屏'), findsOneWidget);
    expect(find.textContaining('account-1'), findsOneWidget);
    expect(find.textContaining('共 1 条'), findsOneWidget);
  });

  testWidgets('clears skipped messages only after confirmation', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SkippedMessagesScreen(
          api: SkippedMessagesApi(host),
          profileId: _ai,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'skipped-messages-clear');
    expect(find.text('确认清除全部略过记录？此操作不可撤销。'), findsOneWidget);
    expect(host.clearCalls, isEmpty);
    await _tap(tester, 'skipped-messages-clear-confirm');
    expect(host.clearCalls, [_skippedPath]);
    expect(find.textContaining('已清除 1 条'), findsOneWidget);
    expect(find.byKey(const Key('skipped-messages-empty')), findsOneWidget);
  });

  testWidgets('read failure stays honest and offers retry', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SkippedMessagesScreen(
          api: SkippedMessagesApi(host),
          profileId: 'missing-profile',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('skipped-messages-problem')), findsOneWidget);
    expect(find.byKey(const Key('skipped-messages-retry')), findsOneWidget);
  });

  for (final (name, expected) in [
    ('refused', '人格尚未初始化'),
    ('malformed', '宿主响应无法解析'),
    ('unavailable', '暂时无法读取'),
  ]) {
    testWidgets(
      '$name policy read names the real cause and keeps a retry button',
      (tester) async {
        await _pumpCard(tester, host);
        // A 4xx is a refusal (persona not initialized / no permission), a
        // parse failure is a version mismatch, and only transport failures
        // are "cannot read right now". None is "host may not support this".
        host.policyReadError = switch (name) {
          'refused' => HostRequestException(
            const Failure(FailureCode.forbidden, 'synthetic'),
          ),
          'malformed' => const FormatException('bad response'),
          _ => StateError('closed'),
        };
        await _tap(tester, 'reply-policy-read');
        expect(find.byKey(const Key('reply-policy-unavailable')), findsOneWidget);
        expect(find.textContaining(expected), findsOneWidget);
        expect(find.textContaining('宿主可能不支持'), findsNothing);
        // No dead end: the read button is still there and offers a retry.
        expect(find.text('重新读取'), findsOneWidget);
        expect(
          tester
              .widget<TextButton>(find.byKey(const Key('reply-policy-read')))
              .onPressed,
          isNotNull,
        );
        host.policyReadError = null;
        await _tap(tester, 'reply-policy-read');
        expect(find.textContaining('当前策略：她自己判断'), findsOneWidget);
        expect(find.byKey(const Key('reply-policy-unavailable')), findsNothing);
      },
    );
  }

  for (final (name, expected) in [
    ('refused', '人格尚未初始化'),
    ('malformed', '宿主响应无法解析'),
    ('unavailable', '暂时无法读取'),
  ]) {
    testWidgets('$name skipped-messages read stays honest and retryable', (
      tester,
    ) async {
      host.skippedReadError = switch (name) {
        'refused' => HostRequestException(
          const Failure(FailureCode.notFound, 'synthetic'),
        ),
        'malformed' => const FormatException('bad response'),
        _ => StateError('closed'),
      };
      await tester.pumpWidget(
        MaterialApp(
          home: SkippedMessagesScreen(
            api: SkippedMessagesApi(host),
            profileId: _ai,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('skipped-messages-problem')), findsOneWidget);
      expect(find.textContaining(expected), findsOneWidget);
      expect(find.textContaining('宿主可能不支持'), findsNothing);
      expect(find.byKey(const Key('skipped-messages-retry')), findsOneWidget);
      host.skippedReadError = null;
      await _tap(tester, 'skipped-messages-retry');
      expect(find.textContaining('共 1 条'), findsOneWidget);
      expect(find.byKey(const Key('skipped-messages-problem')), findsNothing);
    });
  }
}
