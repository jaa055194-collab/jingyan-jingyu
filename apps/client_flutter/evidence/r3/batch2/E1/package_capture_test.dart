// R3/E1 完整账号包（可离线恢复）Before/After 证据捕获。
//
// 该驱动刻意只使用基线 b183c16a0 已存在的公开 API（BackupQuotaScreen(api:)、
// HostConnection、NativePlatform channel），因此同一份文件可在基线工作树和
// 本分支上编译、运行：
//   * CAPTURE_MODE=before：只渲染并滚动到页面底部（基线没有账号包分区）；
//   * CAPTURE_MODE=after & CAPTURE_STAGE=preflight：点击「预检导出范围」；
//   * CAPTURE_MODE=after & CAPTURE_STAGE=export：预检后点击「导出并保存账号包」。
// 假连接只回答本页所需的只读 GET 与 v2 导出包路由；列表/分块内容由同一夹具
// 生成。平台保存通道被 mock 成保存成功，用于展示最终保存结果。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/lifecycle/backup_quota_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const String _stage = String.fromEnvironment(
  'CAPTURE_STAGE',
  defaultValue: 'export',
);
const String _mode = String.fromEnvironment(
  'CAPTURE_MODE',
  defaultValue: 'before',
);
const String _themeName = String.fromEnvironment(
  'CAPTURE_THEME',
  defaultValue: 'light',
);
const String _viewportName = String.fromEnvironment(
  'CAPTURE_VIEWPORT',
  defaultValue: 'mobile',
);
const String _output = String.fromEnvironment('CAPTURE_OUT');
const String _fontPath = String.fromEnvironment('CAPTURE_CJK_FONT');
const String _iconPath = String.fromEnvironment('CAPTURE_ICON_FONT');

const int _chunkSize = 256 * 1024;

Uint8List _u8(String value) => Uint8List.fromList(utf8.encode(value));

Map<String, Object?> _quotaJson() => {
  'usedBytes': 5 * 1024 * 1024,
  'quotaBytes': 20 * 1024 * 1024 * 1024,
  'diskFreeBytes': 100 * 1024 * 1024 * 1024,
  'diskTotalBytes': 200 * 1024 * 1024 * 1024,
};

Map<String, Object?> _surveyJson() => {
  'objectCounts': {'conversations': 1, 'messages': 3},
  'momentsToAnonymize': 0,
  'totalObjects': 4,
};

Map<String, Object?> _cleanupJson() => {
  'dayKey': '2026-12-24',
  'remindSoon': {'video': 0, 'voice': 0},
  'expiring': {'video': 0, 'voice': 0},
  'totalHeld': {'video': 0, 'voice': 0},
};

class _Fixture {
  _Fixture({
    required this.preflight,
    required this.package,
    required this.files,
  });

  final Map<String, Object?> preflight;
  final Map<String, Object?> package;
  final Map<String, Uint8List> files;

  late final String packageId = package['packageId']! as String;
  late final int chunkSize = package['chunkSizeBytes']! as int;
}

String _domainOf(String path) {
  if (path == 'persona.json') return 'persona';
  if (path == 'memories.json') return 'memories';
  if (path.startsWith('conversations/')) return 'chatHistory';
  if (path == 'attachments.json' || path.startsWith('attachments/')) {
    return 'attachments';
  }
  if (path.startsWith('models/')) return 'uploadedModelAssets';
  return 'persona';
}

void _addCapability(
  List<Map<String, Object?>> domains,
  String id,
  String state, {
  Map<String, int>? counts,
  String? reason,
  String? boundary,
  bool supported = true,
}) {
  domains.add({
    'id': id,
    'version': 2,
    'exportSupported': supported,
    'importSupported': supported,
    'summary': 'capture $id',
    'boundary': ?boundary,
    'state': state,
    'counts': ?counts,
    'reason': ?reason,
  });
}

_Fixture _buildFixture() {
  final binary = Uint8List.fromList(
    List<int>.generate(600 * 1024, (i) => i % 251),
  );
  final model = Uint8List.fromList(
    List<int>.generate(12 * 1024, (i) => i % 239),
  );
  final files = <String, Uint8List>{
    'attachments/att-big': binary,
    'attachments/att-empty': Uint8List(0),
    'attachments.json': _u8(
      jsonEncode({
        'attachments': [
          {
            'attachmentId': 'att-big',
            'kind': 'file',
            'size': binary.length,
            'bytesIncluded': true,
            'file': 'attachments/att-big',
          },
          {
            'attachmentId': 'att-empty',
            'kind': 'file',
            'size': 0,
            'bytesIncluded': true,
            'file': 'attachments/att-empty',
          },
        ],
      }),
    ),
    'conversations/conv-1.jsonl': _u8(
      '{"messageId":"m-1","seq":1,"body":{"text":"你好"}}\n'
      '{"messageId":"m-2","seq":2,"body":{"text":"再见"}}\n'
      '{"messageId":"m-3","seq":3,"body":{"text":"晚安"}}',
    ),
    'memories.json': _u8(
      jsonEncode({
        'memories': [
          {'memoryId': 'mem-1', 'tier': 'T0', 'text': '喜欢咖啡'},
        ],
        'excludedT2Count': 1,
      }),
    ),
    'models/index.json': _u8(
      jsonEncode({
        'assets': [
          {
            'assetId': 'model-ok',
            'displayName': '小鲸模型',
            'state': 'included',
            'file': 'models/model-ok.vrm',
          },
          {
            'assetId': 'model-missing',
            'displayName': '旧模型',
            'state': 'missing',
            'reason': 'bytesUnavailable',
          },
        ],
      }),
    ),
    'models/model-ok.vrm': model,
    'persona.json': _u8(
      jsonEncode({
        'personas': [
          {'aiProfileId': 'profile-src', 'name': '小鲸'},
        ],
      }),
    ),
  };

  final paths = files.keys.toList()..sort();
  final fileList = <Map<String, Object?>>[];
  var totalBytes = 0;
  for (final path in paths) {
    final bytes = files[path]!;
    totalBytes += bytes.length;
    fileList.add({
      'path': path,
      'size': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
      'kind': path == 'attachments.json' ||
              path == 'models/index.json' ||
              path == 'persona.json' ||
              path == 'memories.json' ||
              path.startsWith('conversations/')
          ? 'text'
          : 'binary',
      'domain': _domainOf(path),
      'chunkCount': bytes.isEmpty
          ? 0
          : (bytes.length + _chunkSize - 1) ~/ _chunkSize,
    });
  }

  final manifest = <String, Object?>{
    'formatVersion': 2,
    'capabilityVersion': 2,
    'packageId': 'exp-capture-1',
    'ownerAccountId': 'owner',
    'generatedAt': '2026-12-24T02:00:00.000Z',
    'chunkSizeBytes': _chunkSize,
    'totalBytes': totalBytes,
    'counts': {
      'conversations': 1,
      'messages': 3,
      'memories': 1,
      'attachments': 2,
      'persona': 1,
      'providers': 0,
      'bindings': 0,
      'models': 1,
    },
    'excluded': {
      't2Memories': 1,
      'byokSecrets': 'stripped',
      'attachmentBytes': 0,
      'providerSecrets': 'placeholder',
      'modelBytesMissing': 1,
    },
    'missing': [
      {
        'domain': 'uploadedModelAssets',
        'assetId': 'model-missing',
        'displayName': '旧模型',
        'reason': 'bytesUnavailable',
      },
    ],
    'domains': const <Object?>[],
    'files': fileList,
    'coverage': {
      'scope': 'accountData',
      'completeAccountExport': false,
      'supportedDomainsComplete': false,
      'includedDomains': [
        'chatHistory',
        'persona',
        'memories',
        'attachments',
        'uploadedModelAssets',
      ],
      'emptyDomains': <Object?>[],
      'partialDomains': ['uploadedModelAssets'],
      'excludedDomains': ['aiProviders'],
      'unsupportedDomains': [
        {'id': 'accountSettings', 'reason': 'capture'},
        {'id': 'deviceLocalModels', 'reason': 'capture'},
      ],
    },
  };
  final manifestBytes = utf8.encode(jsonEncode(manifest));
  final digests = <String, String>{
    'manifest.json': sha256.convert(manifestBytes).toString(),
    for (final file in fileList)
      file['path']! as String: file['sha256']! as String,
  };
  final sums = (digests.keys.toList()..sort())
      .map((path) => '${digests[path]}  $path')
      .join('\n');

  final preflightDomains = <Map<String, Object?>>[];
  _addCapability(
    preflightDomains,
    'chatHistory',
    'included',
    counts: {'conversations': 1, 'messages': 3},
  );
  _addCapability(
    preflightDomains,
    'persona',
    'included',
    counts: {'count': 1},
  );
  _addCapability(
    preflightDomains,
    'memories',
    'included',
    counts: {'count': 1, 'excludedT2': 1},
  );
  _addCapability(
    preflightDomains,
    'attachments',
    'included',
    counts: {'count': 2, 'bytes': 600 * 1024},
  );
  _addCapability(
    preflightDomains,
    'aiProviders',
    'excluded',
    reason: 'sourceNotProvided',
  );
  _addCapability(
    preflightDomains,
    'uploadedModelAssets',
    'included',
    counts: {'count': 2, 'bytes': 12 * 1024},
  );
  _addCapability(
    preflightDomains,
    'accountSettings',
    'unsupported',
    boundary: '账号设置不随包迁移。',
    supported: false,
  );
  _addCapability(
    preflightDomains,
    'deviceLocalModels',
    'unsupported',
    boundary: '设备本地模型不随包迁移。',
    supported: false,
  );

  final preflight = <String, Object?>{
    'formatVersion': 2,
    'capabilityVersion': 2,
    'domains': preflightDomains,
    'includedDomains': [
      'chatHistory',
      'persona',
      'memories',
      'attachments',
      'uploadedModelAssets',
    ],
    'emptyDomains': <Object?>[],
    'excludedDomains': ['aiProviders'],
    'unsupportedDomains': [
      {'id': 'accountSettings', 'reason': '账号设置不随包迁移。'},
      {'id': 'deviceLocalModels', 'reason': '设备本地模型不随包迁移。'},
    ],
    'complete': false,
    'notes': const ['v2 包按域导出；账号设置与设备本地模型不随包迁移。'],
  };

  final package = <String, Object?>{
    'packageId': 'exp-capture-1',
    'formatVersion': 2,
    'capabilityVersion': 2,
    'ownerAccountId': 'owner',
    'generatedAt': '2026-12-24T02:00:00.000Z',
    'chunkSizeBytes': _chunkSize,
    'totalBytes': totalBytes,
    'manifest': manifest,
    'sha256sums': sums,
    'files': fileList,
  };
  return _Fixture(preflight: preflight, package: package, files: files);
}

class _EvidenceConnection extends HostConnection {
  _EvidenceConnection(this.fixture)
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final _Fixture fixture;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method == 'GET') {
      if (path.endsWith('/lifecycle/quota')) return _quotaJson();
      if (path.endsWith('/lifecycle/departure/survey')) return _surveyJson();
      if (path.endsWith('/lifecycle/cleanup/preview')) return _cleanupJson();
    }
    if (method == 'POST' && path.endsWith('/lifecycle/export/preflight')) {
      if (body?['packageFormat'] == 2) {
        return fixture.preflight;
      }
    }
    if (method == 'POST' && path.endsWith('/lifecycle/export/packages')) {
      return fixture.package;
    }
    if (method == 'GET' &&
        path.contains('/lifecycle/export/packages/') &&
        !path.endsWith('/file')) {
      return fixture.package;
    }
    throw StateError('capture does not perform $method $path');
  }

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
    final filePath = query?['path'];
    final index = int.tryParse(query?['chunk'] ?? '');
    if (!path.contains('/lifecycle/export/packages/') ||
        !path.endsWith('/file') ||
        filePath == null ||
        index == null) {
      throw StateError('capture unexpected chunk request $path');
    }
    final bytes = fixture.files[filePath];
    if (bytes == null) throw StateError('capture missing file $filePath');
    final count = bytes.isEmpty ? 0 : (bytes.length + _chunkSize - 1) ~/ _chunkSize;
    final offset = index * _chunkSize;
    final end = offset + _chunkSize > bytes.length
        ? bytes.length
        : offset + _chunkSize;
    if (index < 0 || index >= count || end < offset) {
      throw StateError('capture bad chunk $filePath/$index');
    }
    final part = bytes.sublist(offset, end);
    if (part.length > maxResponseBytes) {
      throw StateError('capture chunk exceeds bound');
    }
    onHeaders({
      'content-type': filePath.endsWith('.vrm') || filePath.startsWith('attachments/')
          ? 'application/octet-stream'
          : 'text/plain; charset=utf-8',
      'x-export-package-id': fixture.packageId,
      'x-export-path': filePath,
      'x-export-chunk-index': '$index',
      'x-export-chunk-count': '$count',
      'x-export-offset': '$offset',
      'x-export-chunk-size': '${part.length}',
      'x-export-file-size': '${bytes.length}',
      'x-export-file-sha256': sha256.convert(bytes).toString(),
      'x-export-chunk-sha256': sha256.convert(part).toString(),
    });
    await onData(part);
  }
}

Future<void> _loadFonts() async {
  final cjk = File(_fontPath);
  final icons = File(_iconPath);
  if (!cjk.existsSync() || !icons.existsSync()) {
    throw StateError('capture fonts are required');
  }
  for (final family in ['Ahem', 'Roboto', 'FlutterTest']) {
    final bytes = cjk.readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
  final iconBytes = icons.readAsBytesSync();
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

ThemeData _evidenceTheme(Brightness brightness) {
  final base = buildAppTheme(brightness);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
    primaryTextTheme: base.primaryTextTheme.apply(fontFamily: 'Roboto'),
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: base.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
      contentTextStyle: base.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
    ),
  );
}

Future<void> _capture(WidgetTester tester, GlobalKey boundary) async {
  final painter =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final pixels = await painter.toImage();
    try {
      return await pixels.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      pixels.dispose();
    }
  });
  final file = File(_output);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(
    png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
  );
}

void main() {
  testWidgets('capture account package section', (tester) async {
    expect(_output, isNotEmpty);
    expect(_fontPath, isNotEmpty);
    expect(_iconPath, isNotEmpty);
    await _loadFonts();

    final size = _viewportName == 'desktop'
        ? const Size(1280, 960)
        : const Size(390, 844);
    final brightness = _themeName == 'dark'
        ? Brightness.dark
        : Brightness.light;
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final fixture = _buildFixture();
    final connection = _EvidenceConnection(fixture);
    addTearDown(connection.close);

    // The real platform channel is only called by the AFTER flow's save step.
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativePlatform.channel, (call) async {
      if (call.method != 'saveBackupFile') {
        throw StateError('capture unexpected platform call ${call.method}');
      }
      final args = (call.arguments as Map).cast<String, Object?>();
      final bytes = args['bytes'];
      final length = bytes is List ? bytes.length : -1;
      return {'name': args['suggestedName'], 'bytes': length};
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(NativePlatform.channel, null),
    );

    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _evidenceTheme(brightness),
          home: BackupQuotaScreen(api: LifecycleApi(connection)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    if (_mode == 'after') {
      expect(
        find.byKey(const Key('preflight-account-package')),
        findsOneWidget,
      );
      await tester.ensureVisible(
        find.byKey(const Key('preflight-account-package')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('preflight-account-package')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('package-scope')), findsOneWidget);
      expect(find.textContaining('不是完整账号备份'), findsOneWidget);
      if (_stage == 'export') {
        await tester.ensureVisible(
          find.byKey(const Key('export-account-package')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('export-account-package')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('package-notice')), findsOneWidget);
        expect(find.textContaining('已保存账号包'), findsOneWidget);
        expect(
          find.textContaining('jingyu-account-package-2026-12-24.zip'),
          findsOneWidget,
        );
        expect(find.textContaining('恢复时回默认形象'), findsOneWidget);
        await tester.ensureVisible(find.byKey(const Key('package-notice')));
        await tester.pumpAndSettle();
      } else {
        await tester.ensureVisible(find.byKey(const Key('package-scope')));
        await tester.pumpAndSettle();
      }
    } else {
      // Baseline has no account package section; show the old bottom of page.
      final target = find.byKey(const Key('cleanup-preview-refresh'));
      if (target.evaluate().isNotEmpty) {
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
      }
    }

    await _capture(tester, boundary);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
