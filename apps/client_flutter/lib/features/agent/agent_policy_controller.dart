import 'package:flutter/foundation.dart';

// Private named backing fields keep callers from attaching mutable stores.
// ignore_for_file: prefer_initializing_formals

import 'agent_api_client.dart';
import 'agent_policy.dart';

/// Owns one selected AI's server snapshot and editable draft.
final class AgentPolicyController extends ChangeNotifier {
  AgentPolicyController({required this.aiId, AgentPolicyApi? api}) : _api = api;

  final String aiId;
  final AgentPolicyApi? _api;
  AgentPolicySnapshot? _snapshot;
  AgentPolicy? _draft;
  bool _loading = false;
  bool _saving = false;
  bool _disposed = false;
  String? _error;

  AgentPolicySnapshot? get snapshot => _snapshot;
  AgentPolicy? get draft => _draft;
  bool get loaded => _snapshot != null && _draft != null;
  bool get busy => _loading || _saving;
  String? get error => _error;

  Future<void> load() async {
    final api = _api;
    if (api == null || _loading || _disposed) {
      if (api == null) _error = '未连接宿主，无法读取 Agent 策略。';
      notifyListeners();
      return;
    }
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final snapshot = await api.getPolicy(aiId);
      if (_disposed) return;
      _snapshot = snapshot;
      _draft = snapshot.policy;
    } on Object {
      if (_disposed) return;
      _snapshot = null;
      _draft = null;
      _error = 'Agent 策略读取失败；请检查连接后重试。';
    } finally {
      if (!_disposed) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  void updateDraft(AgentPolicy policy) {
    if (!loaded || busy || _disposed) return;
    _draft = policy;
    _error = null;
    notifyListeners();
  }

  Future<bool> save() async {
    final api = _api;
    final draft = _draft;
    if (api == null || draft == null || busy || _disposed) return false;
    _saving = true;
    _error = null;
    notifyListeners();
    try {
      final snapshot = await api.putPolicy(aiId, draft);
      if (_disposed) return false;
      _snapshot = snapshot;
      _draft = snapshot.policy;
      return true;
    } on Object {
      if (!_disposed) _error = 'Agent 策略保存失败；修改仍保留在本页，请重试。';
      return false;
    } finally {
      if (!_disposed) {
        _saving = false;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
