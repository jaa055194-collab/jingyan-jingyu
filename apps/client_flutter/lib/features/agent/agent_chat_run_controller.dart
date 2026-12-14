import 'dart:async';

import 'agent_api_client.dart';
import 'agent_run_controller.dart';
import 'agent_run_models.dart';

/// One owner-private chat's attachment to the host's newest active Agent run.
///
/// Discovery is owner-scoped and conversation-scoped: the host never returns
/// another account's runs, and this controller ignores every run whose
/// conversation id is not the canonical owner↔own-AI chat that created it. A
/// run that was already waiting for approval before the chat opened is
/// attached and replayed by [AgentRunController].
final class AgentChatRunController extends AgentRunController {
  AgentChatRunController({
    required AgentRunHistoryApi api,
    required this.conversationId,
    required bool Function() sessionValid,
    this.refreshInterval = const Duration(seconds: 5),
  }) : _history = api,
       _owned = sessionValid,
       super(api: api);

  final AgentRunHistoryApi _history;
  final bool Function() _owned;
  final String conversationId;

  /// How often the owner's bounded history is re-read for a newer active run.
  final Duration refreshInterval;

  Timer? _poll;
  bool _refreshing = false;
  bool _started = false;

  /// Starts discovery now and then polls until [dispose]. Polling only lists
  /// metadata; the event stream is opened for the one attached run.
  void start() {
    if (_started) return;
    _started = true;
    unawaited(_refresh());
    _poll = Timer.periodic(refreshInterval, (_) => unawaited(_refresh()));
  }

  Future<void> _refresh() async {
    if (_refreshing || !_started || !_owned()) return;
    _refreshing = true;
    try {
      final runs = await _history.listRuns(limit: AgentRunSummary.maxLimit);
      if (!_started || !_owned()) return;
      AgentRunSummary? active;
      for (final run in runs) {
        if (run.conversationId != conversationId || run.isTerminal) continue;
        if (active == null || _priority(run) > _priority(active)) active = run;
      }
      // A failed detail read leaves `state` null, so retry that same run on the
      // next bounded tick instead of leaving the panel stuck on an error.
      if (active == null || (active.runId == runId && state != null)) return;
      await watch(active.runId, replay: true);
    } on Object {
      // Discovery is best effort. A failed list keeps the current run (if any)
      // and retries on the next tick; it never fabricates an approval.
    } finally {
      _refreshing = false;
    }
  }

  /// The host keeps one run active while newer sends may wait in its queue, so
  /// the run parked on approval outranks a newer queued row for this chat.
  int _priority(AgentRunSummary run) => switch (run.status) {
    AgentRunStatus.awaitingApproval => 3,
    AgentRunStatus.running => 2,
    AgentRunStatus.queued => 1,
    _ => 0,
  };

  @override
  void dispose() {
    _started = false;
    _poll?.cancel();
    _poll = null;
    super.dispose();
  }
}
