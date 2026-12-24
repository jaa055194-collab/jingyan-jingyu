// R3/E1 PR2 本地账号包恢复 Before/After 证据捕获。
//
// 驱动刻意只使用基线 20b901af 已存在的公开 API（BackupQuotaScreen(api:)、
// HostConnection、NativePlatform channel），因此同一份文件可在基线工作树和
// 本分支上编译、运行：
//   * CAPTURE_MODE=before：渲染页面并滚到「完整账号包（可离线恢复）」分区顶部，
//     展示基线没有本地恢复入口、旧「导入」依赖内存导出（_exported）的状态；
//   * CAPTURE_MODE=after & CAPTURE_STAGE=entry：点击「从本地账号包恢复」入口，
//     走 本地选包→解析→登记→分块上传→预检，捕获恢复进度/预检分区；
//   * CAPTURE_STAGE=mapping：同一状态滚到逐 AI 映射分区（含 create 选项）；
//   * CAPTURE_STAGE=published：选择映射 → 冻结 → 发布，捕获分域结果与回执。
// 本地选包通过 mock `jingyu/platform` 的 `pickAttachment` 返回夹具 zip 路径；
// 假连接回答本页只读 GET、ownAiAccounts 与 v2 import/packages 路由；不连真实宿主。
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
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
  defaultValue: 'entry',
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
const String _packageName = 'jingyu-account-package-2026-12-24.zip';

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

/// One locally-built v2 zip plus the host-side import fixture that accepts it.
class _Fixture {
  _Fixture({
    required this.zipBytes,
    required this.manifest,
    required this.fileList,
    required this.totalBytes,
  });

  final Uint8List zipBytes;
  final Map<String, Object?> manifest;
  final List<Map<String, Object?>> fileList;
  final int totalBytes;
}

_Fixture _buildFixture() {
  final binary = Uint8List.fromList(
    List<int>.generate(300 * 1024, (i) => i % 251),
  );
  final model = Uint8List.fromList(
    List<int>.generate(12 * 1024, (i) => i % 239),
  );
  final files = <String, Uint8List>{
    'attachments/att-1': binary,
    'attachments.json': _u8(
      jsonEncode({
        'attachments': [
          {
            'attachmentId': 'att-1',
            'kind': 'file',
            'size': binary.length,
            'bytesIncluded': true,
            'file': 'attachments/att-1',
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
      'kind':
          path == 'attachments.json' ||
              path == 'models/index.json' ||
              path == 'persona.json' ||
              path == 'memories.json' ||
              path.startsWith('conversations/')
          ? 'text'
          : 'binary',
      'domain': _domainOf(path),
      'chunkCount': bytes.isEmpty ? 0 : (bytes.length + _chunkSize - 1) ~/ _chunkSize,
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
      'attachments': 1,
      'persona': 1,
      'providers': 0,
      'bindings': 0,
      'models': 1,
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

  final archive = Archive()
    ..addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes))
    ..addFile(ArchiveFile('SHA256SUMS', sums.length, utf8.encode(sums)));
  for (final path in paths) {
    final bytes = files[path]!;
    archive.addFile(ArchiveFile(path, bytes.length, bytes));
  }
  final zip = ZipEncoder().encode(archive)!;
  return _Fixture(
    zipBytes: Uint8List.fromList(zip),
    manifest: manifest,
    fileList: fileList,
    totalBytes: totalBytes,
  );
}

/// Host-side import batch state machine, following e1-pr2-contract.md exactly.
class _ImportHost {
  _ImportHost(this.fixture);

  final _Fixture fixture;

  static const String batchId = 'imp-capture-1';
  static const String packageDigest =
      '4f9e2b1c8a6d3e507192a4b6c8d0e2f4a6b8c0d2e4f6a8b0c2d4e6f8a0b2c4d6e8f0';

  int chunkUploads = 0;
  bool published = false;
  final Map<String, int> uploadedBytes = {};
  Map<String, String>? targetProfiles;

  Map<String, Object?> _files({required bool progress}) => {
    'files': [
      for (final file in fixture.fileList)
        {
          ...file,
          'uploadedBytes': uploadedBytes[file['path']] ?? 0,
          'verified': (uploadedBytes[file['path']] ?? 0) == file['size'],
        },
    ],
  };

  Map<String, Object?> register() => {
    'batchId': batchId,
    'state': 'staged',
    'packageDigest': packageDigest,
    'mappingVersion': 0,
    ..._files(progress: true),
    'totalBytes': fixture.totalBytes,
  };

  Map<String, Object?> chunk(Map<String, Object?> body) {
    final path = body['path']! as String;
    final offset = body['offset']! as int;
    final data = base64Decode(body['dataBase64']! as String);
    final file = fixture.fileList.firstWhere((item) => item['path'] == path);
    if (sha256.convert(data).toString() != body['sha256']) {
      throw StateError('capture chunk digest mismatch');
    }
    chunkUploads++;
    final next = offset + data.length;
    uploadedBytes[path] = next > (uploadedBytes[path] ?? 0)
        ? next
        : uploadedBytes[path]!;
    return {
      'batchId': batchId,
      'path': path,
      'uploadedBytes': uploadedBytes[path],
      'size': file['size'],
      'verified': uploadedBytes[path] == file['size'],
    };
  }

  Map<String, Object?> preflight() => {
    'batchId': batchId,
    'state': 'staged',
    'ready': true,
    'packageDigest': packageDigest,
    'mappingVersion': 0,
    ..._files(progress: true),
    'sourceAiProfiles': [
      {
        'sourceAiProfileId': 'profile-src',
        'sourceAiAccountId': 'ai-src',
        'displayName': '小鲸',
      },
      {
        'sourceAiProfileId': 'profile-old',
        'sourceAiAccountId': 'ai-old',
        'displayName': '老鲸',
      },
    ],
    'declaredMissing': [
      {'assetId': 'model-missing', 'reason': 'bytesUnavailable'},
    ],
    'blockers': const <Object?>[],
    'problems': const <Object?>[],
    'counts': fixture.manifest['counts'],
  };

  Map<String, Object?> mapping(Map<String, Object?> body) {
    final aiMapping = (body['aiMapping']! as Map).cast<String, Object?>();
    final targets = <String, String>{};
    final created = <Map<String, Object?>>[];
    for (final entry in aiMapping.entries) {
      final choice = (entry.value! as Map).cast<String, Object?>();
      if (choice['create'] == true) {
        final target = 'ai-created-${entry.key}';
        targets[entry.key] = target;
        created.add({
          'sourceAiProfileId': entry.key,
          'targetAiProfileId': target,
          'targetAiAccountId': target,
        });
      } else {
        targets[entry.key] = choice['targetAiProfileId']! as String;
      }
    }
    targetProfiles = targets;
    return {
      'batchId': batchId,
      'state': 'mapped',
      'mappingVersion': 1,
      'mappingDigest':
          '9a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90a1b',
      'targetProfiles': targets,
      'createdProfiles': created,
    };
  }

  Map<String, Object?> commit() {
    published = true;
    return {
      'batchId': batchId,
      'state': 'published',
      'receipt': {
        'batchId': batchId,
        'packageDigest': packageDigest,
        'mappingVersion': 1,
      },
      'imported': {
        'persona': 1,
        'conversations': 1,
        'messages': 3,
        'memories': 1,
        'attachments': 1,
        'providers': 0,
        'bindings': 0,
        'models': 1,
      },
      'conflicts': [
        {
          'kind': 'conversation',
          'oldId': 'conv-1',
          'newId': 'conversation-target-1',
        },
      ],
      'memorySourceMissing': 0,
      'memoryWatermarkHits': 0,
      'createdProfiles': [
        for (final entry in (targetProfiles ?? {}).entries)
          if (entry.value.startsWith('ai-created-'))
            {
              'sourceAiProfileId': entry.key,
              'targetAiProfileId': entry.value,
              'targetAiAccountId': entry.value,
            },
      ],
      'domains': [
        {'domain': 'persona', 'state': 'imported', 'count': 1},
        {'domain': 'chatHistory', 'state': 'imported', 'count': 1},
        {'domain': 'memories', 'state': 'imported', 'count': 1},
        {'domain': 'attachments', 'state': 'imported', 'count': 1},
        {'domain': 'uploadedModelAssets', 'state': 'imported', 'count': 1},
      ],
    };
  }
}

class _EvidenceConnection extends HostConnection {
  _EvidenceConnection(this.fixture, this.host)
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final _Fixture fixture;
  final _ImportHost host;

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
      if (path.contains('/lifecycle/import/packages/')) {
        return host.register();
      }
    }
    if (method == 'POST') {
      if (path.endsWith('/lifecycle/import/packages')) return host.register();
      if (path.endsWith('/chunks')) return host.chunk(body!);
      if (path.endsWith('/preflight')) return host.preflight();
      if (path.endsWith('/mapping')) return host.mapping(body!);
      if (path.endsWith('/commit')) return host.commit();
    }
    throw StateError('capture does not perform $method $path');
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    if (method == 'GET' && path.endsWith('/accounts/me/ai')) {
      return [
        {'accountId': 'ai-target-1', 'displayName': '新鲸', 'disabled': false},
        {'accountId': 'ai-target-2', 'displayName': '旧鲸', 'disabled': false},
      ];
    }
    throw StateError('capture does not perform list $method $path');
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
    // Mapping step uses ChoiceChips whose label style does not inherit the
    // text theme; inject the same CJK font so labels are not tofu boxes.
    chipTheme: base.chipTheme.copyWith(
      labelStyle: (base.chipTheme.labelStyle ?? const TextStyle()).copyWith(
        fontFamily: 'Roboto',
      ),
      secondaryLabelStyle: (base.chipTheme.secondaryLabelStyle ?? const TextStyle())
          .copyWith(fontFamily: 'Roboto'),
    ),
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

/// Aligns [target] to the top of the scroll viewport so Before/After share the
/// exact same scroll anchor (same scenario, same viewport).
Future<void> _alignTop(WidgetTester tester, Finder target) async {
  expect(target, findsOneWidget);
  await Scrollable.ensureVisible(tester.element(target), alignment: 0);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('capture local account package recovery', (tester) async {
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
    final host = _ImportHost(fixture);
    final connection = _EvidenceConnection(fixture, host);
    addTearDown(connection.close);

    final tempDir = Directory.systemTemp.createTempSync('e1-pr2-capture');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final zipFile = File('${tempDir.path}/$_packageName')
      ..writeAsBytesSync(fixture.zipBytes);

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativePlatform.channel, (call) async {
      if (call.method != 'pickAttachment') {
        throw StateError('capture unexpected platform call ${call.method}');
      }
      final args = (call.arguments as Map).cast<String, Object?>();
      expect(args['kind'], 'file');
      return {
        'path': zipFile.path,
        'name': _packageName,
        'mime': 'application/zip',
        'temporary': true,
      };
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

    if (_mode == 'before') {
      // Baseline: no local recovery section. Show the account package section
      // top (where PR2 adds the entry) and the old _exported-dependent import.
      await _alignTop(tester, find.text('完整账号包（可离线恢复）'));
    } else {
      final entry = find.byKey(const Key('import-local-package'));
      expect(entry, findsOneWidget);
      await tester.ensureVisible(entry);
      await tester.pumpAndSettle();
      // The real NativeLocalPackagePicker performs real file I/O, so the
      // recovery chain must run under runAsync while frames keep pumping.
      await tester.runAsync(() async {
        await tester.tap(entry);
        await _waitFor(tester, find.byKey(const Key('import-preflight')));
        await _waitFor(tester, find.byKey(const Key('import-mapping')));
      });
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('import-preflight')), findsOneWidget);
      if (_stage == 'published') {
        await tester.ensureVisible(
          find.byKey(const Key('import-mapping-target-profile-src-ai-target-1')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('import-mapping-target-profile-src-ai-target-1')),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const Key('import-mapping-create-profile-old')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('import-mapping-create-profile-old')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(const Key('import-freeze-mapping')));
        await tester.pumpAndSettle();
        await tester.runAsync(() async {
          await tester.tap(find.byKey(const Key('import-freeze-mapping')));
          await _waitFor(tester, find.byKey(const Key('import-commit')));
        });
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(const Key('import-commit')));
        await tester.pumpAndSettle();
        await tester.runAsync(() async {
          await tester.tap(find.byKey(const Key('import-commit')));
          await _waitFor(tester, find.byKey(const Key('import-result')));
        });
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('import-result')), findsOneWidget);
        await _alignTop(tester, find.byKey(const Key('import-result')));
      } else if (_stage == 'mapping') {
        await _alignTop(tester, find.byKey(const Key('import-mapping')));
      } else {
        await _alignTop(tester, find.byKey(const Key('import-recovery')));
      }
    }

    await _capture(tester, boundary);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

/// Pumps frames while real async work (file I/O, awaits) completes.
Future<void> _waitFor(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (finder.evaluate().isEmpty) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('capture timed out waiting for $finder');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump();
  }
  await tester.pump();
}
