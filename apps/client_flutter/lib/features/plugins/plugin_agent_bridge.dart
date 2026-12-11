// Named parameters intentionally stay public while backing fields are private.
// ignore_for_file: prefer_initializing_formals
import 'package:jingyu_plugin_runtime/plugin_activation.dart';

import '../../net/android_private_model_api.dart';

typedef AgentToolConfirmation = Future<bool> Function(String toolName);

/// Sanitized failure seen by the model loop; plugin/transport text is discarded.
final class AgentToolAccessException implements Exception {
  const AgentToolAccessException();

  @override
  String toString() => 'AgentToolAccessException';
}

/// Minimal audit metadata: no arguments, result, prompt or credential.
final class AgentToolAuditEvent {
  const AgentToolAuditEvent({
    required this.toolName,
    required this.ok,
    this.issueCode,
  });

  final String toolName;
  final bool ok;
  final String? issueCode;

  @override
  String toString() =>
      'AgentToolAuditEvent(tool: $toolName, ok: $ok, issue: ${issueCode ?? '-'})';
}

/// Fail-closed bridge between the model loop and the activated plugin toolbox.
/// Every call rechecks the live switch and current active-tool snapshot.
final class PluginAgentToolBridge {
  PluginAgentToolBridge({
    required bool Function() enabled,
    required List<PluginAgentTool> Function() tools,
    required AgentToolConfirmation confirm,
    required Future<PluginAgentToolCallResult> Function(
      String name,
      Map<String, Object?> arguments,
    )
    callTool,
  }) : _enabled = enabled,
       _tools = tools,
       _confirm = confirm,
       _callTool = callTool;

  final bool Function() _enabled;
  final List<PluginAgentTool> Function() _tools;
  final AgentToolConfirmation _confirm;
  final Future<PluginAgentToolCallResult> Function(
    String name,
    Map<String, Object?> arguments,
  )
  _callTool;
  final List<AgentToolAuditEvent> _audit = <AgentToolAuditEvent>[];

  List<AgentToolAuditEvent> get audit =>
      List<AgentToolAuditEvent>.unmodifiable(_audit);

  bool get enabled => _enabled();

  /// Only enabled + currently activated trusted tools enter a model request.
  List<AgentToolSpec> get tools {
    if (!_enabled()) return const <AgentToolSpec>[];
    return List<AgentToolSpec>.unmodifiable(
      _tools().map(
        (tool) => AgentToolSpec(
          name: tool.name,
          description: tool.description,
          inputSchema: tool.inputSchema,
        ),
      ),
    );
  }

  Future<Object?> call(String name, Map<String, Object?> arguments) async {
    if (!_enabled()) return _deny(name, 'agentDisabled');
    final active = _tools().any((tool) => tool.name == name);
    if (!active) return _deny(name, 'toolNotActive');
    final bool approved;
    try {
      // The UI receives only the tool name, never model-supplied arguments.
      approved = await _confirm(name);
    } on Object {
      return _deny(name, 'confirmationFailed');
    }
    if (!approved) return _deny(name, 'notApproved');
    // Confirmation may await a user indefinitely; authorization and activation
    // are therefore checked again after the dialog resolves.
    if (!_enabled()) return _deny(name, 'agentDisabled');
    if (!_tools().any((tool) => tool.name == name)) {
      return _deny(name, 'toolNotActive');
    }
    final PluginAgentToolCallResult result;
    try {
      result = await _callTool(name, arguments);
    } on Object {
      return _deny(name, 'invocationFailed');
    }
    final issue = result.issue;
    if (issue != null) return _deny(name, issue.code.name);
    _record(AgentToolAuditEvent(toolName: name, ok: true));
    return result.value;
  }

  Future<Object?> _deny(String name, String issueCode) {
    _record(
      AgentToolAuditEvent(toolName: name, ok: false, issueCode: issueCode),
    );
    throw const AgentToolAccessException();
  }

  void _record(AgentToolAuditEvent event) {
    _audit.add(event);
    if (_audit.length > 32) _audit.removeAt(0);
  }
}
