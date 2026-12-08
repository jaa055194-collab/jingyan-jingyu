import 'dart:io';

import 'package:client_flutter/features/moments/moments_screen.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A pre-AC-12 host payload: only the base moment fields, without the
/// attachment id and the generated-image markers added by AC-12.
Map<String, Object?> _legacyMoment({
  String id = 'moment-1',
  int seq = 1,
  String text = '今天的晚霞很好看',
  List<String> topics = const ['旅行'],
}) => {
  'id': id,
  'authorId': 'owner',
  'authorName': '小鲸',
  'visibility': 'friends',
  'text': text,
  'topics': topics,
  'seq': seq,
  'createdAt': '2026-11-20T08:00:00.000Z',
  'likeCount': 0,
  'commentCount': 0,
  'likedByMe': false,
};

/// Before/After evidence for decoding a legacy (pre-AC-12) host's moments.
///
/// The same driver runs on the baseline revision (Before) and on the fixed
/// revision (After) with an identical legacy payload, viewport, theme and fonts.
/// The loaders call the **real** `MomentFeed.fromJson` / `Moment.fromJson`
/// decoders on that payload, so the captured UI is exactly what the shipped
/// decoder produces; the HTTP transport path is covered separately by
/// `test/moments_api_test.dart` (real loopback HTTP server).
void main() {
  testWidgets('legacy host feed, compose and publish', (tester) async {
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

    var feedLoads = 0;
    var publishes = 0;
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
          home: MomentsScreen(
            loadFeed: ({int? afterSeq, int limit = 20, String? topic}) async {
              feedLoads++;
              return MomentFeed.fromJson({
                'moments': [_legacyMoment()],
                'hasMore': false,
                'nextAfterSeq': 1,
              });
            },
            publish: ({required text, required visibility, required topics}) async {
              publishes++;
              return Moment.fromJson(_legacyMoment(seq: 2, text: text));
            },
            myAccountId: 'owner',
          ),
        ),
      ),
    );
    debugPrint('CAPTURE: pumped, settling');
    await tester.pumpAndSettle();
    debugPrint('CAPTURE: settled');

    Future<void> capture(String name) async {
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(boundary),
        matchesGoldenFile('moments-legacy-$stage-$name.png'),
      );
    }

    await capture('feed');
    debugPrint('CAPTURE: feed captured');
    await tester.tap(find.byKey(const Key('moments-open-compose')));
    debugPrint('CAPTURE: compose tapped');
    await tester.pumpAndSettle();
    debugPrint('CAPTURE: compose settled');
    expect(find.byKey(const Key('moments-compose-sheet')), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('moments-compose-text')),
      '新动态：今天的晚霞也很好看',
    );
    debugPrint('CAPTURE: text entered');
    await tester.enterText(find.byKey(const Key('moments-compose-topics')), '旅行');
    await tester.tap(find.byKey(const Key('moments-compose-all')));
    await tester.pumpAndSettle();
    debugPrint('CAPTURE: topics and visibility set');
    await capture('compose');
    await tester.tap(find.byKey(const Key('moments-compose-submit')));
    debugPrint('CAPTURE: submit tapped');
    await tester.pumpAndSettle();
    debugPrint('CAPTURE: submit settled');
    await capture('published');
    expect(feedLoads, 1);
    expect(publishes, 1);
    debugPrint('CAPTURE: done');
  });
}
