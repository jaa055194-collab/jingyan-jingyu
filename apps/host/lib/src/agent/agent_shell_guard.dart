/// Host-side guard for the agent's `bash` tool.
///
/// The shell capability stays enabled by default with a per-call approval
/// prompt, but an approved command must not become a file-write, command
/// chain or environment-expansion path that bypasses the file/app
/// capabilities:
///
/// * `>`/`>>`/`<` redirect files (a write that bypasses `fileWrite`);
/// * `|`, `;`, `&&`, `||`, `&` and newlines chain or background additional
///   commands;
/// * backticks, `$(...)`, `${...}` and any other `$` expand commands or host
///   environment variables into the tool result (and from there into the
///   model context).
///
/// [AgentCoreSupervisor] checks [agentShellGuardReason] in its
/// `beforeToolCall` hook BEFORE the approval hook runs, so a blocked command
/// is never prompted for and never executes. Blocking returns an ordinary
/// error tool result: the run continues and the model can retry with a plain
/// allowlisted command.
library;

/// The cube tool allowlist for the agent shell. Unchanged by the guard: the
/// shell capability and its per-call approval prompt stay exactly as they
/// were before C3.
const Set<String> agentShellAllowlist = {'echo', 'printf', 'pwd'};

/// Fixed, secret-free rejection reason.
///
/// It deliberately never echoes the untrusted command text (and therefore
/// never a host environment value that the command may have expanded), so a
/// blocked command cannot push that content into the model context through
/// the reason string.
const String agentShellBlockedReason =
    'Shell command blocked: redirects, input redirects, pipes, command '
    'chaining, background separators and variable/command expansion are not '
    'allowed in this agent shell. Shell cannot create or transform files; '
    'use an exposed file-saving tool (save_file when available) for a text '
    'document and do not retry equivalent commands.';

/// Characters that enable shell redirection, chaining or expansion. Any one
/// of them blocks the command.
const List<String> _blockedShellCharacters = [
  '>',
  '<',
  '|',
  ';',
  '&',
  '`',
  r'$',
  '\n',
  '\r',
];

/// [agentShellBlockedReason] when [arguments] carries a `command` that
/// contains a shell metacharacter enabling redirection, chaining or
/// expansion; null when the command is a single plain command the approval
/// prompt may consider.
///
/// Fail closed on a missing or non-string `command`: the harness `bash` tool
/// declares it as a required string, so anything else is an uninspectable
/// shape.
String? agentShellGuardReason(Map<String, dynamic> arguments) {
  final command = arguments['command'];
  if (command is! String) return agentShellBlockedReason;
  for (final character in _blockedShellCharacters) {
    if (command.contains(character)) return agentShellBlockedReason;
  }
  return null;
}
