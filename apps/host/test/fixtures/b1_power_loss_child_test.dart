import 'dart:io';

import 'package:test/test.dart';

import 'b1_power_loss_fixture.dart';

/// Child-only test entry. Normal test discovery skips it; the power-loss test
/// in `b1_upgrade_test.dart` runs this file through the test runner so the
/// native SQLite asset is resolved just like any other test, then observes the
/// process exit code and recovered database state.
void main() {
  final dbPath = Platform.environment['B1_POWER_LOSS_DB'];
  if (dbPath == null) {
    test(
      'power-loss child fixture',
      () {},
      skip: 'invoked only by b1_upgrade_test.dart',
    );
    return;
  }
  test('terminate inside an uncommitted backfill batch', () async {
    await runPowerLossChild(
      dbPath: dbPath,
      markerPath: Platform.environment['B1_POWER_LOSS_MARKER']!,
    );
  });
}
