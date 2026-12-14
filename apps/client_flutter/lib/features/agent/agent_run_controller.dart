import 'dart:async';

import 'package:flutter/foundation.dart';

// Named public parameters intentionally back private fields.
// ignore_for_file: prefer_initializing_formals

import 'agent_api_client.dart';
import 'agent_run_models.dart';

enum AgentTimelineEntryKind { runStarted, modelText, tool, approval, terminal }

final class AgentTimelineEntry {
  const AgentTimelineEntry({
    required this.seq,
    required this.kind,
    required this.title,
    this.body = '',
    this.toolCallId,
    this.toolName,
    this.approvalId,
    this.running = false,
    this.failed = false,
  });

  final int seq;
  final AgentTimelineEntryKind kind;
  final String title;
  final String body;
  final String? toolCallId;
  final String? toolName;
  final String? approvalId;
  final bool running;
  final bool failed;

  AgentTimelineEntry copyWith({
    int? seq,
    String? title,
    String? body,
    bool? running,
    bool? failed,
  }) => AgentTimelineEntry(
    seq: seq ?? this.seq,
    kind: kind,
    title: title ?? this.title,
    body: body ?? this.body,
    toolCallId: toolCallId,
    toolName: toolName,
    approvalId: approvalId,
    running: running ?? this.running,
    failed: failed ?? this.failed,
  );
}

/// Session-local projection of one host-owned run.
///
/// Subscriptions are disposable and resumable. No client lifecycle callback
/// calls [AgentRunsApi.cancelRun]; only the explicit cancel/deny-and-stop
/// actions do. Every reconnect uses the last successfully applied [cursor].
/// Subclassable only so the owner-chat attachment can add run discovery on top
/// of the same projection; the timeline contract is unchanged.
class AgentRunController extends ChangeNotifier {
  AgentRunController({
    required AgentRunsApi api,
    DateTime Function()? clock,
    this.reconnectDelay = const Duration(seconds: 1),
  }) : _api = api,
       _clock = clock ?? DateTime.now;

  final AgentRunsApi _api;
  final DateTime Function() _clock;
  final Duration reconnectDelay;

  AgentRunState? _state;
  String? _runId;
  int _cursor = 0;
  StreamSubscription<AgentRunEvent>? _subscription;
  Timer? _reconnect;
  final List<AgentTimelineEntry> _entries = <AgentTimelineEntry>[];
  final Map<String, AgentApprovalRequest> _approvals =
      <String, AgentApprovalRequest>{};
  bool _connected = false;
  bool _disposed = false;
  String? _notice;

  AgentRunState? get state => _state;
  int get cursor => _cursor;
  bool get connected => _connected;
  String? get notice => _notice;
  DateTime now() => _clock();
  String? get runId => _runId;

  /// False until a host run is attached. The chat panel uses this to stay
  /// absent in every owner chat that has no active run.
  bool get hasRun => _runId != null;

  List<AgentTimelineEntry> get entries =>
      List<AgentTimelineEntry>.unmodifiable(_entries);
  List<AgentApprovalRequest> get approvals =>
      List<AgentApprovalRequest>.unmodifiable(_approvals.values);

  Future<void> watch(String runId, {bool replay = false}) async {
    if (_disposed) return;
    await _stopSubscription();
    _runId = runId;
    _cursor = 0;
    _entries.clear();
    _approvals.clear();
    _state = null;
    _notice = null;
    notifyListeners();
    try {
      final state = await _api.getRun(runId);
      if (_disposed || _runId != runId) return;
      _state = state;
      // The default keeps the existing snapshot cursor. Chat discovery opts in
      // to replay because an approval can predate opening the conversation.
      _cursor = replay ? 0 : state.lastSeq;
      notifyListeners();
      if (!state.isTerminal) _subscribe();
    } on Object {
      if (_disposed || _runId != runId) return;
      _notice = '无法读取 Agent 运行状态；请稍后重试。';
      notifyListeners();
    }
  }

  void _subscribe() {
    final runId = _runId;
    if (_disposed || runId == null || _state?.isTerminal == true) return;
    _reconnect?.cancel();
    _reconnect = null;
    _connected = true;
    _notice = null;
    _subscription = _api
        .events(runId, after: cursor)
        .listen(
          _apply,
          onError: (_) => _scheduleReconnect(),
          onDone: _scheduleReconnect,
        );
    notifyListeners();
  }

  void _scheduleReconnect() {
    if (_disposed || _runId == null || _state?.isTerminal == true) return;
    _connected = false;
    _notice = '事件流已断开；将从已接收的位置恢复，运行不会被取消。';
    notifyListeners();
    _reconnect ??= Timer(reconnectDelay, _subscribe);
  }

  void _apply(AgentRunEvent event) {
    if (_disposed || event.runId != _runId || event.seq <= _cursor) return;
    _cursor = event.seq;
    final previous = _state;
    _state = AgentRunState(
      runId: event.runId,
      status: previous?.status ?? AgentRunStatus.running,
      lastSeq: event.seq,
      queuePosition: previous?.queuePosition,
    );

    switch (event.type) {
      case AgentRunEventType.runQueued:
        // The host owns the durable queue: the position comes from the event,
        // the event carries no message content.
        _state = AgentRunState(
          runId: event.runId,
          status: AgentRunStatus.queued,
          lastSeq: event.seq,
          queuePosition: event.queuePosition,
        );
      case AgentRunEventType.runStarted:
        _state = AgentRunState(
          runId: event.runId,
          status: AgentRunStatus.running,
          lastSeq: event.seq,
        );
        _entries.add(
          AgentTimelineEntry(
            seq: event.seq,
            kind: AgentTimelineEntryKind.runStarted,
            title: '运行已开始',
          ),
        );
      case AgentRunEventType.textDelta:
        final text = event.text ?? '';
        if (text.isNotEmpty) {
          if (_entries.isNotEmpty &&
              _entries.last.kind == AgentTimelineEntryKind.modelText) {
            final last = _entries.last;
            _entries[_entries.length - 1] = last.copyWith(
              seq: event.seq,
              body: '${last.body}$text',
            );
          } else {
            _entries.add(
              AgentTimelineEntry(
                seq: event.seq,
                kind: AgentTimelineEntryKind.modelText,
                title: '模型回复',
                body: text,
              ),
            );
          }
        }
      case AgentRunEventType.toolRequested:
        _upsertTool(event, '工具已请求', running: false);
      case AgentRunEventType.toolRunning:
        _upsertTool(event, '工具运行中', running: true);
      case AgentRunEventType.toolResult:
        _upsertTool(
          event,
          event.ok == false ? '工具失败' : '工具已完成',
          body: event.resultSummary ?? '',
          failed: event.ok == false,
        );
      case AgentRunEventType.approvalRequested:
        _approvalRequested(event);
        _state = AgentRunState(
          runId: event.runId,
          status: AgentRunStatus.awaitingApproval,
          lastSeq: event.seq,
        );
      case AgentRunEventType.approvalResolved:
        _state = AgentRunState(
          runId: event.runId,
          status: AgentRunStatus.running,
          lastSeq: event.seq,
        );
        final id = event.approvalId;
        final existing = id == null ? null : _approvals[id];
        if (id != null && existing != null) {
          _approvals[id] = existing.copyWith(
            resolvedDecision: event.decision ?? AgentApprovalDecision.deny,
            deniedByTimeout:
                event.reason == 'timeout' || event.message == 'timeout',
          );
        }
        _entries.add(
          AgentTimelineEntry(
            seq: event.seq,
            kind: AgentTimelineEntryKind.approval,
            title: '审批已处理',
            approvalId: id,
          ),
        );
      case AgentRunEventType.runCompleted:
        _terminal(AgentRunStatus.completed, event, '运行已完成');
      case AgentRunEventType.runFailed:
        _terminal(
          AgentRunStatus.failed,
          event,
          '运行失败',
          body: event.message ?? '宿主未提供失败详情',
          failed: true,
        );
      case AgentRunEventType.runCancelled:
        _terminal(AgentRunStatus.cancelled, event, '运行已取消');
      case AgentRunEventType.unknown:
        // Unknown wire events advance only after strict envelope validation;
        // their payload is deliberately not rendered as a trusted UI command.
        break;
    }
    notifyListeners();
  }

  void _upsertTool(
    AgentRunEvent event,
    String title, {
    String? body,
    bool running = false,
    bool failed = false,
  }) {
    final callId = event.toolCallId;
    if (callId == null || event.toolName == null) return;
    final index = _entries.indexWhere(
      (entry) =>
          entry.kind == AgentTimelineEntryKind.tool &&
          entry.toolCallId == callId,
    );
    final next = AgentTimelineEntry(
      seq: event.seq,
      kind: AgentTimelineEntryKind.tool,
      title: title,
      body: body ?? event.argumentsSummary ?? '',
      toolCallId: callId,
      toolName: event.toolName,
      running: running,
      failed: failed,
    );
    if (index < 0) {
      _entries.add(next);
    } else {
      final old = _entries[index];
      _entries[index] = next.copyWith(
        body: body == null || body.isEmpty ? old.body : body,
      );
    }
  }

  void _approvalRequested(AgentRunEvent event) {
    final id = event.approvalId;
    final callId = event.toolCallId;
    final name = event.toolName;
    final tier = event.tier;
    final expiresAt = event.expiresAt;
    if (id == null ||
        callId == null ||
        name == null ||
        tier == null ||
        expiresAt == null) {
      _notice = '宿主返回了不完整的审批请求，未显示可操作授权。';
      return;
    }
    _approvals[id] = AgentApprovalRequest(
      approvalId: id,
      toolCallId: callId,
      toolName: name,
      tier: tier,
      argumentsSummary: event.argumentsSummary ?? '',
      reason: event.reason ?? '',
      expiresAt: expiresAt,
      preview: event.preview,
      previewTruncated: event.previewTruncated,
    );
    _entries.add(
      AgentTimelineEntry(
        seq: event.seq,
        kind: AgentTimelineEntryKind.approval,
        title: '审批请求',
        approvalId: id,
      ),
    );
  }

  void _terminal(
    AgentRunStatus status,
    AgentRunEvent event,
    String title, {
    String body = '',
    bool failed = false,
  }) {
    _state = AgentRunState(
      runId: event.runId,
      status: status,
      lastSeq: event.seq,
    );
    _connected = false;
    _entries.add(
      AgentTimelineEntry(
        seq: event.seq,
        kind: AgentTimelineEntryKind.terminal,
        title: title,
        body: body,
        failed: failed,
      ),
    );
  }

  Future<void> decide(String approvalId, AgentApprovalDecision decision) async {
    final runId = _runId;
    if (runId == null || _disposed) return;
    await _api.resolveApproval(runId, approvalId, decision);
  }

  Future<void> denyAndStop(String approvalId) async {
    final runId = _runId;
    if (runId == null || _disposed) return;
    await _api.resolveApproval(runId, approvalId, AgentApprovalDecision.deny);
    // A delayed deny must never cancel a newer run attached to this controller.
    if (!_disposed && _runId == runId) await _api.cancelRun(runId);
  }

  Future<void> cancel() async {
    final runId = _runId;
    if (runId != null && !_disposed) await _api.cancelRun(runId);
  }

  Future<void> steer(String text) async {
    final runId = _runId;
    if (runId != null && !_disposed) await _api.steer(runId, text);
  }

  Future<void> _stopSubscription() async {
    _reconnect?.cancel();
    _reconnect = null;
    final subscription = _subscription;
    _subscription = null;
    _connected = false;
    if (subscription != null) await subscription.cancel();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _reconnect?.cancel();
    _subscription?.cancel();
    _entries.clear();
    _approvals.clear();
    super.dispose();
  }
}
