import 'dart:io';

import 'package:client_flutter/features/search/search_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/search_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Before/After evidence for the search invalid-argument and unbound copies
/// (A-14 / P2-1). The same driver runs on the baseline and on the fixed
/// revision with an identical 400 refusal and an identical missing connection.
class _Recorder {
  final List<String> queries = <String>[];
  Object? throwThis;

  Future<SearchOutcome> call(
    String query, {
    required int limit,
    String? conversationId,
    String? senderId,
    Object? kind,
    String? tag,
    String? authorId,
    DateTime? from,
    DateTime? to,
    String type = 'message',
    bool paged = false,
    String? cursor,
  }) async {
    queries.add(query);
    if (throwThis != null) throw throwThis!;
    return const SearchLoaded(<SearchHit>[]);
  }
}

void main() {
  Future<void> run(WidgetTester tester, bool invalid) async {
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

    final recorder = _Recorder()
      ..throwThis = invalid
          ? const HostRequestException(
              Failure(FailureCode.invalidArgument, 'bad query'),
            )
          : null;
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
          home: SearchScreen(search: invalid ? recorder.call : null),
        ),
      ),
    );
    await tester.pumpAndSettle();
    if (invalid) {
      await tester.enterText(find.byKey(const Key('search-query')), '鲸落');
      await tester.tap(find.byKey(const Key('search-submit')));
      await tester.pumpAndSettle();
    }
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('search-$stage-${invalid ? 'invalid' : 'unbound'}.png'),
    );
  }

  testWidgets('search 400 refusal before/after', (tester) async {
    await run(tester, true);
  });
  testWidgets('search unbound before/after', (tester) async {
    await run(tester, false);
  });
}
