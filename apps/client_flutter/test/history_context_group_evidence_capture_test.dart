import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/ai_config/owner_history_context_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_history_context_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Read-only evidence connection for the 「高级配置」 group container: it only
/// answers the history-context settings GET and refuses every write.
class _EvidenceConnection extends HostConnection {
  _EvidenceConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method != 'GET') throw StateError('evidence capture does not write');
    if (!path.endsWith('/owner-history-context')) {
      throw StateError('unexpected GET $path');
    }
    return {
      'revision': 0,
      'enabled': true,
      'defaults': true,
      'updatedAt': null,
    };
  }
}

Future<void> _loadFont() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return;
  final bytes = font.readAsBytesSync();
  final iconFont = File(
    '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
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

ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(textTheme: base.textTheme.apply(fontFamily: 'Roboto'));
}

void main() {
  const capture = bool.fromEnvironment('HISTORY_CONTEXT_CAPTURE');

  testWidgets('advanced config group contains the history switch 390x844 light', (
    tester,
  ) async {
    await _loadFont();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final connection = _EvidenceConnection();
    addTearDown(connection.close);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('advanced-config-evidence'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _evidenceTheme(),
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: ExpansionTile(
                key: const Key('advanced-config-group'),
                initiallyExpanded: true,
                tilePadding: EdgeInsets.zero,
                title: const Text('高级配置'),
                subtitle: const Text('Provider、聊天绑定、预算与记忆'),
                children: [
                  OwnerHistoryContextSection(
                    api: OwnerHistoryContextApi(connection),
                    profile: 'profile-a',
                    aiLabel: '小鲸',
                    isCurrent: () => true,
                    canContactHost: () => true,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('advanced-config-evidence')),
      matchesGoldenFile(
        '../evidence/history-context/after/advanced-config-group.png',
      ),
    );
  }, skip: !capture);
}
