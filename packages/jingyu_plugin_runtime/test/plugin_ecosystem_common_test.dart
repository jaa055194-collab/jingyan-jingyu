import 'package:jingyu_plugin_runtime/src/plugin_ecosystem_common.dart';
import 'package:test/test.dart';

void main() {
  test('cancellation is observable and cannot be undone', () {
    final cancellation = PluginOperationCancellation();
    expect(cancellation.isCancelled, isFalse);

    cancellation.cancel();
    cancellation.cancel();

    expect(cancellation.isCancelled, isTrue);
  });
}
