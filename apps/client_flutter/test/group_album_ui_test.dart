import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/features/group_tools/group_album_screen.dart';
import 'package:client_flutter/net/group_media_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// 1×1 PNG：测试只验证字节被渲染路径接收，不验证像素。
final Uint8List tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

GroupAlbumItem item({
  String id = 'item-1',
  String uploaderId = 'alice',
  String? caption = '晚霞',
  String mime = 'image/png',
  int size = 68,
}) => GroupAlbumItem(
  id: id,
  conversationId: 'group-1',
  uploaderId: uploaderId,
  attachmentId: 'att-$id',
  caption: caption,
  createdAt: DateTime.utc(2026, 11, 20, 8),
  mime: mime,
  size: size,
  width: 1,
  height: 1,
);

Future<void> pumpAlbum(
  WidgetTester tester, {
  GroupAlbumLoader? loadItems,
  GroupAlbumImageReader? readImage,
  GroupAlbumAdder? addImage,
  GroupAlbumDeleter? deleteItem,
  String? myAccountId = 'alice',
  bool canModerate = false,
  Object? Function()? sessionContext,
  Listenable? sessionChanges,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: GroupAlbumScreen(
        key: UniqueKey(),
        conversationId: 'group-1',
        myAccountId: myAccountId,
        canModerate: canModerate,
        loadItems: loadItems,
        readImage: readImage ?? (_) async => tinyPng,
        addImage: addImage,
        deleteItem: deleteItem,
        sessionContext: sessionContext,
        sessionChanges: sessionChanges,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('without a host loader the surface is an honest unbound state', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: GroupAlbumScreen(conversationId: 'group-1')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('album-unbound')), findsOneWidget);
    expect(find.textContaining('当前未连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('album-add')), findsNothing);
    expect(find.byKey(const Key('album-refresh')), findsOneWidget);
  });

  testWidgets('empty album is reported honestly', (tester) async {
    await pumpAlbum(tester, loadItems: () async => const []);
    expect(find.byKey(const Key('album-empty')), findsOneWidget);
    expect(find.textContaining('群相册还是空的'), findsOneWidget);
  });

  testWidgets('grid renders host items with caption and own delete only', (
    tester,
  ) async {
    final requested = <String>[];
    await pumpAlbum(
      tester,
      loadItems: () async => [
        item(id: 'item-1', caption: '晚霞'),
        item(id: 'item-2', uploaderId: 'bob', caption: null),
      ],
      readImage: (id) async {
        requested.add(id);
        return tinyPng;
      },
      deleteItem: (_) async {},
    );
    expect(find.byKey(const Key('album-grid')), findsOneWidget);
    expect(find.byKey(const Key('album-item-item-1')), findsOneWidget);
    expect(find.byKey(const Key('album-item-item-2')), findsOneWidget);
    expect(find.text('晚霞'), findsOneWidget);
    expect(find.text('无说明'), findsOneWidget);
    expect(find.byKey(const Key('album-delete-item-1')), findsOneWidget);
    expect(find.byKey(const Key('album-delete-item-2')), findsNothing);
    expect(requested, containsAll(<String>['item-1', 'item-2']));
  });

  testWidgets('group owner may delete any item', (tester) async {
    await pumpAlbum(
      tester,
      canModerate: true,
      loadItems: () async => [item(id: 'item-2', uploaderId: 'bob')],
      deleteItem: (_) async {},
    );
    expect(find.byKey(const Key('album-delete-item-2')), findsOneWidget);
  });

  testWidgets('add flow uploads with the caption and inserts the host item', (
    tester,
  ) async {
    final captions = <String>[];
    await pumpAlbum(
      tester,
      loadItems: () async => const [],
      addImage: ({required String caption}) async {
        captions.add(caption);
        return item(id: 'item-9', caption: '旅行');
      },
    );
    await tester.tap(find.byKey(const Key('album-add')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('album-caption')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('album-caption')), '  旅行  ');
    await tester.tap(find.byKey(const Key('album-confirm')));
    await tester.pumpAndSettle();
    expect(captions, ['旅行']);
    expect(find.byKey(const Key('album-item-item-9')), findsOneWidget);
    expect(find.text('图片已添加到群相册'), findsOneWidget);
    expect(find.byKey(const Key('album-caption')), findsNothing);
  });

  testWidgets('add failure keeps the dialog open with the caption retained', (
    tester,
  ) async {
    await pumpAlbum(
      tester,
      loadItems: () async => const [],
      addImage: ({required String caption}) async => throw const HostRequestException(
        Failure(FailureCode.forbidden, 'upstream-secret'),
      ),
    );
    await tester.tap(find.byKey(const Key('album-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('album-caption')), '旅行');
    await tester.tap(find.byKey(const Key('album-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('album-caption-error')), findsOneWidget);
    expect(find.text('宿主拒绝了该操作（无权执行）。'), findsOneWidget);
    expect(find.byKey(const Key('album-caption')), findsOneWidget);
    expect(find.byKey(const Key('album-item-item-9')), findsNothing);
    await tester.tap(find.byKey(const Key('album-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('album-caption')), findsNothing);
  });

  testWidgets('cancelled picker keeps the dialog with an honest notice', (
    tester,
  ) async {
    await pumpAlbum(
      tester,
      loadItems: () async => const [],
      addImage: ({required String caption}) async => null,
    );
    await tester.tap(find.byKey(const Key('album-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('album-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('已取消选择图片'), findsOneWidget);
    expect(find.byKey(const Key('album-caption')), findsOneWidget);
  });

  testWidgets('delete asks for confirmation and removes the item', (
    tester,
  ) async {
    final deleted = <String>[];
    var current = [item()];
    await pumpAlbum(
      tester,
      loadItems: () async => current,
      deleteItem: (id) async {
        deleted.add(id);
        current = [];
      },
    );
    await tester.tap(find.byKey(const Key('album-delete-item-1')));
    await tester.pumpAndSettle();
    expect(find.text('删除这张图片？'), findsOneWidget);
    await tester.tap(find.byKey(const Key('album-delete-confirm')));
    await tester.pumpAndSettle();
    expect(deleted, ['item-1']);
    expect(find.byKey(const Key('album-item-item-1')), findsNothing);
    expect(find.text('已从群相册移除'), findsOneWidget);
  });

  testWidgets('delete refusal keeps the item and reports the failure', (
    tester,
  ) async {
    await pumpAlbum(
      tester,
      loadItems: () async => [item()],
      deleteItem: (_) async => throw const HostRequestException(
        Failure(FailureCode.notFound, 'upstream-secret'),
      ),
    );
    await tester.tap(find.byKey(const Key('album-delete-item-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('album-delete-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('album-item-item-1')), findsOneWidget);
    expect(find.text('目标不存在或已不可见。'), findsOneWidget);
  });

  testWidgets('tap opens the bounded image full screen', (tester) async {
    await pumpAlbum(tester, loadItems: () async => [item()]);
    await tester.tap(find.byKey(const Key('album-item-item-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('album-fullscreen')), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.tap(find.byKey(const Key('album-fullscreen-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('album-fullscreen')), findsNothing);
  });

  testWidgets('denied, offline and malformed reads stay distinct', (
    tester,
  ) async {
    Future<void> pumpFailure(FailureCode code, Key key) async {
      await pumpAlbum(
        tester,
        loadItems: () async => throw HostRequestException(
          Failure(code, 'upstream-secret'),
        ),
      );
      expect(find.byKey(key), findsOneWidget);
      expect(find.byKey(const Key('album-retry')), findsOneWidget);
    }

    await pumpFailure(FailureCode.forbidden, const Key('album-denied'));
    await pumpFailure(FailureCode.unavailable, const Key('album-offline'));
    await pumpAlbum(
      tester,
      loadItems: () async => throw const FormatException('bad payload'),
    );
    expect(find.byKey(const Key('album-malformed')), findsOneWidget);
  });

  testWidgets('rate limiting, budget and internal failures stay distinct', (
    tester,
  ) async {
    Future<void> pumpFailure(FailureCode code, Key key, String title) async {
      await pumpAlbum(
        tester,
        loadItems: () async => throw HostRequestException(
          Failure(code, 'upstream-secret'),
        ),
      );
      expect(find.byKey(key), findsOneWidget);
      expect(find.text(title), findsOneWidget);
      expect(find.byKey(const Key('album-offline')), findsNothing);
      expect(find.byKey(const Key('album-retry')), findsOneWidget);
    }

    await pumpFailure(
      FailureCode.rateLimited,
      const Key('album-rateLimited'),
      '请求过于频繁，请稍后重试',
    );
    await pumpFailure(
      FailureCode.budgetExhausted,
      const Key('album-budgetExhausted'),
      '额度不足',
    );
    await pumpFailure(
      FailureCode.internal,
      const Key('album-internal'),
      '宿主内部错误，请稍后重试',
    );
  });

  testWidgets('refresh reloads from the host', (tester) async {
    var loads = 0;
    await pumpAlbum(
      tester,
      loadItems: () async {
        loads++;
        return [item()];
      },
    );
    expect(loads, 1);
    await tester.tap(find.byKey(const Key('album-refresh')));
    await tester.pumpAndSettle();
    expect(loads, 2);
  });

  testWidgets('session change hides loaded content and disables writes', (
    tester,
  ) async {
    final session = ValueNotifier<bool>(true);
    addTearDown(session.dispose);
    var added = 0;
    await pumpAlbum(
      tester,
      loadItems: () async => [item()],
      addImage: ({required String caption}) async {
        added++;
        return item(id: 'item-9');
      },
      sessionContext: () => session.value,
      sessionChanges: session,
    );
    expect(find.byKey(const Key('album-item-item-1')), findsOneWidget);
    session.value = false;
    session.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('album-session-invalid')), findsOneWidget);
    expect(find.byKey(const Key('album-item-item-1')), findsNothing);
    expect(find.byKey(const Key('album-add')), findsNothing);
    expect(added, 0);
  });
}
