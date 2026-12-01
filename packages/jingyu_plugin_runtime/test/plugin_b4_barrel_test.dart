import 'package:jingyu_plugin_runtime/plugin_b4.dart';
import 'package:test/test.dart';

void main() {
  test('B4 public entrypoint exposes the pure-Dart runtime surface', () {
    expect(PluginOperationLock(), isA<PluginOperationLock>());
    expect(PluginHostExtensionPermission.tool, 'agent.tool');
    expect(PluginHmrStatus.applied, isNotNull);
    expect(generatedPluginAllowedPermissions, contains('storage'));
    expect(mcpProtocolVersion, '2025-06-18');
  });
}
