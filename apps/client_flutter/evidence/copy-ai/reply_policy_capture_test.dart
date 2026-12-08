import 'dart:io';

import 'package:client_flutter/features/ai_config/reply_policy_card.dart';
import 'package:client_flutter/features/ai_config/skipped_messages_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/reply_policy_api.dart';
import 'package:client_flutter/net/skipped_messages_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Before/After evidence for the reply-policy read failure copy (A-05/C1).
///
/// The fake host refuses the policy read with 403 on both revisions. On the
/// baseline the card blames the host ("宿主可能不支持该设置…") and offers no
/// retry at all; on the fixed revision it names the real cause (persona not
/// initialized / no permission) and keeps a visible 重新读取 button.
const _ai = 'profile-a';
const _policyPath = '/api/v1/ai-profiles/profile-a/reply-policy';
const _skippedPath = '/api/v1/ai-profiles/profile-a/skipped-messages';

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://reply-ui.invalid'), 'synthetic');

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    if (path == _policyPath) {
      throw HostRequestException(
        const Failure(FailureCode.forbidden, 'synthetic'),
      );
    }
    throw HostRequestException(
      const Failure(FailureCode.notFound, 'synthetic'),
    );
  }

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    throw HostRequestException(
      const Failure(FailureCode.notFound, 'synthetic'),
    );
  }
}

void main() {
  testWidgets('reply-policy read failure before/after', (tester) async {
    const stage = String.fromEnvironment('CAPTURE_STAGE');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(stage, anyOf('before', 'after'));
    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final host = _FakeConnection();
    addTearDown(host.close);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
          home: Scaffold(
            body: SingleChildScrollView(
              child: ReplyPolicyCard(
                api: ReplyPolicyApi(host),
                skippedMessages: SkippedMessagesApi(host),
                profileId: _ai,
                aiLabel: '示例 A',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final read = find.byKey(const Key('reply-policy-read'));
    await tester.ensureVisible(read);
    await tester.pump();
    await tester.tap(read);
    await tester.pumpAndSettle();

    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('reply-policy-$stage-read-failure.png'),
    );
  });
}
