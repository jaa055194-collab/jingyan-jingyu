import 'package:jingyu_host/src/config.dart';
import 'package:test/test.dart';

void main() {
  test('host Agent execution defaults to enabled', () {
    expect(HostConfig.fromEnvironment(const {}).agentExecutionEnabled, isTrue);
    expect(const HostConfig().agentExecutionEnabled, isTrue);
  });

  test(
    'host Agent execution accepts only explicit boolean environment values',
    () {
      expect(
        HostConfig.fromEnvironment(const {
          'JINGYU_AGENT_EXECUTION_ENABLED': 'true',
        }).agentExecutionEnabled,
        isTrue,
      );
      expect(
        HostConfig.fromEnvironment(const {
          'JINGYU_AGENT_EXECUTION_ENABLED': 'false',
        }).agentExecutionEnabled,
        isFalse,
      );
      expect(
        () => HostConfig.fromEnvironment(const {
          'JINGYU_AGENT_EXECUTION_ENABLED': 'disabled',
        }),
        throwsFormatException,
      );
    },
  );
}
