import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/lifecycle/backup_quota_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// P2-10 导出范围提示 Before/After 证据驱动（默认 skip，需 dart-define 打开）。
///
/// 同一份驱动在基线工作树（`64c2bcc1`）与本分支运行：
/// * `P2_10_CAPTURE=true` 启用；
/// * `P2_10_NEW_UI=true` 仅在本分支启用「新客户端 + 新包」用例（基线 UI 没有新提示）；
/// * `P2_10_GOLDEN_ROOT` 指定 golden 输出根目录（默认本目录 `../evidence/p2-10-export-scope/`）；
/// * `P2_10_GOLDEN_OLD` / `P2_10_GOLDEN_NEW` 为对应金文件名（相对 root）。
///
/// 导出响应是按对应版本 manifest 结构合成的夹具（字段与 host 侧
/// `default_host_chat_export_test` / `owner_data_export_test` 的断言一致）；
/// 连接只回答本页所需的 3 个只读 GET 与 1 个导出 POST，其余一律抛错。
const bool _capture = bool.fromEnvironment('P2_10_CAPTURE');
const bool _newUi = bool.fromEnvironment('P2_10_NEW_UI');
const String _goldenRoot = String.fromEnvironment(
  'P2_10_GOLDEN_ROOT',
  defaultValue: '../evidence/p2-10-export-scope/',
);
const String _goldenOld = String.fromEnvironment('P2_10_GOLDEN_OLD');
const String _goldenNew = String.fromEnvironment('P2_10_GOLDEN_NEW');

Map<String, Object?> _quotaJson() => {
  'usedBytes': 5 * 1024 * 1024,
  'quotaBytes': 20 * 1024 * 1024 * 1024,
  'diskFreeBytes': 100 * 1024 * 1024 * 1024,
  'diskTotalBytes': 200 * 1024 * 1024 * 1024,
};

Map<String, Object?> _surveyJson() => {
  'objectCounts': {'conversations': 1, 'messages': 2},
  'momentsToAnonymize': 0,
  'totalObjects': 3,
};

Map<String, Object?> _cleanupPreviewJson() => {
  'dayKey': '2026-12-06',
  'remindSoon': {'video': 0, 'voice': 0},
  'expiring': {'video': 0, 'voice': 0},
  'totalHeld': {'video': 0, 'voice': 0},
};

const String _fixtureSha =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

/// 基线形态导出响应：`coverage.scope == 'chatHistory'` + `pendingDomains`。
Map<String, Object?> _oldChatOnlyPackageResponse() => {
  'ownerAccountId': 'owner',
  'files': {
    'manifest.json': '{}',
    'SHA256SUMS': '$_fixtureSha  manifest.json',
    'persona.json': '{}',
    'memories.json': '{"memories":[],"excludedT2Count":0}',
    'attachments.json': '{"attachments":[]}',
    'conversations/c-export-1.jsonl':
        '{"messageId":"m-1","conversationId":"c-export-1","seq":1,"senderId":"owner","kind":"text","body":{"text":"你好"},"sentAt":"2026-12-06T09:00:00.000Z"}',
  },
  'manifest': {
    'formatVersion': 1,
    'ownerAccountId': 'owner',
    'generatedAt': '2026-12-06T09:00:00.000Z',
    'counts': {
      'conversations': 1,
      'messages': 1,
      'memories': 0,
      'attachments': 0,
      'persona': 0,
    },
    'excluded': {'t2Memories': 0, 'byokSecrets': 'stripped'},
    'coverage': {
      'scope': 'chatHistory',
      'completeAccountExport': false,
      'pendingDomains': ['persona', 'memories', 'attachments'],
    },
  },
  'sha256sums': '$_fixtureSha  manifest.json',
};

/// 新形态导出响应（P2-10 分支）：`scope:'accountData'`、四域 included、
/// 4 个不支持域 + 附件字节部分排除（1 条超预算）。
Map<String, Object?> _newAccountDataPackageResponse() => {
  'ownerAccountId': 'owner',
  'files': {
    'manifest.json': '{}',
    'SHA256SUMS': '$_fixtureSha  manifest.json',
    'persona.json': '{"personas":[{"aiProfileId":"profile-1"}]}',
    'memories.json': '{"memories":[{"memoryId":"mem-1","tier":"T0"}],"excludedT2Count":1}',
    'attachments.json':
        '{"attachments":[{"attachmentId":"att-1","bytesIncluded":false}]}',
    'conversations/c-export-1.jsonl':
        '{"messageId":"m-1","conversationId":"c-export-1","seq":1,"senderId":"owner","kind":"text","body":{"text":"你好"},"sentAt":"2026-12-06T09:00:00.000Z"}',
  },
  'manifest': {
    'formatVersion': 1,
    'capabilityVersion': 1,
    'ownerAccountId': 'owner',
    'generatedAt': '2026-12-06T09:00:00.000Z',
    'counts': {
      'conversations': 1,
      'messages': 1,
      'memories': 2,
      'attachments': 1,
      'persona': 1,
    },
    'excluded': {
      't2Memories': 1,
      'byokSecrets': 'stripped',
      'attachmentBytes': 1,
    },
    'domains': [
      {
        'id': 'chatHistory',
        'version': 1,
        'exportSupported': true,
        'importSupported': true,
        'state': 'included',
        'count': 1,
        'counts': {'conversations': 1, 'messages': 1},
      },
      {
        'id': 'persona',
        'version': 1,
        'exportSupported': true,
        'importSupported': true,
        'state': 'included',
        'count': 1,
      },
      {
        'id': 'memories',
        'version': 1,
        'exportSupported': true,
        'importSupported': true,
        'state': 'included',
        'count': 2,
      },
      {
        'id': 'attachments',
        'version': 1,
        'exportSupported': true,
        'importSupported': true,
        'state': 'included',
        'count': 1,
        'bytesExcluded': 1,
        'partial': true,
      },
      {
        'id': 'aiProviders',
        'version': 1,
        'exportSupported': false,
        'importSupported': false,
        'state': 'unsupported',
        'boundary':
            'BYOK 明文密钥与信封密文永不导出（NFR-11/FR-65）；无密钥 provider 的恢复语义'
            '（密钥重填、默认禁用、绑定冲突）需产品决策，v1 不导出也不导入，预检中明示。',
      },
      {
        'id': 'accountSettings',
        'version': 1,
        'exportSupported': false,
        'importSupported': false,
        'state': 'unsupported',
        'boundary': '不属 FR-65 的数据域；设备/凭据/token 等安全敏感内容永不导出，v1 不随包迁移。',
      },
      {
        'id': 'uploadedModelAssets',
        'version': 1,
        'exportSupported': false,
        'importSupported': false,
        'state': 'unsupported',
        'boundary':
            'VRM 资产库走独立存储通道与独立配额（单模型 ≤64 MiB、每账号 ≤10 个/≤2 GiB），'
            '其索引标记 backup_excluded=1，不进入共享备份/导出索引；1 MiB JSON 导出通道无法承载'
            ' 64 MiB 模型字节。模型字节按其存储通道/备份处理，v1 不随导出包携带，预检中明示（FR-65 剩余项）。',
      },
      {
        'id': 'deviceLocalModels',
        'version': 1,
        'exportSupported': false,
        'importSupported': false,
        'state': 'unsupported',
        'boundary': '设备本地 Live2D/模型文件不进入共享备份，也不随账号导出（FR-64）；各设备独立管理。',
      },
    ],
    'coverage': {
      'scope': 'accountData',
      'completeAccountExport': false,
      'supportedDomainsComplete': false,
      'includedDomains': [
        'chatHistory',
        'persona',
        'memories',
        'attachments',
      ],
      'emptyDomains': <Object?>[],
      'partialDomains': ['attachments'],
      'excludedDomains': <Object?>[],
      'unsupportedDomains': [
        {
          'id': 'aiProviders',
          'reason':
              'BYOK 明文密钥与信封密文永不导出（NFR-11/FR-65）；无密钥 provider 的恢复语义'
              '（密钥重填、默认禁用、绑定冲突）需产品决策，v1 不导出也不导入，预检中明示。',
        },
        {
          'id': 'accountSettings',
          'reason': '不属 FR-65 的数据域；设备/凭据/token 等安全敏感内容永不导出，v1 不随包迁移。',
        },
        {
          'id': 'uploadedModelAssets',
          'reason':
              'VRM 资产库走独立存储通道与独立配额（单模型 ≤64 MiB、每账号 ≤10 个/≤2 GiB），'
              '其索引标记 backup_excluded=1，不进入共享备份/导出索引；1 MiB JSON 导出通道无法承载'
              ' 64 MiB 模型字节。模型字节按其存储通道/备份处理，v1 不随导出包携带，预检中明示（FR-65 剩余项）。',
        },
        {
          'id': 'deviceLocalModels',
          'reason': '设备本地 Live2D/模型文件不进入共享备份，也不随账号导出（FR-64）；各设备独立管理。',
        },
      ],
    },
  },
  'sha256sums': '$_fixtureSha  manifest.json',
};

/// 只回答本页需要的只读 GET + 导出 POST 的假连接；其它请求一律抛错。
class _EvidenceConnection extends HostConnection {
  _EvidenceConnection({required this.exportResponse})
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final Map<String, Object?> exportResponse;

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
      if (path.endsWith('/lifecycle/cleanup/preview')) {
        return _cleanupPreviewJson();
      }
    }
    if (method == 'POST' && path.endsWith('/lifecycle/export')) {
      return exportResponse;
    }
    throw StateError('evidence capture does not perform $method $path');
  }
}

Future<void> _loadFonts() async {
  final windows = Platform.environment['WINDIR'];
  final font = File('$windows/Fonts/msyh.ttc');
  if (!font.existsSync()) {
    throw StateError('msyh.ttc not found; CJK evidence requires Microsoft YaHei');
  }
  final bytes = font.readAsBytesSync();
  var flutterRoot = Platform.environment['FLUTTER_ROOT'] ?? '';
  if (flutterRoot.isEmpty) {
    final local = Platform.environment['LOCALAPPDATA'] ?? '';
    final candidate = '$local/Programs/Flutter/flutter';
    if (Directory(candidate).existsSync()) flutterRoot = candidate;
  }
  final iconFont = File(
    '$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (iconFont.existsSync()) {
    await (FontLoader('MaterialIcons')..addFont(
          Future.value(ByteData.sublistView(iconFont.readAsBytesSync())),
        ))
        .load();
  }
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

/// 与仓库既有截图夹具一致：`buildAppTheme(Brightness.light)`，并把文字样式显式
/// 钉到已载入 msyh 的 `Roboto` 家族，保证无头渲染下中文与页面/横幅一致。
ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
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

/// 固定场景：390×844 / DPR 1 / 浅色；进入页面→点击"导出"→滚到范围提示横幅。
Future<void> _captureExportNotice(
  WidgetTester tester,
  Map<String, Object?> exportResponse,
) async {
  await _loadFonts();
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final connection = _EvidenceConnection(exportResponse: exportResponse);
  addTearDown(connection.close);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('p2-10-export-scope-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: BackupQuotaScreen(api: LifecycleApi(connection)),
      ),
    ),
  );
  await tester.pumpAndSettle();
  // 只点击导出（本页唯一会发生的写/网络动作是导出 POST）。
  await tester.ensureVisible(find.byKey(const Key('export-lifecycle')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('export-lifecycle')));
  await tester.pumpAndSettle();
  expect(find.byKey(const Key('lifecycle-action-notice')), findsOneWidget);
  // 把范围提示横幅滚入视口，截图展示"导出刚刚完成"的结果横幅。
  await tester.ensureVisible(find.byKey(const Key('lifecycle-action-notice')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('export scope notice — old client / old chat-only package', (
    tester,
  ) async {
    await _captureExportNotice(tester, _oldChatOnlyPackageResponse());
    // 基线文案（基线客户端与兼容模式的新客户端都应显示同一段原文）。
    expect(find.textContaining('已导出到内存'), findsOneWidget);
    expect(find.textContaining('当前仅导出有权读取的聊天记录'), findsOneWidget);
    expect(find.textContaining('不包含人格、记忆和附件内容'), findsOneWidget);
    expect(find.textContaining('不是完整账号备份'), findsOneWidget);
    expect(find.textContaining('secret-persona-text'), findsNothing);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('p2-10-export-scope-evidence')),
      matchesGoldenFile('$_goldenRoot$_goldenOld'),
    );
  }, skip: !_capture || _goldenOld.isEmpty);

  testWidgets('export scope notice — new client / new account-data package', (
    tester,
  ) async {
    await _captureExportNotice(tester, _newAccountDataPackageResponse());
    expect(find.textContaining('已导出到内存'), findsOneWidget);
    expect(
      find.textContaining(
        '当前导出不包含：provider/密钥配置、账号设置、VRM 模型资产、设备本地模型、'
        '附件（超出传输预算的部分未导出）。不是完整账号备份。',
      ),
      findsOneWidget,
    );
    // 新包不应再声称"仅导出聊天记录"（四域已随包）。
    expect(find.textContaining('当前仅导出有权读取的聊天记录'), findsNothing);
    expect(find.textContaining('不包含人格、记忆和附件内容'), findsNothing);
    expect(find.textContaining('secret-persona-text'), findsNothing);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('p2-10-export-scope-evidence')),
      matchesGoldenFile('$_goldenRoot$_goldenNew'),
    );
  }, skip: !_capture || !_newUi || _goldenNew.isEmpty);
}
