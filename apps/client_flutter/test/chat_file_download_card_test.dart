import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/attachments/content_downloader.dart';
import 'package:client_flutter/attachments/content_ref_view.dart';
import 'package:client_flutter/features/chat/chat_file_download_card.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/net/content_download_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

const String _messageId = 'msg_0123456789abcdef';
const String _conversationId = 'conv_0123456789abcdef';
const String _expectedRefId = 'ref_HoaBfTGhkMaL1xBKjUdsiQ7QkJnoTrbc';

Uint8List _payload() => Uint8List.fromList(List<int>.generate(8, (i) => i + 1));

String _hex(List<int> bytes) => sha256.convert(bytes).toString();

class _FakeSource implements ContentDownloadSource {
  _FakeSource({this.error});

  ContentDownloadException? error;
  final List<String> metadataRefIds = <String>[];

  @override
  Future<ContentDownloadMetadata> readMetadata(
    String refId, {
    HostReadCancellation? cancellation,
  }) async {
    metadataRefIds.add(refId);
    final failure = error;
    if (failure != null) throw failure;
    final bytes = _payload();
    return ContentDownloadMetadata(
      refId: refId,
      version: 1,
      mime: 'application/octet-stream',
      size: bytes.length,
      sha256: _hex(bytes),
      chunkBytes: 4,
      downloadOnly: false,
    );
  }

  @override
  Future<ContentDownloadChunk> readChunk({
    required String refId,
    required ContentDownloadMetadata metadata,
    required int offset,
    required int length,
    HostReadCancellation? cancellation,
  }) async {
    final data = Uint8List.fromList(_payload().sublist(offset, offset + length));
    return ContentDownloadChunk(
      version: metadata.version,
      sha256: metadata.sha256,
      offset: offset,
      length: length,
      bytes: data,
      chunkSha256: _hex(data),
    );
  }
}

class _MetadataConnection extends HostConnection {
  _MetadataConnection(this.metadata)
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Map<String, Object?> metadata;
  final List<String> paths = <String>[];

  @override
  Future<void> streamBoundedBinary(
    String path, {
    Map<String, String>? query,
    required int maxResponseBytes,
    Duration idleTimeout = const Duration(seconds: 15),
    Duration? totalTimeout,
    HostReadCancellation? cancellation,
    required void Function(Map<String, String> headers) onHeaders,
    required Future<void> Function(List<int> chunk) onData,
  }) async {
    paths.add(path);
    onHeaders(const {
      'content-type': 'application/json',
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff',
    });
    await onData(utf8.encode(jsonEncode(metadata)));
  }
}

class _FileRuntime extends ClientRuntime {
  _FileRuntime({required this.downloader, required HostConnection conn}) {
    connection = conn;
  }

  final ContentDownloader downloader;

  @override
  String? get connectedAccountId => 'acc_owner';

  @override
  bool get locked => false;

  @override
  bool get online => true;

  @override
  ContentDownloader? get contentDownloader => downloader;
}

class _ChatModel extends TestShellModel {
  _ChatModel({required List<ShellMessage> rows}) {
    connectedAccountId = 'owner';
    selectedConversationId = 'a';
    queuedCount = 0;
    conversations = const [ShellConversation(id: 'a', title: '林雾', kind: 'direct')];
    messages = rows;
    online = true;
  }
}

Future<void> _pumpCard(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(900, 1400),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(home: Scaffold(body: Center(child: child))),
  );
  await tester.pumpAndSettle();
}

bool _found(Key key) => find.byKey(key).evaluate().isNotEmpty;

bool _textFound(String fragment) =>
    find.textContaining(fragment).evaluate().isNotEmpty;

/// Lets the real file IO behind [ContentDownloader] and the staged-file
/// verifier finish inside the widget test's fake-async zone.
Future<void> _waitFor(
  WidgetTester tester,
  bool Function() condition, {
  required String reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  await tester.pump();
}

Future<bool> _exists(WidgetTester tester, File file) async =>
    await tester.runAsync(file.exists) ?? false;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> channelCalls;
  late Directory temp;
  late Directory root;

  setUp(() async {
    channelCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(NativePlatform.channel, (call) async {
      channelCalls.add(call);
      switch (call.method) {
        case 'pickStagedSaveDestination':
          return '0123456789abcdef0123456789abcdef';
        case 'completeStagedSave':
          return <String, Object?>{'name': '季度报告.pdf', 'bytes': 8};
        case 'cancelStagedSave':
          return true;
        case 'shareStagedFile':
          return true;
        default:
          return null;
      }
    });
    temp = await Directory.systemTemp.createTemp('a3-chat-card');
    root = Directory('${temp.path}${Platform.pathSeparator}content_refs');
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(NativePlatform.channel, null);
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  testWidgets('chat file card derives the host-compatible refId and title', (
    tester,
  ) async {
    final view = ContentRefView.chatFile(
      messageId: _messageId,
      conversationId: _conversationId,
      name: '季度报告.pdf',
    );
    expect(view.refId, _expectedRefId);
    final model = _ChatModel(rows: const <ShellMessage>[]);
    addTearDown(model.dispose);
    await _pumpCard(
      tester,
      ChatFileDownloadCard(
        model: model,
        messageId: _messageId,
        conversationId: _conversationId,
        name: '季度报告.pdf',
      ),
    );
    expect(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-card')),
      findsOneWidget,
    );
    expect(find.text('季度报告.pdf'), findsOneWidget);
    expect(find.textContaining('聊天消息 · 文件'), findsOneWidget);
  });

  testWidgets('without a runtime session the card refuses honestly and offers retry', (
    tester,
  ) async {
    final model = _ChatModel(rows: const <ShellMessage>[]);
    addTearDown(model.dispose);
    await _pumpCard(
      tester,
      ChatFileDownloadCard(
        model: model,
        messageId: _messageId,
        conversationId: _conversationId,
        name: '季度报告.pdf',
      ),
    );
    await tester.tap(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-download')),
    );
    await tester.pumpAndSettle();
    expect(find.text('当前会话不可下载：请先登录、解锁并保持在线'), findsOneWidget);
    expect(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-retry')),
      findsOneWidget,
    );
    expect(channelCalls, isEmpty);
  });

  testWidgets('downloads through A2, re-verifies before save, saves and shares through the platform channel', (
    tester,
  ) async {
    final source = _FakeSource();
    final downloader = ContentDownloader(
      root: root,
      source: source,
      accountId: 'acc_owner',
    );
    final conn = _MetadataConnection(<String, Object?>{
      'refId': _expectedRefId,
      'version': 1,
      'mime': 'application/octet-stream',
      'size': 8,
      'sha256': _hex(_payload()),
      'chunkBytes': 4,
      'downloadOnly': false,
    });
    final runtime = _FileRuntime(downloader: downloader, conn: conn);
    addTearDown(runtime.dispose);

    await _pumpCard(
      tester,
      ChatFileDownloadCard(
        model: runtime,
        messageId: _messageId,
        conversationId: _conversationId,
        name: '季度报告.pdf',
      ),
    );
    await tester.tap(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-download')),
    );
    await _waitFor(
      tester,
      () => _found(
        const Key('chat-file-msg_0123456789abcdef-downloaded'),
      ),
      reason: 'chat file download',
    );

    // The request addresses the deterministic refId, not the message id.
    expect(source.metadataRefIds, [_expectedRefId]);
    expect(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-downloaded')),
      findsOneWidget,
    );
    final staged = File(
      '${root.path}${Platform.pathSeparator}acc_owner${Platform.pathSeparator}$_expectedRefId${Platform.pathSeparator}v1-${_hex(_payload())}',
    );
    expect(await _exists(tester, staged), isTrue);

    await tester.tap(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-save')),
    );
    await _waitFor(
      tester,
      () => channelCalls.length == 2 && _textFound('已保存：季度报告.pdf'),
      reason: 'chat file save',
    );
    // Save re-checks metadata before the picker and again after it returns
    // before copying; only the handle and path/name/mime cross the channel.
    expect(conn.paths, [
      '/api/v1/content-refs/$_expectedRefId',
      '/api/v1/content-refs/$_expectedRefId',
    ]);
    expect(channelCalls, hasLength(2));
    final pickCall = channelCalls[0];
    expect(pickCall.method, 'pickStagedSaveDestination');
    final saveArgs = pickCall.arguments as Map;
    expect(saveArgs['path'], staged.path);
    expect(saveArgs['suggestedName'], '季度报告.pdf');
    expect(saveArgs['mime'], 'application/octet-stream');
    expect(saveArgs.containsKey('bytes'), isFalse);
    expect(channelCalls[1].method, 'completeStagedSave');
    expect(channelCalls[1].arguments, {
      'handle': '0123456789abcdef0123456789abcdef',
    });
    expect(find.textContaining('已保存：季度报告.pdf'), findsOneWidget);

    await tester.tap(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-share')),
    );
    await _waitFor(
      tester,
      () => channelCalls.length == 3 && _textFound('已打开系统分享面板'),
      reason: 'chat file share',
    );
    expect(conn.paths, hasLength(3));
    expect(channelCalls, hasLength(3));
    expect(channelCalls.last.method, 'shareStagedFile');
    expect((channelCalls.last.arguments as Map)['path'], staged.path);
    expect(find.textContaining('已打开系统分享面板'), findsOneWidget);
    expect(await _exists(tester, staged), isTrue);
  });

  testWidgets('a revoked/missing source keeps an honest placeholder with retry', (
    tester,
  ) async {
    final source = _FakeSource(
      error: const ContentDownloadException(
        ContentDownloadFailure.revoked,
        'revoked',
      ),
    );
    final downloader = ContentDownloader(
      root: root,
      source: source,
      accountId: 'acc_owner',
    );
    final runtime = _FileRuntime(
      downloader: downloader,
      conn: _MetadataConnection(const <String, Object?>{}),
    );
    addTearDown(runtime.dispose);

    await _pumpCard(
      tester,
      ChatFileDownloadCard(
        model: runtime,
        messageId: _messageId,
        conversationId: _conversationId,
        name: '季度报告.pdf',
      ),
    );
    await tester.tap(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-download')),
    );
    await _waitFor(
      tester,
      () => _found(const Key('chat-file-msg_0123456789abcdef-failure')),
      reason: 'revoked chat file failure',
    );
    expect(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-failure')),
      findsOneWidget,
    );
    expect(
      find.text('附件已不可用（来源已撤销或已清理），无法下载'),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-retry')),
      findsOneWidget,
    );
    expect(channelCalls, isEmpty);
  });

  testWidgets('chat pane renders a download card for canonical file messages instead of plain text', (
    tester,
  ) async {
    final model = _ChatModel(
      rows: const <ShellMessage>[
        ShellMessage(
          id: 'msg_0123456789abcdef',
          text: '季度报告.pdf',
          attachmentId: 'att_0123456789abcdef',
          attachmentName: '季度报告.pdf',
          fileAttachment: true,
        ),
        ShellMessage(id: 'msg_text', text: '普通文字消息'),
      ],
    );
    addTearDown(model.dispose);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: model,
            builder: (BuildContext context, Widget? _) => ChatPane(model: model),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(ChatFileDownloadCard), findsOneWidget);
    expect(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-card')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('chat-file-msg_0123456789abcdef-download')),
      findsOneWidget,
    );
    // The plain text message is still a normal bubble.
    expect(find.text('普通文字消息'), findsOneWidget);
    // The file name is shown once, inside the card title, not as bubble text.
    expect(find.text('季度报告.pdf'), findsOneWidget);
  });
}
