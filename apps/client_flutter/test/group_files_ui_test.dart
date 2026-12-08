import 'package:client_flutter/features/group_tools/group_files_screen.dart';
import 'package:client_flutter/net/group_media_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

GroupFileItem file({
  String id = 'file-1',
  String uploaderId = 'alice',
  String name = '方案.pdf',
  String mime = 'application/pdf',
  int size = 2048,
}) => GroupFileItem(
  id: id,
  conversationId: 'group-1',
  uploaderId: uploaderId,
  attachmentId: 'att-$id',
  name: name,
  createdAt: DateTime.utc(2026, 11, 20, 9),
  mime: mime,
  size: size,
);

Future<void> pumpFiles(
  WidgetTester tester, {
  GroupFilesLoader? loadFiles,
  GroupFileAdder? addFile,
  GroupFileDownloader? downloadFile,
  GroupFileDeleter? deleteFile,
  String? myAccountId = 'alice',
  bool canModerate = false,
  Object? Function()? sessionContext,
  Listenable? sessionChanges,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: GroupFilesScreen(
        key: UniqueKey(),
        conversationId: 'group-1',
        myAccountId: myAccountId,
        canModerate: canModerate,
        loadFiles: loadFiles,
        addFile: addFile,
        downloadFile: downloadFile,
        deleteFile: deleteFile,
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
      const MaterialApp(home: GroupFilesScreen(conversationId: 'group-1')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('files-unbound')), findsOneWidget);
    expect(find.textContaining('当前未连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('file-add')), findsNothing);
  });

  testWidgets('empty file list is reported honestly', (tester) async {
    await pumpFiles(tester, loadFiles: () async => const []);
    expect(find.byKey(const Key('files-empty')), findsOneWidget);
    expect(find.textContaining('群文件还是空的'), findsOneWidget);
  });

  testWidgets('rows render name, metadata and own-only delete', (tester) async {
    await pumpFiles(
      tester,
      loadFiles: () async => [
        file(id: 'file-1', name: '方案.pdf', size: 2048),
        file(
          id: 'file-2',
          uploaderId: 'bob',
          name: '说明.txt',
          mime: 'text/plain',
          size: 512,
        ),
      ],
      deleteFile: (_) async {},
    );
    expect(find.byKey(const Key('files-list')), findsOneWidget);
    expect(find.byKey(const Key('file-item-file-1')), findsOneWidget);
    expect(find.text('方案.pdf'), findsOneWidget);
    expect(find.textContaining('2.0 KiB'), findsOneWidget);
    expect(find.textContaining('application/pdf'), findsOneWidget);
    expect(find.byKey(const Key('file-download-file-1')), findsOneWidget);
    expect(find.byKey(const Key('file-delete-file-1')), findsOneWidget);
    expect(find.byKey(const Key('file-delete-file-2')), findsNothing);
  });

  testWidgets('group owner may delete any file', (tester) async {
    await pumpFiles(
      tester,
      canModerate: true,
      loadFiles: () async => [file(id: 'file-2', uploaderId: 'bob')],
      deleteFile: (_) async {},
    );
    expect(find.byKey(const Key('file-delete-file-2')), findsOneWidget);
  });

  testWidgets('upload inserts only the host-confirmed file', (tester) async {
    var adds = 0;
    await pumpFiles(
      tester,
      loadFiles: () async => const [],
      addFile: () async {
        adds++;
        return file(id: 'file-9', name: '新文件.docx');
      },
    );
    await tester.tap(find.byKey(const Key('file-add')));
    await tester.pumpAndSettle();
    expect(adds, 1);
    expect(find.byKey(const Key('file-item-file-9')), findsOneWidget);
    expect(find.text('文件已上传到群文件'), findsOneWidget);
  });

  testWidgets('cancelled picker reports honestly and adds nothing', (
    tester,
  ) async {
    await pumpFiles(
      tester,
      loadFiles: () async => const [],
      addFile: () async => null,
    );
    await tester.tap(find.byKey(const Key('file-add')));
    await tester.pumpAndSettle();
    expect(find.text('已取消选择文件'), findsOneWidget);
    expect(find.byKey(const Key('files-empty')), findsOneWidget);
  });

  testWidgets('upload failure keeps the list and reports the host refusal', (
    tester,
  ) async {
    await pumpFiles(
      tester,
      loadFiles: () async => [file()],
      addFile: () async => throw const HostRequestException(
        Failure(FailureCode.forbidden, 'upstream-secret'),
      ),
    );
    await tester.tap(find.byKey(const Key('file-add')));
    await tester.pumpAndSettle();
    expect(find.text('宿主拒绝了该操作（无权执行）。'), findsOneWidget);
    expect(find.byKey(const Key('file-item-file-1')), findsOneWidget);
  });

  testWidgets('download saves a non-text file and shows the private path', (
    tester,
  ) async {
    final downloaded = <String>[];
    await pumpFiles(
      tester,
      loadFiles: () async => [file()],
      downloadFile: (item) async {
        downloaded.add(item.id);
        return const GroupFileSaved(path: '/data/user/0/app/files/group_files/1.pdf', bytes: 2048);
      },
    );
    await tester.tap(find.byKey(const Key('file-download-file-1')));
    await tester.pumpAndSettle();
    expect(downloaded, ['file-1']);
    expect(find.text('文件已保存'), findsOneWidget);
    expect(find.byKey(const Key('file-saved-path')), findsOneWidget);
    expect(
      find.textContaining('/data/user/0/app/files/group_files/1.pdf'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('file-download-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('file-saved-path')), findsNothing);
  });

  testWidgets('text files preview in place and mark truncation', (tester) async {
    await pumpFiles(
      tester,
      loadFiles: () async => [file(name: '说明.txt', mime: 'text/plain')],
      downloadFile: (_) async => const GroupFilePreview(
        mime: 'text/plain',
        text: '第一行',
        truncated: true,
      ),
    );
    await tester.tap(find.byKey(const Key('file-download-file-1')));
    await tester.pumpAndSettle();
    expect(find.text('文件预览'), findsOneWidget);
    expect(find.byKey(const Key('file-preview-text')), findsOneWidget);
    expect(find.text('第一行'), findsOneWidget);
    expect(find.textContaining('预览已截断'), findsOneWidget);
  });

  testWidgets('files above 8 MiB are reported as too large without download', (
    tester,
  ) async {
    var downloads = 0;
    await pumpFiles(
      tester,
      loadFiles: () async => [
        file(size: GroupFileItem.maxContentBytes + 1, name: '大文件.bin'),
      ],
      downloadFile: (_) async {
        downloads++;
        return const GroupFileSaved(path: '/tmp/x', bytes: 1);
      },
    );
    await tester.tap(find.byKey(const Key('file-download-file-1')));
    await tester.pumpAndSettle();
    expect(downloads, 0);
    expect(find.text('文件过大'), findsOneWidget);
    expect(find.byKey(const Key('file-too-large')), findsOneWidget);
    expect(find.textContaining('本阶段不支持下载'), findsOneWidget);
  });

  testWidgets('a host-declared too-large result is also honest', (tester) async {
    await pumpFiles(
      tester,
      loadFiles: () async => [file()],
      downloadFile: (_) async => throw const GroupFileTooLarge(
        GroupFileItem.maxContentBytes + 5,
      ),
    );
    await tester.tap(find.byKey(const Key('file-download-file-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('file-too-large')), findsOneWidget);
  });

  testWidgets('download failure keeps the row and reports the failure', (
    tester,
  ) async {
    await pumpFiles(
      tester,
      loadFiles: () async => [file()],
      downloadFile: (_) async => throw const HostRequestException(
        Failure(FailureCode.unavailable, 'upstream-secret'),
      ),
    );
    await tester.tap(find.byKey(const Key('file-download-file-1')));
    await tester.pumpAndSettle();
    expect(find.text('宿主暂不可用，请稍后重试。'), findsOneWidget);
    expect(find.byKey(const Key('file-item-file-1')), findsOneWidget);
  });

  testWidgets('delete removes the file only after host confirmation', (
    tester,
  ) async {
    final deleted = <String>[];
    var current = [file()];
    await pumpFiles(
      tester,
      loadFiles: () async => current,
      deleteFile: (id) async {
        deleted.add(id);
        current = [];
      },
    );
    await tester.tap(find.byKey(const Key('file-delete-file-1')));
    await tester.pumpAndSettle();
    expect(find.text('删除这个文件？'), findsOneWidget);
    await tester.tap(find.byKey(const Key('file-delete-confirm')));
    await tester.pumpAndSettle();
    expect(deleted, ['file-1']);
    expect(find.byKey(const Key('file-item-file-1')), findsNothing);
    expect(find.text('已从群文件移除'), findsOneWidget);
  });

  testWidgets('delete refusal keeps the row', (tester) async {
    await pumpFiles(
      tester,
      loadFiles: () async => [file()],
      deleteFile: (_) async => throw const HostRequestException(
        Failure(FailureCode.forbidden, 'upstream-secret'),
      ),
    );
    await tester.tap(find.byKey(const Key('file-delete-file-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('file-delete-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('file-item-file-1')), findsOneWidget);
    expect(find.text('宿主拒绝了该操作（无权执行）。'), findsOneWidget);
  });

  testWidgets('denied, offline and malformed reads stay distinct', (
    tester,
  ) async {
    Future<void> pumpFailure(FailureCode code, Key key) async {
      await pumpFiles(
        tester,
        loadFiles: () async => throw HostRequestException(
          Failure(code, 'upstream-secret'),
        ),
      );
      expect(find.byKey(key), findsOneWidget);
      expect(find.byKey(const Key('files-retry')), findsOneWidget);
    }

    await pumpFailure(FailureCode.forbidden, const Key('files-denied'));
    await pumpFailure(FailureCode.unavailable, const Key('files-offline'));
    await pumpFiles(
      tester,
      loadFiles: () async => throw const FormatException('bad payload'),
    );
    expect(find.byKey(const Key('files-malformed')), findsOneWidget);
  });

  testWidgets('rate limiting, budget and internal failures stay distinct', (
    tester,
  ) async {
    Future<void> pumpFailure(FailureCode code, Key key, String title) async {
      await pumpFiles(
        tester,
        loadFiles: () async => throw HostRequestException(
          Failure(code, 'upstream-secret'),
        ),
      );
      expect(find.byKey(key), findsOneWidget);
      expect(find.text(title), findsOneWidget);
      expect(find.byKey(const Key('files-offline')), findsNothing);
      expect(find.byKey(const Key('files-retry')), findsOneWidget);
    }

    await pumpFailure(
      FailureCode.rateLimited,
      const Key('files-rateLimited'),
      '请求过于频繁，请稍后重试',
    );
    await pumpFailure(
      FailureCode.budgetExhausted,
      const Key('files-budgetExhausted'),
      '额度不足',
    );
    await pumpFailure(
      FailureCode.internal,
      const Key('files-internal'),
      '宿主内部错误，请稍后重试',
    );
  });

  testWidgets('refresh reloads from the host', (tester) async {
    var loads = 0;
    await pumpFiles(
      tester,
      loadFiles: () async {
        loads++;
        return [file()];
      },
    );
    expect(loads, 1);
    await tester.tap(find.byKey(const Key('file-refresh')));
    await tester.pumpAndSettle();
    expect(loads, 2);
  });

  testWidgets('session change hides loaded files and disables writes', (
    tester,
  ) async {
    final session = ValueNotifier<bool>(true);
    addTearDown(session.dispose);
    var adds = 0;
    await pumpFiles(
      tester,
      loadFiles: () async => [file()],
      addFile: () async {
        adds++;
        return file(id: 'file-9');
      },
      sessionContext: () => session.value,
      sessionChanges: session,
    );
    expect(find.byKey(const Key('file-item-file-1')), findsOneWidget);
    session.value = false;
    session.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('files-session-invalid')), findsOneWidget);
    expect(find.byKey(const Key('file-item-file-1')), findsNothing);
    expect(find.byKey(const Key('file-add')), findsNothing);
    expect(adds, 0);
  });
}
