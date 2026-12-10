import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

/// Favorites CRUD UI: create, tags/note edit and delete with confirmation.
/// Transport rules live in favorites_crud_api_test.dart.
class _FavoriteConnection extends HostConnection {
  _FavoriteConnection(this.rows)
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final List<Map<String, Object?>> rows;
  final reads = <String>[];
  final writes = <(String, String, Object?)>[];

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    reads.add(path);
    return {'favorites': rows};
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
    writes.add((method, path, body));
    return switch (method) {
      'POST' => {'id': 'fav-new', 'kind': 'text', 'title': body?['title']},
      'DELETE' => {'removed': true},
      _ => {
        'id': path.split('/').last,
        'tags': body?['tags'],
        'note': body?['note'],
      },
    };
  }
}

class _FavoriteRuntime extends ClientRuntime {
  _FavoriteRuntime(HostConnection fixture) {
    connection = fixture;
  }

  @override
  bool get ready => true;
  @override
  bool get onboarded => true;
  @override
  bool get chatEntered => true;
  @override
  bool get online => true;
  @override
  String? get connectedAccountId => 'fixture-owner';
  @override
  int? get ownAiSessionContext => authenticated ? 1 : null;
  @override
  bool get locked => false;
}

Future<_FavoriteConnection> _pumpFavorites(
  WidgetTester tester,
  List<Map<String, Object?>> rows,
) async {
  final connection = _FavoriteConnection(rows);
  final runtime = _FavoriteRuntime(connection);
  addTearDown(runtime.dispose);
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(WhaleChatApp(model: runtime));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('open-favorites')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('load-favorites')));
  await tester.pumpAndSettle();
  return connection;
}

Map<String, Object?> _row({
  String id = 'fav-1',
  String kind = 'text',
  String title = 'Editorial notes',
  String content = 'A private summary.',
  Object? tags = const ['review'],
  Object? note = 'private note',
}) => {
  'id': id,
  'kind': kind,
  'messageId': null,
  'conversationId': null,
  'title': title,
  'content': content,
  'tags': tags,
  'note': note,
  'createdAt': '2026-11-20T10:11:12.000Z',
};

void main() {
  testWidgets('creates a favorite and reloads the host list', (tester) async {
    final connection = await _pumpFavorites(tester, const []);
    expect(find.byKey(const Key('new-favorite')), findsOneWidget);
    await tester.tap(find.byKey(const Key('new-favorite')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('favorite-content')), 'Body');
    await tester.enterText(find.byKey(const Key('favorite-title')), 'Title');
    await tester.tap(find.byKey(const Key('favorite-submit')));
    await tester.pumpAndSettle();
    expect(connection.writes.single.$1, 'POST');
    expect(connection.writes.single.$2, Routes.favorites);
    expect(connection.reads.length, 2);
  });

  testWidgets('edits tags and note for one favorite', (tester) async {
    final connection = await _pumpFavorites(tester, [_row()]);
    await tester.tap(find.byKey(const Key('edit-favorite-fav-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('favorite-edit-tags')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('favorite-edit-note')), 'n2');
    await tester.tap(find.byKey(const Key('favorite-edit-submit')));
    await tester.pumpAndSettle();
    final write = connection.writes.single;
    expect(write.$1, 'PATCH');
    expect(write.$2, Routes.favorite.replaceFirst('{favoriteId}', 'fav-1'));
    expect((write.$3! as Map)['note'], 'n2');
  });

  testWidgets('delete requires confirmation before the host write', (tester) async {
    final connection = await _pumpFavorites(tester, [_row()]);
    await tester.tap(find.byKey(const Key('delete-favorite-fav-1')));
    await tester.pumpAndSettle();
    expect(connection.writes, isEmpty);
    await tester.tap(find.byKey(const Key('favorite-delete-confirm')));
    await tester.pumpAndSettle();
    expect(connection.writes.single.$1, 'DELETE');
    expect(
      connection.writes.single.$2,
      Routes.favorite.replaceFirst('{favoriteId}', 'fav-1'),
    );
  });
}
