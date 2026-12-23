import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/attachments/content_ref_view.dart';
import 'package:client_flutter/features/attachments/content_ref_file_actions.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/my_attachments_api.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

const String _sha =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

ContentRefView _view({int? size = 8}) => ContentRefView.fromItem(
  MyAttachmentItem.fromJson(<String, Object?>{
    'refId': 'ref_row_01',
    'sourceKind': 'message',
    'sourceId': 'msg_0123456789abcdef',
    'slot': 'attachment',
    'scopeId': 'conv_0123456789abcdef',
    'attachmentId': 'att_0123456789abcdef',
    'kind': 'file',
    'mime': 'application/pdf',
    'size': size ?? 8,
    'revision': 1,
    'contentVersion': 1,
    'createdAt': '2026-12-21T01:00:00.000000Z',
  }),
);

class _MetadataConnection extends HostConnection {
  _MetadataConnection(this.metadata)
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Map<String, Object?> metadata;
  HostRequestException? error;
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
    final failure = error;
    if (failure != null) throw failure;
    onHeaders(const {
      'content-type': 'application/json',
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff',
    });
    await onData(utf8.encode(jsonEncode(metadata)));
  }
}

const String _handle = '0123456789abcdef0123456789abcdef';

class _FakePlatform extends NativePlatform {
  _FakePlatform({this.pickGate});

  PlatformSavedFile saved = const PlatformSavedFile(name: 'report.pdf', bytes: 8);
  bool shared = true;
  String? pickResult = _handle;
  Object? pickError;
  Completer<String?>? pickGate;
  Object? saveError;
  Object? shareError;
  bool cancelResult = true;
  final List<(String, String, String)> pickCalls =
      <(String, String, String)>[];
  final List<String> completeCalls = <String>[];
  final List<String> cancelCalls = <String>[];
  final List<(String, String, String)> shareCalls =
      <(String, String, String)>[];

  @override
  Future<String?> pickStagedSaveDestination({
    required String path,
    required String suggestedName,
    required String mime,
  }) async {
    pickCalls.add((path, suggestedName, mime));
    final error = pickError;
    if (error != null) throw error;
    final gate = pickGate;
    if (gate != null) return gate.future;
    return pickResult;
  }

  @override
  Future<PlatformSavedFile> completeStagedSave(String handle) async {
    completeCalls.add(handle);
    final error = saveError;
    if (error != null) throw error;
    return saved;
  }

  @override
  Future<bool> cancelStagedSave(String handle) async {
    cancelCalls.add(handle);
    return cancelResult;
  }

  @override
  Future<bool> shareStagedFile({
    required String path,
    required String suggestedName,
    required String mime,
  }) async {
    shareCalls.add((path, suggestedName, mime));
    final error = shareError;
    if (error != null) throw error;
    return shared;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) handler;
  late Directory temp;
  late String stagedPath;

  setUp(() async {
    calls = <MethodCall>[];
    handler = (call) async {
      switch (call.method) {
        case 'pickStagedSaveDestination':
          return _handle;
        case 'completeStagedSave':
          return <String, Object?>{'name': 'report.pdf', 'bytes': 8};
        case 'cancelStagedSave':
          return true;
        case 'shareStagedFile':
          return true;
        default:
          return null;
      }
    };
    messenger.setMockMethodCallHandler(NativePlatform.channel, (call) async {
      calls.add(call);
      return handler(call);
    });
    temp = await Directory.systemTemp.createTemp('a3-native-stage');
    stagedPath = <String>[
      temp.path,
      'content_refs',
      'acc_owner',
      'ref_row_01',
      'v1-$_sha',
    ].join(Platform.pathSeparator);
    final staged = File(stagedPath);
    await staged.parent.create(recursive: true);
    await staged.writeAsBytes(List<int>.filled(8, 7));
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(NativePlatform.channel, null);
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  group('NativePlatform staged save/share channel', () {
    test('picker returns an opaque handle and copies nothing; complete sends only that handle', () async {
      final platform = NativePlatform();
      final handle = await platform.pickStagedSaveDestination(
        path: stagedPath,
        suggestedName: 'report.pdf',
        mime: 'application/pdf',
      );
      expect(handle, _handle);
      expect(calls, hasLength(1));
      expect(calls.single.method, 'pickStagedSaveDestination');
      expect(calls.single.arguments, {
        'path': stagedPath,
        'suggestedName': 'report.pdf',
        'mime': 'application/pdf',
      });
      // No whole-file payload or destination URI crosses the MethodChannel.
      final args = calls.single.arguments as Map;
      expect(args.containsKey('bytes'), isFalse);
      expect(args.containsKey('uri'), isFalse);

      final saved = await platform.completeStagedSave(handle!);
      expect(saved.name, 'report.pdf');
      expect(saved.bytes, 8);
      expect(calls, hasLength(2));
      expect(calls.last.method, 'completeStagedSave');
      expect(calls.last.arguments, {'handle': _handle});
    });

    test('returns null when the system picker is cancelled', () async {
      handler = (call) async => null;
      final handle = await NativePlatform().pickStagedSaveDestination(
        path: stagedPath,
        suggestedName: 'report.pdf',
        mime: 'application/pdf',
      );
      expect(handle, isNull);
    });

    test('rejects malformed handles and receipts before/without trusting them', () async {
      final platform = NativePlatform();
      await expectLater(
        platform.completeStagedSave('../${'a' * 32}'),
        throwsArgumentError,
      );
      await expectLater(platform.completeStagedSave(''), throwsArgumentError);
      await expectLater(
        platform.cancelStagedSave('A' * 32),
        throwsArgumentError,
      );
      expect(calls, isEmpty);

      handler = (call) async => 'not-a-handle';
      await expectLater(
        platform.pickStagedSaveDestination(
          path: stagedPath,
          suggestedName: 'report.pdf',
          mime: 'application/pdf',
        ),
        throwsA(isA<FormatException>()),
      );

      handler = (call) async => <String, Object?>{'name': 'report.pdf', 'bytes': 0};
      await expectLater(
        platform.completeStagedSave(_handle),
        throwsA(isA<FormatException>()),
      );

      handler = (call) async => 'nope';
      await expectLater(
        platform.completeStagedSave(_handle),
        throwsA(isA<FormatException>()),
      );

      handler = (call) async => throw PlatformException(
        code: 'save_failed',
        message: 'Cannot save staged file',
      );
      await expectLater(
        platform.completeStagedSave(_handle),
        throwsA(isA<PlatformException>()),
      );
    });

    test('cancelStagedSave sends only the handle and reports whether cleanup happened', () async {
      final platform = NativePlatform();
      expect(await platform.cancelStagedSave(_handle), isTrue);
      expect(calls.single.method, 'cancelStagedSave');
      expect(calls.single.arguments, {'handle': _handle});
      handler = (call) async => false;
      expect(await platform.cancelStagedSave(_handle), isFalse);
    });

    test('shareStagedFile passes path/name/mime and reports whether the sheet opened', () async {
      final platform = NativePlatform();
      expect(
        await platform.shareStagedFile(
          path: stagedPath,
          suggestedName: 'report.pdf',
          mime: 'application/pdf',
        ),
        isTrue,
      );
      expect(calls.single.method, 'shareStagedFile');
      expect(calls.single.arguments, {
        'path': stagedPath,
        'suggestedName': 'report.pdf',
        'mime': 'application/pdf',
      });

      handler = (call) async => false;
      expect(
        await platform.shareStagedFile(
          path: stagedPath,
          suggestedName: 'report.pdf',
          mime: 'application/pdf',
        ),
        isFalse,
      );
    });

    test('normalizes an unknown MIME to octet-stream and trims the name', () async {
      await NativePlatform().pickStagedSaveDestination(
        path: stagedPath,
        suggestedName: ' report.pdf ',
        mime: 'not a mime',
      );
      expect((calls.single.arguments as Map)['mime'], 'application/octet-stream');
      expect((calls.single.arguments as Map)['suggestedName'], 'report.pdf');
    });

    test('rejects non-staged paths, unsafe names and bad MIME before any channel call', () async {
      final platform = NativePlatform();
      Future<void> badSave(String path, String name, String mime) async {
        await expectLater(
          platform.pickStagedSaveDestination(
            path: path,
            suggestedName: name,
            mime: mime,
          ),
          throwsArgumentError,
          reason: '$path / $name / $mime',
        );
      }

      final root = temp.path;
      await badSave(
        <String>[root, 'content_refs', 'acc', 'ref', 'file.pdf'].join(Platform.pathSeparator),
        'report.pdf',
        'application/pdf',
      );
      await badSave(
        <String>[root, 'other', 'acc', 'ref', 'v1-$_sha'].join(Platform.pathSeparator),
        'report.pdf',
        'application/pdf',
      );
      await badSave('content_refs/acc/ref/v1-$_sha', 'report.pdf', 'application/pdf');
      await badSave(stagedPath, '../report.pdf', 'application/pdf');
      await badSave(stagedPath, '', 'application/pdf');
      await badSave(stagedPath, 'a' * 121, 'application/pdf');
      await badSave(stagedPath, 'report.pdf', 'application/\u0000pdf');
      await expectLater(
        platform.shareStagedFile(
          path: <String>[root, 'content_refs', 'acc', 'ref', 'v2-$_sha'].join(Platform.pathSeparator),
          suggestedName: 'evil/name.pdf',
          mime: 'application/pdf',
        ),
        throwsArgumentError,
      );
      expect(calls, isEmpty);
    });
  });

  group('file actions map platform results and re-verify the source', () {
    test('saver: picker -> verifyAfterPicker -> complete; cancel and errors are mapped', () async {
      final platform = _FakePlatform();
      final saver = contentRefFileSaver(platform);
      final staged = File(stagedPath);
      var rechecks = 0;
      final ok = await saver(
        _view(),
        staged,
        verifyAfterPicker: () async {
          rechecks++;
          return ContentRefFileCheck.ok;
        },
      );
      expect(rechecks, 1);
      expect(ok.isSaved, isTrue);
      expect(ok.message, contains('已保存：report.pdf'));
      expect(platform.pickCalls.single.$2, '文件-f_row_01.pdf');
      expect(platform.pickCalls.single.$3, 'application/pdf');
      expect(platform.completeCalls, [_handle]);
      expect(platform.cancelCalls, isEmpty);

      platform.pickResult = null;
      final cancelled = await saver(_view(), staged);
      expect(cancelled.isCancelled, isTrue);

      platform.pickResult = _handle;
      platform.pickError = PlatformException(code: 'save_unavailable');
      final unavailable = await saver(_view(), staged);
      expect(unavailable.isFailed, isTrue);
      expect(unavailable.message, '系统文件选择器不可用');

      platform.pickError = PlatformException(code: 'busy');
      expect((await saver(_view(), staged)).message, contains('已有文件对话框打开'));

      platform.pickError = MissingPluginException('none');
      expect((await saver(_view(), staged)).message, '当前设备不支持保存文件');

      platform.pickError = null;
      platform.saveError = PlatformException(code: 'save_failed');
      expect((await saver(_view(), staged)).message, '保存失败，请重试；本次未完成保存');
      platform.saveError = null;
    });

    test('saver re-verifies after the picker returns and cancels the destination on refusal', () async {
      final platform = _FakePlatform();
      final saver = contentRefFileSaver(platform);
      final staged = File(stagedPath);

      final revoked = await saver(
        _view(),
        staged,
        verifyAfterPicker: () async => ContentRefFileCheck.revoked,
      );
      expect(revoked.isFailed, isTrue);
      expect(revoked.sourceUnavailable, isTrue);
      expect(revoked.message, contains('已撤销或不可用，已取消保存并清理目标文件'));
      expect(platform.completeCalls, isEmpty);
      expect(platform.cancelCalls, [_handle]);

      // If the provider could not delete the empty document, say so honestly.
      platform.cancelCalls.clear();
      platform.cancelResult = false;
      final notCleaned = await saver(
        _view(),
        staged,
        verifyAfterPicker: () async => ContentRefFileCheck.changed,
      );
      expect(notCleaned.sourceUnavailable, isFalse);
      expect(notCleaned.message, contains('来源内容已更新'));
      expect(notCleaned.message, contains('可能留有空白文件'));
      expect(platform.cancelCalls, [_handle]);
      expect(platform.completeCalls, isEmpty);

      // A throwing re-check is treated as offline: never copy an unverified file.
      platform.cancelCalls.clear();
      platform.cancelResult = true;
      final threw = await saver(
        _view(),
        staged,
        verifyAfterPicker: () async => throw StateError('session gone'),
      );
      expect(threw.isFailed, isTrue);
      expect(threw.message, contains('当前离线或宿主暂不可用'));
      expect(platform.cancelCalls, [_handle]);
      expect(platform.completeCalls, isEmpty);
    });

    test('account switch while the picker is open cancels before any copy', () async {
      final gate = Completer<String?>();
      final platform = _FakePlatform(pickGate: gate);
      final saver = contentRefFileSaver(platform);
      final staged = File(stagedPath);
      var activeAccount = 'alice';
      final pending = saver(
        _view(),
        staged,
        verifyAfterPicker: () async =>
            activeAccount == 'alice' ? ContentRefFileCheck.ok : ContentRefFileCheck.revoked,
      );
      // The picker is still open; the user switches account in the meantime.
      activeAccount = 'bob';
      gate.complete(_handle);
      final result = await pending;
      expect(result.isFailed, isTrue);
      expect(result.sourceUnavailable, isTrue);
      expect(result.message, contains('来源已撤销或不可用，已取消保存'));
      expect(platform.completeCalls, isEmpty);
      expect(platform.cancelCalls, [_handle]);
    });

    test('sharer maps shared/unsupported results', () async {
      final platform = _FakePlatform();
      final sharer = contentRefFileSharer(platform);
      final staged = File(stagedPath);
      final shared = await sharer(_view(), staged);
      expect(shared.isShared, isTrue);
      expect(shared.message, contains('已打开系统分享面板'));

      platform.shared = false;
      expect((await sharer(_view(), staged)).message, '系统分享面板未打开');

      platform.shareError = PlatformException(code: 'share_unavailable');
      expect((await sharer(_view(), staged)).message, '没有可接收该文件的应用');

      platform.shareError = MissingPluginException('none');
      expect((await sharer(_view(), staged)).message, '当前设备不支持文件分享');
    });

    test('verifier compares version/sha/size against fresh metadata and maps refusals', () async {
      final bytes = List<int>.generate(8, (i) => i + 1);
      final sha = sha256.convert(bytes).toString();
      final staged = File(
        <String>[temp.path, 'content_refs', 'acc', 'ref', 'v1-$sha'].join(Platform.pathSeparator),
      );
      await staged.parent.create(recursive: true);
      await staged.writeAsBytes(bytes);
      Map<String, Object?> metadata() => <String, Object?>{
        'refId': 'ref_row_01',
        'version': 1,
        'mime': 'application/pdf',
        'size': 8,
        'sha256': sha,
        'chunkBytes': 4,
        'downloadOnly': false,
      };
      final connection = _MetadataConnection(metadata());
      final verify = contentRefFileVerifier(connection);
      expect(await verify(_view(), staged), ContentRefFileCheck.ok);
      expect(connection.paths.single, '/api/v1/content-refs/ref_row_01');

      connection.metadata = <String, Object?>{...metadata(), 'version': 2};
      expect(await verify(_view(), staged), ContentRefFileCheck.changed);

      connection.metadata = <String, Object?>{...metadata(), 'sha256': 'f' * 64};
      expect(await verify(_view(), staged), ContentRefFileCheck.changed);

      connection.metadata = <String, Object?>{...metadata(), 'size': 9};
      expect(await verify(_view(), staged), ContentRefFileCheck.changed);

      connection.metadata = metadata();
      connection.error = const HostRequestException(
        Failure(FailureCode.notFound, 'not visible'),
      );
      expect(await verify(_view(), staged), ContentRefFileCheck.revoked);

      connection.error = const HostRequestException(
        Failure(FailureCode.forbidden, 'no'),
      );
      expect(await verify(_view(), staged), ContentRefFileCheck.revoked);

      connection.error = const HostRequestException(
        Failure(FailureCode.unavailable, 'offline'),
      );
      expect(await verify(_view(), staged), ContentRefFileCheck.offline);

      // A staged file whose name is not v<version>-<sha256> is never trusted.
      connection.error = null;
      final weird = File(
        <String>[temp.path, 'content_refs', 'acc', 'ref', 'download.pdf'].join(Platform.pathSeparator),
      );
      await weird.writeAsBytes(bytes);
      expect(await verify(_view(), weird), ContentRefFileCheck.changed);
    });
  });
}
