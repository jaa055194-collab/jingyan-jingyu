import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/owner_ai_direct_api.dart';
import 'package:client_flutter/net/owner_ai_readiness_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'capture_support.dart';

void main() {
  testWidgets('after: fast and slow brain bindings are editable', (
    tester,
  ) async {
    await loadCaptureFonts();
    final host = CaptureHost();
    addTearDown(host.close);
    final model = CaptureModel();
    addTearDown(model.dispose);
    final direct = OwnerAiDirectApi(host);
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true, brightness: Brightness.light),
        home: AiConfigEditor(
          writer: AiConfigWriteApi(host, retryAuthentication: false),
          session: (model: model, isCurrent: () => true),
          ownedAiAccountIds: const ['ai-brain'],
          androidDetails: (
            aiLabel: '琉璃鲸',
            resolveIdentity: (_) => direct.registerOrResolve(
              'ai-brain',
              expectedOwnerAccountId: 'owner-brain',
              retryAuthentication: false,
            ),
            readiness: OwnerAiReadinessApi(host),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('android-ai-config-read')));
    await tester.pumpAndSettle();
    final models = find.byKey(const Key('android-ai-config-models'));
    await tester.ensureVisible(models);
    await tester.pumpAndSettle();
    await expectLater(models, matchesGoldenFile('brain-settings-after.png'));

    await tester.tap(find.byKey(const Key('brain-fast-edit')));
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(AlertDialog),
      matchesGoldenFile('brain-settings-fast-edit-after.png'),
    );
  });
}
