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

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    if (path == _policyPath) return policy;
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
}
