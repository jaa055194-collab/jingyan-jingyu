import 'package:client_flutter/features/settings/developer_settings_screen.dart';
import 'package:client_flutter/features/voice/voice_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/voice_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

Map<String, Object?> _profileJson() => {
  'aiId': 'profile-1',
  'provider': 'vendor-a',
  'model': 'model-x',
  'voiceId': 'voice-1',
  'params': {'speed': 1.0},
  'revision': 2,
  'consentRef': 'consent-1',
  'activatedAt': '2026-11-17T00:00:00.000Z',
  'pendingRevision': 3,
  'pendingParams': {'pitch': 1.0},
};

VoiceProfileView _profile() =>
    VoiceProfileView.fromJson(_profileJson(), expectedAiId: 'profile-1');

void main() {
  Future<void> pumpScreen(
    WidgetTester tester,
    Future<VoiceProfileView> Function(String aiId)? loadProfile,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: VoiceScreen(loadProfile: loadProfile)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('read-only profile renders and never shows parameter values', (
    tester,
  ) async {
    await pumpScreen(tester, (aiId) async {
      expect(aiId, 'profile-1');
      return _profile();
    });
    await tester.enterText(find.byKey(const Key('voice-ai-id')), 'profile-1');
    await tester.tap(find.byKey(const Key('voice-read')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('voice-profile')), findsOneWidget);
    expect(find.textContaining('provider：vendor-a'), findsOneWidget);
    expect(find.textContaining('model：model-x'), findsOneWidget);
    expect(find.textContaining('voiceId：voice-1'), findsOneWidget);
    expect(find.textContaining('revision：2'), findsOneWidget);
    expect(find.textContaining('待生效 revision：3'), findsOneWidget);
    expect(find.textContaining('参数键：speed'), findsOneWidget);
    // Parameter values and any secret material must not be rendered.
    expect(find.textContaining('1.0'), findsNothing);
    // No ticket/token UI is exposed; only the profile is shown.
    expect(find.textContaining('token'), findsNothing);
    expect(find.textContaining('Token'), findsNothing);
  });

  testWidgets(
    'host not-found is reported as missing, not as a configured profile',
    (tester) async {
      await pumpScreen(tester, (aiId) async {
        throw const HostRequestException(
          Failure(FailureCode.notFound, 'no profile'),
        );
      });
      await tester.enterText(find.byKey(const Key('voice-ai-id')), 'profile-1');
      await tester.tap(find.byKey(const Key('voice-read')));
      await tester.pumpAndSettle();

      expect(find.textContaining('未配置音色档案'), findsOneWidget);
      expect(find.textContaining('不是权限问题'), findsOneWidget);
      expect(find.byKey(const Key('voice-profile')), findsNothing);
    },
  );

  for (final code in [FailureCode.forbidden, FailureCode.unauthenticated]) {
    testWidgets('$code is reported as denied', (tester) async {
      await pumpScreen(tester, (aiId) async {
        throw HostRequestException(Failure(code, 'denied'));
      });
      await tester.enterText(find.byKey(const Key('voice-ai-id')), 'profile-1');
      await tester.tap(find.byKey(const Key('voice-read')));
      await tester.pumpAndSettle();

      expect(find.textContaining('无权读取'), findsOneWidget);
      expect(find.byKey(const Key('voice-profile')), findsNothing);
    });
  }

  testWidgets('malformed response is a safe unknown without leaking details', (
    tester,
  ) async {
    await pumpScreen(tester, (aiId) async {
      throw const FormatException('secret-detail-xyz');
    });
    await tester.enterText(find.byKey(const Key('voice-ai-id')), 'profile-1');
    await tester.tap(find.byKey(const Key('voice-read')));
    await tester.pumpAndSettle();

    expect(find.textContaining('状态未知'), findsOneWidget);
    expect(find.textContaining('宿主响应无法验证'), findsOneWidget);
    expect(find.textContaining('未连接宿主'), findsNothing);
    expect(find.textContaining('secret-detail-xyz'), findsNothing);
    expect(find.byKey(const Key('voice-profile')), findsNothing);
  });

  testWidgets('transport failure is distinct from a malformed response', (
    tester,
  ) async {
    await pumpScreen(tester, (aiId) async {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, 'secret-transport-xyz'),
      );
    });
    await tester.enterText(find.byKey(const Key('voice-ai-id')), 'profile-1');
    await tester.tap(find.byKey(const Key('voice-read')));
    await tester.pumpAndSettle();

    expect(find.textContaining('宿主暂不可用'), findsOneWidget);
    expect(find.textContaining('宿主响应无法验证'), findsNothing);
    expect(find.textContaining('secret-transport-xyz'), findsNothing);
    expect(find.byKey(const Key('voice-profile')), findsNothing);
  });

  testWidgets('no host connection loader disables reading and stays honest', (
    tester,
  ) async {
    await pumpScreen(tester, null);
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('voice-read')),
    );
    expect(button.onPressed, isNull);
    expect(find.byKey(const Key('voice-ai-id')), findsOneWidget);
    expect(find.textContaining('未连接宿主'), findsOneWidget);
    expect(find.textContaining('宿主暂不可用'), findsNothing);
  });

  testWidgets(
    'voice polish: help text explains id sourcing and metadata-only scope',
    (tester) async {
      await pumpScreen(tester, null);
      expect(find.byKey(const Key('voice-help')), findsOneWidget);
      expect(find.textContaining('ai_'), findsOneWidget);
      expect(find.textContaining('不代表音色可用'), findsOneWidget);
      expect(find.textContaining('当前入口未接线宿主连接'), findsOneWidget);
      // The entry help text (developer page) explains the workbench scope honestly.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DeveloperSettingsScreen(model: TestShellModel()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final entry = find.byKey(const Key('open-voice-workbench'));
      await tester.scrollUntilVisible(entry, 300);
      await tester.pumpAndSettle();
      expect(find.text('音色工作台'), findsWidgets);
      expect(find.textContaining('绑定已有音色'), findsOneWidget);
      expect(find.textContaining('厂商克隆与到期保活未接入时如实标注'), findsOneWidget);
    },
  );

  testWidgets(
    'voice files section is an honest unavailable gap with no list or playback',
    (tester) async {
      tester.view.physicalSize = const Size(800, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pumpScreen(tester, (aiId) async => _profile());
      final section = find.byKey(const Key('voice-assets-unavailable'));
      expect(section, findsOneWidget);
      expect(find.text('语音文件'), findsOneWidget);
      expect(find.textContaining('宿主未提供语音资产/文件列表路由'), findsOneWidget);
      expect(find.textContaining('合成音频不落盘'), findsOneWidget);
      // No fabricated rows and no playback controls anywhere on the screen.
      expect(find.byType(ListTile), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      expect(find.byIcon(Icons.play_circle_outline), findsNothing);
      expect(find.textContaining('播放音频'), findsNothing);
    },
  );

  testWidgets('developer page entry opens the voice workbench launcher', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DeveloperSettingsScreen(model: TestShellModel()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final entry = find.byKey(const Key('open-voice-workbench'));
    await tester.scrollUntilVisible(entry, 300);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();

    // Workbench is addressed by AI profile id; this test model is not the
    // runtime and has no own-AI list, so the launcher shows its honest empty
    // state instead of guessing an id.
    expect(find.text('音色工作台'), findsWidgets);
    expect(
      find.byKey(const Key('voice-workbench-launcher-empty')),
      findsOneWidget,
    );
  });
}
