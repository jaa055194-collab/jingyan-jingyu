import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/features/world/public_vrm_panel.dart';
import 'package:client_flutter/features/world/public_vrm_service.dart';
import 'package:client_flutter/platform/native_platform.dart';

import 'public_vrm_service_test.dart' show FakePublicHost;

// No real file I/O inside testWidgets: the widget test never touches the cache
// store, so a path that is not created on disk is enough.
PublicVrmService serviceFor(FakePublicHost host) => PublicVrmService(
  accountId: 'owner-1',
  api: host,
  cacheDir: Directory('${Directory.systemTemp.path}/vrm-e8-panel'),
  selectionStore: InMemoryPublicVrmSelectionStore(),
);

void main() {
  testWidgets(
    'app lock keeps management accessible without native picker handoff',
    (tester) async {
      final service = serviceFor(FakePublicHost());
      await tester.pumpWidget(
        MaterialApp(
          home: PublicVrmPanel(
            service: service,
            allowPicker: false,
            pickFile: () async => throw StateError('unexpected native picker'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('应用锁已开启'), findsOneWidget);
      expect(
        tester
            .widget<CheckboxListTile>(
              find.byKey(const Key('public-vrm-consent')),
            )
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('public-vrm-upload')))
            .onPressed,
        isNull,
      );
      expect(find.textContaining('我的 VRM 资产'), findsOneWidget);
    },
  );

  testWidgets('公开 VRM：勾选风险确认后才能上传；上传后资产出现并可设为公开形象', (tester) async {
    final host = FakePublicHost();
    final service = serviceFor(host);
    final bytes = Uint8List.fromList(<int>[1, 2, 3, 4]);
    await tester.pumpWidget(
      MaterialApp(
        home: PublicVrmPanel(
          service: service,
          pickFile: () async =>
              const PickedAttachment(path: 'ignored', name: 'alice.vrm'),
          readFile: (_) async => bytes,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('服务器不校验授权，风险由上传者承担'), findsOneWidget);
    final uploadBefore = tester.widget<FilledButton>(
      find.byKey(const Key('public-vrm-upload')),
    );
    expect(uploadBefore.onPressed, isNull, reason: '未勾选确认前上传按钮禁用');

    await tester.tap(find.byKey(const Key('public-vrm-consent')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('public-vrm-upload')));
    await tester.pumpAndSettle();

    final sha = vrmSha256Hex(bytes);
    expect(host.completed.containsKey(sha), isTrue);
    expect(find.text('alice.vrm'), findsOneWidget);

    await tester.tap(find.byTooltip('设为公开形象'));
    await tester.pumpAndSettle();
    expect(host.registered.single['modelId'], sha);
    expect(find.text('当前公开形象（账号级）'), findsOneWidget);
  });

  testWidgets('未勾选确认时不上传，取消按钮不出现', (tester) async {
    final host = FakePublicHost();
    final service = serviceFor(host);
    await tester.pumpWidget(
      MaterialApp(home: PublicVrmPanel(service: service)),
    );
    await tester.pumpAndSettle();
    expect(find.text('取消上传'), findsNothing);
    expect(host.chunks, isEmpty);
  });
}
