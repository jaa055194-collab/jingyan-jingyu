import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/companion/memory_library_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/own_ai_api.dart';
import 'package:client_flutter/net/owner_memory_library_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Read-only evidence connection: it answers the memory-library GETs and
/// refuses every write, so a capture can never mutate host state.
class _EvidenceConnection extends HostConnection {
  _EvidenceConnection({required this.unauthorized})
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final bool unauthorized;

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
    if (unauthorized) {
      throw const HostRequestException(
        Failure(FailureCode.forbidden, 'Memory library not authorized'),
      );
    }
    if (path.contains('/context')) {
      return {
        'available': true,
        'tokenAccounting': 'unavailable',
        'window': 'last_20_messages',
        'recentMessages': 4,
        'recentBytes': 2048,
        'memoryBytes': 1024,
      };
    }
    if (path.contains('/health')) {
      return {
        'available': true,
        'generation': 'g1',
        'settingsRevision': 1,
        'gates': [
          {'id': 'memory_capture', 'state': 'granted', 'reason': 'enabled'},
          {'id': 'memory_inject', 'state': 'granted', 'reason': 'snapshot'},
          {'id': 'recall', 'state': 'not_connected', 'reason': 'table_missing'},
          {
            'id': 'summaries',
            'state': 'granted',
            'reason': 'summary_enabled',
          },
        ],
      };
    }
    if (path.contains('/memories')) {
      return {
        'available': true,
        'items': [
          {
            'id': 'm-1',
            'tier': 't0',
            'status': 'active',
            'createdAt': '2026-01-01T00:00:00.000Z',
            'preview': '记住我喜欢桂花',
          },
          {
            'id': 'm-2',
            'tier': 't1',
            'status': 'pending',
            'createdAt': '2026-01-02T00:00:00.000Z',
            'preview': '记住我的猫叫年糕',
          },
        ],
        'nextAfter': null,
      };
    }
    if (path.contains('/summaries/')) {
      return {
        'available': true,
        'summaryId': 's-1',
        'status': 'published',
        'kind': 'rolling',
        'version': 1,
        'recordedAt': '2026-01-01T00:00:00.000Z',
        'text': 'owner: 记住我喜欢桂花\nai: 好，我记住了',
        'sourceCount': 2,
        'sources': [
          {'messageId': 'msg-1', 'sentAt': '2026-01-01T00:00:00.000Z'},
          {'messageId': 'msg-2', 'sentAt': '2026-01-01T00:01:00.000Z'},
        ],
      };
    }
    return {
      'available': true,
      'items': [
        {
          'summaryId': 's-1',
          'status': 'published',
          'kind': 'rolling',
          'version': 1,
          'sourceCount': 2,
          'recordedAt': '2026-01-01T00:00:00.000Z',
          'preview': 'owner: 记住我喜欢桂花',
        },
      ],
      'nextAfter': null,
    };
  }
}

Future<void> _loadFont() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return;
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
    )..addFont(Future.value(ByteData.sublistView(font.readAsBytesSync()))))
        .load();
  }
}

ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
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

Future<void> _pump(WidgetTester tester, Widget home) async {
  await _loadFont();
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const Key('memory-library-evidence'),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _evidenceTheme(),
        home: home,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  const capture = bool.fromEnvironment('MEMORY_LIBRARY_CAPTURE');

  testWidgets('companion home with the memory library entry', (tester) async {
    final connection = _EvidenceConnection(unauthorized: false);
    addTearDown(connection.close);
    await _pump(
      tester,
      CompanionHomeScreen(
        api: CompanionApi(connection),
        loadOwnedAi: () async => const [
          OwnedAiAccount(accountId: 'ai-1', displayName: '小鲸', disabled: false),
        ],
      ),
    );
    expect(find.byKey(const Key('open-memory-library')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('memory-library-evidence')),
      matchesGoldenFile(
        '../evidence/memory-library/after/companion-home-entry.png',
      ),
    );
  }, skip: !capture);

  testWidgets('memory library read-only page', (tester) async {
    final connection = _EvidenceConnection(unauthorized: false);
    addTearDown(connection.close);
    await _pump(
      tester,
      MemoryLibraryScreen(
        api: OwnerMemoryLibraryApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
    );
    expect(find.byKey(const Key('memory-library-body')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('memory-library-evidence')),
      matchesGoldenFile('../evidence/memory-library/after/memory-library.png'),
    );
  }, skip: !capture);

  testWidgets('memory library unauthorized state', (tester) async {
    final connection = _EvidenceConnection(unauthorized: true);
    addTearDown(connection.close);
    await _pump(
      tester,
      MemoryLibraryScreen(
        api: OwnerMemoryLibraryApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
      ),
    );
    expect(find.byKey(const Key('memory-library-unauthorized')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('memory-library-evidence')),
      matchesGoldenFile(
        '../evidence/memory-library/after/memory-library-unauthorized.png',
      ),
    );
  }, skip: !capture);

  testWidgets('memory library summary detail', (tester) async {
    final connection = _EvidenceConnection(unauthorized: false);
    addTearDown(connection.close);
    await _pump(
      tester,
      MemoryLibrarySummaryDetailScreen(
        api: OwnerMemoryLibraryApi(connection),
        aiAccountId: 'ai-1',
        summaryId: 's-1',
      ),
    );
    expect(
      find.byKey(const Key('memory-library-summary-detail')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(const Key('memory-library-evidence')),
      matchesGoldenFile(
        '../evidence/memory-library/after/memory-library-summary-detail.png',
      ),
    );
  }, skip: !capture);
}
