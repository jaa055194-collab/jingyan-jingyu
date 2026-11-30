import 'package:client_flutter/features/companion/proposal_inbox_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Map<String, Object?> Function(String path)? getter;
  Map<String, Object?> Function(String method, String path)? writer;
  final List<(String, String)> requests = [];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    requests.add((method, path));
    if (method == 'GET') {
      final json = getter?.call(path);
      if (json == null) throw StateError('unexpected GET $path');
      return json;
    }
    final json = writer?.call(method, path);
    if (json == null) throw StateError('unexpected $method $path');
    return json;
  }
}

Map<String, Object?> _inboxJson({Map<String, Object?>? metadata}) => {
  'items': [
    {
      'itemId': 'sticky_candidate:sticky-1',
      'type': 'sticky_candidate',
      'title': '她提议生成便利贴：周五交报告',
      'aiAccountId': 'ai-1',
      'detail': 'todo',
      'expiresAt': '2026-12-06T02:00:00.000Z',
      'createdAt': '2026-11-29T02:00:00.000Z',
      'metadata':
          metadata ??
          {
            'noteId': 'sticky-1',
            'kind': 'todo',
            'revision': 1,
            'dueAt': '2026-12-05T02:00:00.000Z',
          },
    },
  ],
  'counts': {
    'about_me': 0,
    'diary_share': 0,
    'commitment_candidate': 0,
    'sticky_candidate': 1,
  },
};

void main() {
  late _FixtureConnection connection;
  late CompanionApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = CompanionApi(connection);
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ProposalInboxScreen(
          api: api,
          aiAccountId: 'ai-1',
          aiDisplayName: '小鲸',
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('sticky candidate appears with its type, kind and expiry', (
    tester,
  ) async {
    connection.getter = (_) => _inboxJson();
    await pump(tester);
    expect(find.text('便利贴候选'), findsOneWidget);
    expect(find.textContaining('她提议生成便利贴'), findsOneWidget);
    expect(find.textContaining('待办'), findsWidgets);
    expect(find.textContaining('todo'), findsNothing);
    expect(find.textContaining('到期：'), findsOneWidget);
    expect(find.text('确认便利贴'), findsOneWidget);
    expect(find.textContaining('便利贴 1'), findsOneWidget);
    expect(
      find.byKey(const Key('inbox-item-sticky_candidate:sticky-1')),
      findsOneWidget,
    );
  });

  testWidgets('approve sticky candidate reuses the inbox decision route', (
    tester,
  ) async {
    connection.getter = (_) => _inboxJson();
    connection.writer = (method, path) {
      expect(method, 'POST');
      expect(
        path,
        '/api/v1/ai-profiles/ai-1/proposal-inbox/'
        'sticky_candidate%3Asticky-1',
      );
      expect(connection.requests.last.$1, 'POST');
      return {
        'status': 'approved',
        'applied': true,
        'note': {
          'id': 'sticky-1',
          'aiAccountId': 'ai-1',
          'conversationId': 'owner-ai-direct',
          'kind': 'todo',
          'text': '周五交报告',
          'quote': '周五要交报告',
          'sourceMessageIds': ['message-1'],
          'status': 'confirmed',
          'revision': 2,
          'boardRevision': 4,
          'dueAt': '2026-12-05T02:00:00.000Z',
          'utcOffsetMinutes': 480,
          'createdAt': '2026-11-29T02:00:00.000Z',
          'updatedAt': '2026-11-29T02:00:00.000Z',
          'decidedAt': '2026-11-29T02:00:00.000Z',
          'proposalExpiresAt': null,
          'upgradedCommitmentId': null,
          'reminderDeliveredAt': null,
        },
        'boardRevision': 4,
      };
    };
    await pump(tester);
    await tester.tap(
      find.byKey(
        const Key('inbox-approve-sticky_candidate:sticky-1'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('已同意'), findsOneWidget);
  });

  test('malformed sticky metadata is rejected rather than shown loosely', () async {
    connection.getter = (_) => _inboxJson(metadata: {'noteId': 'sticky-1'});
    await expectLater(api.inbox('ai-1'), throwsFormatException);
  });
}