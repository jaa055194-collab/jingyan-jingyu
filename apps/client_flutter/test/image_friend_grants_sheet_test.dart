import 'dart:async';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/ai_config/image_friend_grants_sheet.dart';
import 'package:client_flutter/net/friends_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/image_generation_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

const _aiId = 'ai-profile-1';
const _ownerId = 'owner-1';
const _friend1 = 'friend-1';
const _orphan = 'friend-orphan';
const _grantsPath = '/api/v1/ai-profiles/$_aiId/image-generation/friend-grants';
const _friend1GrantPath = '$_grantsPath/$_friend1';
const _orphanGrantPath = '$_grantsPath/$_orphan';

Map<String, Object?> _friend(
  String accountId,
  String displayName, [
  String state = 'friends',
]) => {'accountId': accountId, 'displayName': displayName, 'state': state};

Map<String, Object?> _grant(String accountId, {bool active = false}) => {
  'ownerId': _ownerId,
  'aiProfileId': _aiId,
  'friendAccountId': accountId,
  'grantedBy': _ownerId,
  'grantedAt': '2026-12-07T01:02:03.000Z',
  'revokedBy': active ? null : _ownerId,
  'revokedAt': active ? null : '2026-12-07T01:03:03.000Z',
  'active': active,
};

class _Call {
  _Call(this.method, this.path, this.body, this.retryAuthentication);
  final String method;
  final String path;
  final Map<String, Object?> body;
  final bool retryAuthentication;
  String get key => '$method $path';
}

/// Receipt-shaped fake transport. Real FriendsApi and ImageGenerationApi
/// perform all parsing and validation; this fake only returns host payloads.
class _FakeHostConnection extends HostConnection {
  _FakeHostConnection() : super(Uri.parse('http://grants.invalid'), 'token');

  final List<_Call> calls = <_Call>[];
  List<Map<String, Object?>> friends = <Map<String, Object?>>[];
  List<Map<String, Object?>> grants = <Map<String, Object?>>[];
  bool failLoad = false;
  bool failMutation = false;
  Completer<void>? holdLoad;
  Completer<void>? holdMutation;

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    calls.add(_Call(method, path, const {}, retryAuthentication));
    final hold = holdLoad;
    if (hold != null) await hold.future;
    if (failLoad) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, 'unavailable'),
      );
    }
    if (method != 'GET' || path != Routes.friends) {
      throw StateError('unexpected $method $path');
    }
    return friends;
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
    final call = _Call(
      method,
      path,
      Map<String, Object?>.unmodifiable(body ?? const {}),
      retryAuthentication,
    );
    calls.add(call);
    if (method == 'GET' && path == _grantsPath) {
      final hold = holdLoad;
      if (hold != null) await hold.future;
      if (failLoad) {
        throw const HostRequestException(
          Failure(FailureCode.unavailable, 'unavailable'),
        );
      }
      return {'grants': grants};
    }
    if ((method == 'PUT' || method == 'DELETE') &&
        (path == _friend1GrantPath || path == _orphanGrantPath)) {
      final hold = holdMutation;
      if (hold != null) await hold.future;
      if (failMutation) {
        throw const HostRequestException(
          Failure(FailureCode.forbidden, 'forbidden'),
        );
      }
      final accountId = path == _friend1GrantPath ? _friend1 : _orphan;
      final updated = _grant(accountId, active: method == 'PUT');
      grants = [
        for (final grant in grants)
          if (grant['friendAccountId'] != accountId) grant,
        updated,
      ];
      return updated;
    }
    throw StateError('unexpected $method $path');
  }
}

Future<void> _openSheet(
  WidgetTester tester,
  _FakeHostConnection connection, {
  bool Function()? isCurrent,
  bool settle = true,
  double textScale = 1,
  double width = 375,
  void Function(String friendAccountId)? onGenerateForFriend,
}) async {
  tester.view.physicalSize = Size(width, 812);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final imageGeneration = ImageGenerationApi(connection);
  final friends = FriendsApi(connection);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: Scaffold(
            body: FilledButton(
              onPressed: () => showImageFriendGrantsSheet(
                context,
                imageGeneration: imageGeneration,
                friends: friends,
                aiProfileId: _aiId,
                isCurrent: isCurrent,
                onGenerateForFriend: onGenerateForFriend,
              ),
              child: const Text('open grants'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open grants'));
  await tester.pump();
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

Finder _toggle(String accountId) =>
    find.byKey(Key('image-friend-grant-toggle-$accountId'));

void main() {
  testWidgets(
    'active grant can open one-friend generation without regranting',
    (tester) async {
      final connection = _FakeHostConnection()
        ..friends = [_friend(_friend1, '好友一')]
        ..grants = [_grant(_friend1, active: true)];
      String? selected;
      await _openSheet(
        tester,
        connection,
        onGenerateForFriend: (friend) => selected = friend,
      );
      await tester.tap(find.byKey(const Key('image-friend-generate-friend-1')));
      await tester.pumpAndSettle();
      expect(selected, _friend1);
      expect(find.byKey(const Key('image-friend-grants-sheet')), findsNothing);
    },
  );

  testWidgets('open loads once and shows only accepted plus active orphans', (
    tester,
  ) async {
    final connection = _FakeHostConnection()
      ..friends = [
        _friend(_friend1, '好友一'),
        _friend('friend-2', '好友二', 'incomingPending'),
        _friend('friend-3', '好友三', 'blocked'),
      ]
      ..grants = [
        _grant(_friend1),
        _grant('friend-2'),
        _grant('friend-3'),
        _grant(_orphan, active: true),
      ];
    await _openSheet(tester, connection);

    expect(connection.calls.map((call) => call.key), [
      'GET ${Routes.friends}',
      'GET $_grantsPath',
    ]);
    expect(find.text('允许这个 AI 向这位好友一对一私聊发送生成图'), findsOneWidget);
    expect(find.textContaining('不授权群聊或朋友圈发布'), findsOneWidget);
    expect(find.text('好友一'), findsOneWidget);
    expect(find.text('好友二'), findsNothing);
    expect(find.text('好友三'), findsNothing);
    expect(_toggle(_friend1), findsOneWidget);
    expect(tester.widget<SwitchListTile>(_toggle(_friend1)).value, isFalse);
    expect(_toggle(_orphan), findsOneWidget);
    expect(tester.widget<SwitchListTile>(_toggle(_orphan)).value, isTrue);
    expect(tester.getSize(_toggle(_friend1)).height, greaterThanOrEqualTo(48));
    expect(
      tester.getSize(find.byKey(const Key('image-friend-grants-close'))).height,
      greaterThanOrEqualTo(48),
    );
  });

  testWidgets('explicit open exposes loading before either result is shown', (
    tester,
  ) async {
    final connection = _FakeHostConnection()
      ..friends = [_friend(_friend1, '好友一')]
      ..holdLoad = Completer<void>();
    await _openSheet(tester, connection, settle: false);

    expect(
      find.byKey(const Key('image-friend-grants-loading')),
      findsOneWidget,
    );
    expect(_toggle(_friend1), findsNothing);
    connection.holdLoad!.complete();
    await tester.pumpAndSettle();
    expect(_toggle(_friend1), findsOneWidget);
  });

  testWidgets('load failure is honest and retries only on explicit tap', (
    tester,
  ) async {
    final connection = _FakeHostConnection()
      ..friends = [_friend(_friend1, '好友一')]
      ..failLoad = true;
    await _openSheet(tester, connection);

    expect(find.byKey(const Key('image-friend-grants-error')), findsOneWidget);
    expect(connection.calls, hasLength(2));
    await tester.pump();
    expect(connection.calls, hasLength(2));

    connection.failLoad = false;
    await tester.tap(find.byKey(const Key('image-friend-grants-retry')));
    await tester.pumpAndSettle();
    expect(_toggle(_friend1), findsOneWidget);
    expect(connection.calls, hasLength(4));
  });

  testWidgets('no accepted friend or active grant produces an empty state', (
    tester,
  ) async {
    final connection = _FakeHostConnection()
      ..friends = [_friend('friend-2', '好友二', 'outgoingPending')]
      ..grants = [_grant('friend-2')];
    await _openSheet(tester, connection);

    expect(find.byKey(const Key('image-friend-grants-empty')), findsOneWidget);
    expect(_toggle('friend-2'), findsNothing);
  });

  testWidgets('grant requires confirmation and updates only that friend', (
    tester,
  ) async {
    final connection = _FakeHostConnection()
      ..friends = [_friend(_friend1, '好友一')];
    await _openSheet(tester, connection);

    await tester.tap(_toggle(_friend1));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('image-friend-grants-confirm')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const Key('image-friend-grants-confirm-cancel')),
    );
    await tester.pumpAndSettle();
    expect(connection.calls, hasLength(2));

    await tester.tap(_toggle(_friend1));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('image-friend-grants-confirm-accept')),
    );
    await tester.pumpAndSettle();

    final writes = connection.calls.where(
      (call) => call.key == 'PUT $_friend1GrantPath',
    );
    expect(writes, hasLength(1));
    expect(writes.single.body, isEmpty);
    expect(writes.single.retryAuthentication, isFalse);
    expect(tester.widget<SwitchListTile>(_toggle(_friend1)).value, isTrue);
    expect(find.byKey(const Key('image-friend-grants-notice')), findsOneWidget);
  });

  testWidgets('active orphan remains available for confirmed revocation', (
    tester,
  ) async {
    final connection = _FakeHostConnection()
      ..grants = [_grant(_orphan, active: true)];
    await _openSheet(tester, connection);

    expect(_toggle(_orphan), findsOneWidget);
    await tester.tap(_toggle(_orphan));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('image-friend-grants-confirm-accept')),
    );
    await tester.pumpAndSettle();

    final writes = connection.calls.where(
      (call) => call.key == 'DELETE $_orphanGrantPath',
    );
    expect(writes, hasLength(1));
    expect(writes.single.retryAuthentication, isFalse);
    expect(_toggle(_orphan), findsNothing);
    expect(find.byKey(const Key('image-friend-grants-empty')), findsOneWidget);
  });

  testWidgets('mutation failure is visible and never automatically replayed', (
    tester,
  ) async {
    final connection = _FakeHostConnection()
      ..friends = [_friend(_friend1, '好友一')]
      ..failMutation = true;
    await _openSheet(tester, connection);

    await tester.tap(_toggle(_friend1));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('image-friend-grants-confirm-accept')),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('image-friend-grants-error')), findsOneWidget);
    expect(
      connection.calls.where((call) => call.key == 'PUT $_friend1GrantPath'),
      hasLength(1),
    );
    expect(tester.widget<SwitchListTile>(_toggle(_friend1)).value, isFalse);
    await tester.pump();
    expect(connection.calls, hasLength(3));
  });

  testWidgets('mutation busy state disables every grant control', (
    tester,
  ) async {
    final connection = _FakeHostConnection()
      ..friends = [_friend(_friend1, '好友一')]
      ..holdMutation = Completer<void>();
    await _openSheet(tester, connection);

    await tester.tap(_toggle(_friend1));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('image-friend-grants-confirm-accept')),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.byKey(const Key('image-friend-grant-busy-$_friend1')),
      findsOneWidget,
    );
    expect(tester.widget<SwitchListTile>(_toggle(_friend1)).onChanged, isNull);
    await tester.tap(_toggle(_friend1));
    await tester.pump();
    expect(connection.calls, hasLength(3));

    connection.holdMutation!.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(_toggle(_friend1)).value, isTrue);
  });

  testWidgets('an already expired session opens no host request', (
    tester,
  ) async {
    final connection = _FakeHostConnection()
      ..friends = [_friend(_friend1, '好友一')];
    await _openSheet(tester, connection, isCurrent: () => false);

    expect(
      find.byKey(const Key('image-friend-grants-expired')),
      findsOneWidget,
    );
    expect(connection.calls, isEmpty);
    expect(_toggle(_friend1), findsNothing);
  });

  testWidgets('a late response cannot populate an expired session', (
    tester,
  ) async {
    var current = true;
    final connection = _FakeHostConnection()
      ..friends = [_friend(_friend1, '好友一')]
      ..holdLoad = Completer<void>();
    await _openSheet(
      tester,
      connection,
      isCurrent: () => current,
      settle: false,
    );

    current = false;
    connection.holdLoad!.complete();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('image-friend-grants-expired')),
      findsOneWidget,
    );
    expect(_toggle(_friend1), findsNothing);
    expect(connection.calls, hasLength(2));
  });

  testWidgets('mobile tablet and desktop widths do not overflow', (
    tester,
  ) async {
    for (final width in <double>[375, 768, 1280]) {
      final connection = _FakeHostConnection()
        ..friends = [_friend(_friend1, '好友一')];
      await _openSheet(tester, connection, width: width);

      expect(_toggle(_friend1), findsOneWidget, reason: '$width');
      expect(tester.takeException(), isNull, reason: '$width');
      await tester.tap(find.byKey(const Key('image-friend-grants-close')));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('large text keeps the sheet and controls usable', (tester) async {
    final connection = _FakeHostConnection()
      ..friends = [_friend(_friend1, '好友一')];
    await _openSheet(tester, connection, textScale: 2);

    expect(_toggle(_friend1), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(tester.getSize(_toggle(_friend1)).height, greaterThanOrEqualTo(48));
  });
}
