import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/diary_screen.dart';
import 'package:client_flutter/features/companion/memory_library_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_memory_library_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Registers a CJK font so the evidence goldens render readable owner text
/// instead of tofu boxes. Absent on non-Windows runners, where the golden test
/// is skipped rather than compared against a different font.
Future<bool> _loadCjkFont() async {
  const candidates = [
    r'C:\Windows\Fonts\msyh.ttc',
    r'C:\Windows\Fonts\simhei.ttf',
  ];
  for (final path in candidates) {
    final file = File(path);
    if (!file.existsSync()) continue;
    final bytes = await file.readAsBytes();
    final loader = FontLoader('Roboto')
      ..addFont(Future.value(ByteData.sublistView(bytes)));
    await loader.load();
    return true;
  }
  return false;
}

/// Widget evidence for the two owner-facing fixes in this change.
///
/// 390×844 logical pixels at DPR 1 in light mode, same fixture as the baseline
/// capture. The `before` goldens were rendered by the same scenario on
/// baseline main (0a70798d) in a temporary worktree; this file renders the
/// `after` goldens. Regenerate with
/// `flutter test --update-goldens test/memory_diary_material_evidence_test.dart`.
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
    if (path.contains('/memory-library/')) {
      throw const HostRequestException(
        Failure(FailureCode.forbidden, 'Memory library not authorized'),
      );
    }
    if (path.contains('/owner-diary-material')) {
      return {
        'revision': 0,
        'readItinerary': false,
        'readChat': false,
        'defaults': true,
        'updatedAt': null,
      };
    }
    if (path.contains('/diary')) {
      return {
        'items': [
          {
            'id': 'diary-1',
            'day': '2026-12-14',
            'status': 'written',
            'written': true,
            'visible': false,
            'content': null,
            'skippedReason': null,
            'shareOfferId': 'offer-1',
            'sharePending': true,
            'attachmentId': null,
            'generationId': null,
            'generated': false,
            'generatedLabel': null,
            'createdAt': '2026-12-14T15:40:00.000Z',
          },
        ],
      };
    }
    throw StateError('unexpected $method $path');
  }
}

void main() {
  late bool fontReady;
  setUpAll(() async {
    fontReady = await _loadCjkFont();
  });

  Future<void> pumpEvidence(WidgetTester tester, Widget screen) async {
    tester.view.physicalSize = const ui.Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(Brightness.light),
        home: screen,
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('after: memory library unauthorized names the real switch', (
    tester,
  ) async {
    if (!fontReady) return;
    final connection = _EvidenceConnection();
    addTearDown(connection.close);
    await pumpEvidence(
      tester,
      MemoryLibraryScreen(
        api: OwnerMemoryLibraryApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '米粒',
        onOpenAutoMemory: () {},
      ),
    );
    expect(
      find.byKey(const Key('memory-library-open-auto-memory')),
      findsOneWidget,
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile(
        '../evidence/memory-diary-material/after/memory-library-unauthorized.png',
      ),
    );
  });

  testWidgets('after: diary screen shows the two default-off switches', (
    tester,
  ) async {
    if (!fontReady) return;
    final connection = _EvidenceConnection();
    addTearDown(connection.close);
    await pumpEvidence(
      tester,
      DiaryScreen(
        api: CompanionApi(connection),
        aiAccountId: 'ai-1',
        aiDisplayName: '米粒',
      ),
    );
    expect(find.byKey(const Key('diary-material-card')), findsOneWidget);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile(
        '../evidence/memory-diary-material/after/diary-screen.png',
      ),
    );
  });
}
