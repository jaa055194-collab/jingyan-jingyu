import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/ai_config/owner_auto_memory_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_auto_memory_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Opt-in evidence harness. Renders the real owner auto-memory section at
/// 390x844 light with synthetic data only (no live host, no real user data).
/// Before capture runs against baseline main a286c53; after capture runs
/// against the three-layer slice. Same scenario, same viewport, same theme.
const _target = {
  'providerId': 'fixture-provider',
  'model': 'fixture-model',
  'origin': 'https://provider.example.invalid:8443',
  'token': 'target-token-A',
};
const _created = '2026-01-01T09:00:00.000Z';

Map<String, Object?> _entry(
  String id,
  String text,
  String tier,
  String status,
) => {
  'id': id,
  'text': text,
  'tier': tier,
  'status': status,
  'createdAt': _created,
};

class _EvidenceConnection extends HostConnection {
  _EvidenceConnection({List<Map<String, Object?>>? privateEntries})
    : private = privateEntries ?? <Map<String, Object?>>[],
      super(Uri.parse('http://fixture.invalid'), 'fixture');

  int revision = 1;
  final normal = <Map<String, Object?>>[
    _entry('mem-t0', '记住我喜欢桂花', 't0', 'active'),
    _entry('mem-t1', '我最近睡得很晚', 't1', 'pending'),
  ];
  final List<Map<String, Object?>> private;

  Map<String, Object?> _list(List<Map<String, Object?>> entries) => {
    'revision': revision,
    'maxEntries': 50,
    'entries': entries,
  };

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    if (path.endsWith('/settings')) {
      return {'revision': revision, 'enabled': true, 'target': _target};
    }
    if (path.endsWith('/private')) {
      return Map<String, Object?>.from(_list(private));
    }
    return Map<String, Object?>.from(_list(normal));
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    final expected = body!['expectedRevision'];
    if (expected is! int || expected != revision) {
      throw const HostRequestException(
        Failure(FailureCode.conflict, 'revision changed'),
      );
    }
    final segments = path.split('/');
    if (method == 'POST' && path.endsWith('/confirm')) {
      normal.firstWhere(
        (e) => e['id'] == segments[segments.length - 2],
      )['status'] = 'active';
    } else if (method == 'POST' && path.endsWith('/reject')) {
      normal.removeWhere((e) => e['id'] == segments[segments.length - 2]);
    } else if (method == 'POST' && path.endsWith('/private')) {
      final mid = segments[segments.length - 2];
      final moved = Map<String, Object?>.from(
        normal.removeAt(normal.indexWhere((e) => e['id'] == mid)),
      );
      moved['tier'] = 't2';
      private.add(moved);
    } else if (method == 'DELETE' && path.contains('/private/')) {
      private.removeWhere((e) => e['id'] == segments.last);
    } else {
      throw StateError('unexpected route $method $path');
    }
    revision += 1;
    if (path.contains('/private')) {
      return Map<String, Object?>.from(_list(private));
    }
    return Map<String, Object?>.from(_list(normal));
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

void main() {
  const before = bool.fromEnvironment('MEMORY_LAYERS_BEFORE');
  const after = bool.fromEnvironment('MEMORY_LAYERS_AFTER');
  const imageKey = Key('memory-layers-evidence');

  Future<void> pump(WidgetTester t, _EvidenceConnection connection) async {
    await _loadFont();
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final api = OwnerAutoMemoryApi(connection);
    await t.pumpWidget(
      RepaintBoundary(
        key: imageKey,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: Scaffold(
            body: SingleChildScrollView(
              child: OwnerAutoMemorySection(
                api: api,
                profile: 'profile-a',
                aiLabel: '示例 A',
                isCurrent: () => true,
                canContactHost: () => true,
              ),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.ensureVisible(find.byKey(const Key('auto-memory-read')));
    await t.tap(find.byKey(const Key('auto-memory-read')));
    await t.pumpAndSettle();
  }

  testWidgets('before three-layer slice 390x844 light', (t) async {
    await pump(t, _EvidenceConnection());
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile('../evidence/memory-layers/before-390x844-light.png'),
    );
  }, skip: !before);

  testWidgets('after three-layer slice 390x844 light', (t) async {
    await pump(t, _EvidenceConnection());
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile('../evidence/memory-layers/after-390x844-light.png'),
    );
  }, skip: !after);

  testWidgets('after private T2 block 390x844 light', (t) async {
    final connection = _EvidenceConnection(
      privateEntries: [_entry('mem-t2', '私密：证件号码片段', 't2', 'active')],
    );
    await pump(t, connection);
    await t.ensureVisible(find.byKey(const Key('auto-memory-private-section')));
    await t.pumpAndSettle();
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile(
        '../evidence/memory-layers/after-private-390x844-light.png',
      ),
    );
  }, skip: !after);
}
