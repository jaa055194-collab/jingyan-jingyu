import 'package:flutter/widgets.dart' show Key;
import 'package:flutter_test/flutter_test.dart';

/// The AI config editor renders the selected profile label in more than one
/// region. Scope the assertion to the keyed selected-profile region so the
/// duplicate summary text cannot make the finder ambiguous.
void expectSelectedProfile(WidgetTester tester, String profileId) {
  expect(
    find.descendant(
      of: find.byKey(const Key('ai-config-selected-profile-region')),
      matching: find.text('档案：$profileId'),
    ),
    findsOneWidget,
  );
}
