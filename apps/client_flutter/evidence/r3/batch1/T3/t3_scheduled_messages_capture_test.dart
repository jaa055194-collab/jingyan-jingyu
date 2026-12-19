import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../test/support/scheduled_messages_fixture.dart';

/// R3/T3 Before/After evidence for the personal timers (group scheduled
/// messages) page: per-ID next plan / catch-up deadline / pending state /
/// skip reason.
///
/// Same driver, viewport (390x844, DPR 1), light app theme, fonts and fixed
/// rows on both revisions; BEFORE runs on main@1bb7b3fa. The T3 per-row
/// optional fields are only added for the AFTER stage, because the baseline
/// client parses scheduled-message rows with an exact 4-key match and would
/// reject unknown keys outright.
///
/// Run from `apps/client_flutter`:
///   flutter test --no-pub --update-goldens \
///     evidence/r3/batch1/T3/t3_scheduled_messages_capture_test.dart \
///     --dart-define=CAPTURE_STAGE=before|after \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=`<Flutter SDK>`\bin\cache\artifacts\material_fonts\materialicons-regular.otf
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const stage = String.fromEnvironment('CAPTURE_STAGE');
  const after = stage == 'after';

  testWidgets('T3 scheduled messages per-ID', (t) async {
    expect(stage, anyOf('before', 'after'));
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT is required');
    expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT is required');
    for (final (family, font) in [
      ('Roboto', cjk),
      ('Ahem', cjk),
      ('FlutterTest', cjk),
      ('MaterialIcons', icons),
    ]) {
      final data = File(font).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(data)))).load();
    }

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);

    final (fixture, runtime) = (await t.runAsync(() async {
      final fixture = await ScheduledMessagesFixture.create();
      fixture.rows['t3-pending'] = {
        'id': 't3-pending',
        'conversationId': pinsChat,
        'deliverAt': scheduledInstant.toIso8601String(),
        'status': 'pending',
        if (after) ...{
          'nextDueLocal': '2090-06-15 09:32',
          'catchUpUntilUtc': '2090-06-15T01:47:00.000Z',
          'pendingState': 'due',
          'lastSkipReason': null,
          'lastSkipDetail': null,
        },
      };
      fixture.rows['t3-expired'] = {
        'id': 't3-expired',
        'conversationId': pinsChat,
        'deliverAt': scheduledInstant.toIso8601String(),
        'status': 'expired',
        if (after) ...{
          'lastSkipReason': 'expired',
          'lastSkipDetail': 'validity_elapsed',
        },
      };
      return (fixture, await fixture.open());
    }))!;

    final boundary = GlobalKey();
    try {
      await showScheduleChat(t, runtime, boundary: boundary);
      await tapScheduleAndWait(t, 'open-scheduled-messages', 'schedule-compose');
      expect(scheduleKey('schedule-row-t3-pending'), findsOneWidget);
      expect(scheduleKey('schedule-row-t3-expired'), findsOneWidget);
      expect(t.takeException(), isNull);
      await expectLater(
        find.byKey(boundary),
        matchesGoldenFile('$stage/scheduled-messages.png'),
      );
    } finally {
      await t.pumpWidget(const SizedBox.shrink());
      runtime.dispose();
      await t.runAsync(fixture.cleanup);
    }
  });
}
