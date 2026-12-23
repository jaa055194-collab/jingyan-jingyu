// R3/A4-1 配额与生命周期页 Before/After 证据捕获。
//
// 运行方式（Windows 桌面，真实 App 主题）：
//   flutter test evidence/r3/batch2/A4/quota_capture_test.dart ^
//     --dart-define=CAPTURE_PATH=evidence/r3/batch2/A4/after/quota-warning.png ^
//     --dart-define=CAPTURE_MODE=after ^
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf ^
//     --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
//
// CAPTURE_MODE=before 在基线 main（f16336e4）上运行并只喂旧 4 字段响应（旧宿主
// 行为），CAPTURE_MODE=after 在本分支运行并喂 R3/A4 扩展响应；两者使用同一账号
// 状态（已用 900 MiB / 配额 1 GiB / 磁盘 9 B / 100 B）。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/lifecycle/backup_quota_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const int _mib = 1024 * 1024;
const int _gib = 1024 * _mib;

class _CaptureApi extends LifecycleApi {
  _CaptureApi(this.extended)
    : super(HostConnection(Uri.parse('http://127.0.0.1:1'), 'capture'));

  final bool extended;

  @override
  Future<LifecycleQuotaStatus> readQuota({
    bool retryAuthentication = true,
  }) async {
    final base = <String, Object?>{
      'usedBytes': 900 * _mib,
      'quotaBytes': _gib,
      'diskFreeBytes': 9,
      'diskTotalBytes': 100,
    };
    if (!extended) return LifecycleQuotaStatus.fromJson(base);
    return LifecycleQuotaStatus.fromJson({
      ...base,
      'reservedBytes': 16 * _mib,
      'quotaWarning': true,
      'diskWarning': true,
      'alerts': [
        {
          'id': 1,
          'threshold': 'warning_80',
          'usedBytes': 900 * _mib,
          'reservedBytes': 16 * _mib,
          'quotaBytes': _gib,
          'createdAt': '2026-12-20T10:00:00.000000Z',
        },
      ],
    });
  }

  @override
  Future<LifecycleDepartureSurvey> readDepartureSurvey({
    bool retryAuthentication = true,
  }) async => LifecycleDepartureSurvey.fromJson({
    'objectCounts': {'conversations': 2, 'messages': 10},
    'momentsToAnonymize': 1,
    'totalObjects': 12,
  });

  @override
  Future<LifecycleCleanupPreview> readCleanupPreview({
    bool retryAuthentication = true,
  }) async {
    final base = <String, Object?>{
      'dayKey': '2026-12-21',
      'remindSoon': {'video': 1, 'voice': 0},
      'expiring': {'video': 0, 'voice': 0},
      'totalHeld': {'video': 2, 'voice': 3},
    };
    if (!extended) return LifecycleCleanupPreview.fromJson(base);
    return LifecycleCleanupPreview.fromJson({
      ...base,
      'items': [
        {
          'attachmentId': 'att-remind',
          'kind': 'video',
          'sizeBytes': 12 * _mib,
          'createdAt': '2026-09-27T00:00:00.000Z',
          'expiresAt': '2026-12-26T00:00:00.000Z',
          'daysLeft': 5,
          'state': 'remind',
          'reminded': false,
        },
        {
          'attachmentId': 'att-expired',
          'kind': 'video',
          'sizeBytes': 3 * _mib,
          'createdAt': '2026-09-01T00:00:00.000Z',
          'expiresAt': '2026-11-30T00:00:00.000Z',
          'daysLeft': -21,
          'state': 'expired',
          'reminded': true,
        },
      ],
    });
  }
}

void main() {
  testWidgets('capture quota lifecycle screen', (tester) async {
    const output = String.fromEnvironment('CAPTURE_PATH');
    const mode = String.fromEnvironment('CAPTURE_MODE', defaultValue: 'after');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(output, isNotEmpty);
    expect(font, isNotEmpty);
    expect(icons, isNotEmpty);
    for (final family in ['Ahem', 'Roboto', 'FlutterTest']) {
      final bytes = File(font).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    final iconBytes = File(icons).readAsBytesSync();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();

    tester.view.physicalSize = const Size(1280, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildAppTheme(Brightness.light),
          home: BackupQuotaScreen(
            api: _CaptureApi(mode != 'before'),
            canWritePlaintext: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('配额与生命周期状态'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));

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
    final file = File(output);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(
      png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
