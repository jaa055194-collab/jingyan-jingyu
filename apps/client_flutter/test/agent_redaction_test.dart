import 'package:client_flutter/features/agent/agent_redaction.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('approval summaries are bounded and redact common credentials', () {
    final secret = 'unit-test-secret';
    final summary = AgentSafeSummary.summarize(
      'path=note.txt\nAuthorization: Bearer $secret\napi_key=$secret\n'
      '${'x' * 1500}',
    );

    expect(summary, contains('path=note.txt'));
    expect(summary, contains('已隐藏'));
    expect(summary, isNot(contains(secret)));
    expect(summary.length, lessThanOrEqualTo(1024));
    expect(summary, endsWith('…'));
  });
}
