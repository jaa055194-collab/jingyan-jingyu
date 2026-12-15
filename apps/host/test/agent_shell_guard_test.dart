import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_shell_guard.dart';
import 'package:test/test.dart';

void main() {
  Map<String, dynamic> command(String value) => {'command': value};

  test('redirection, chaining and expansion shapes are blocked', () {
    const blocked = [
      'echo out>file.txt',
      'echo out > file.txt',
      'echo out>>file.txt',
      'echo x<input.txt',
      'echo x | more',
      'echo one; echo two',
      'echo one&&echo two',
      'echo one||echo two',
      'echo one&',
      'echo `pwd`',
      r'echo $(pwd)',
      r'echo ${HOME}',
      r'echo $HOME',
      'echo one\necho two',
      'echo one\recho two',
    ];
    for (final value in blocked) {
      expect(
        agentShellGuardReason(command(value)),
        agentShellBlockedReason,
        reason: value,
      );
    }
  });

  test('plain allowlisted commands pass the guard', () {
    for (final value in const ['echo hello', 'printf "a b"', 'pwd']) {
      expect(agentShellGuardReason(command(value)), isNull, reason: value);
    }
  });

  test('a missing or non-string command fails closed', () {
    expect(agentShellGuardReason(const {}), agentShellBlockedReason);
    expect(
      agentShellGuardReason(const {'command': 42}),
      agentShellBlockedReason,
    );
  });

  test('the fixed reason never echoes the untrusted command', () {
    const value = r'echo $SECRET_HOST_VALUE>leak.txt';
    final reason = agentShellGuardReason(command(value))!;
    expect(reason, agentShellBlockedReason);
    expect(reason, isNot(contains('SECRET_HOST_VALUE')));
    expect(reason, isNot(contains('leak.txt')));
    expect(reason, isNot(contains(r'$')));
    expect(reason, isNot(contains('>')));
  });

  test('the blocked reason points to save_file and forbids retry loops', () {
    expect(agentShellBlockedReason, contains('save_file'));
    expect(agentShellBlockedReason, contains('do not retry equivalent'));
    expect(agentShellBlockedReason, isNot(contains('Retry with one plain')));
  });

  test('the cube allowlist and shell capability defaults are unchanged', () {
    final defaults = AgentPolicy.defaults();
    expect(defaults.capabilities[AgentCapability.shell], isTrue);
    expect(defaults.grantFor('bash'), AgentToolGrant.ask);
    expect(agentShellAllowlist, {'echo', 'printf', 'pwd'});
  });
}
