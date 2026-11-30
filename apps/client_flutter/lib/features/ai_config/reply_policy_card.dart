import 'package:material_ui/material_ui.dart';

import '../../net/reply_policy_api.dart';
import '../../net/skipped_messages_api.dart';
import '../../ui/ui.dart';
import 'ai_config_problem_line.dart';
import 'skipped_messages_screen.dart';

/// 「回不回」设置卡：`always`（每句都回）/ `judge`（她自己判断），
/// 以及同一个人连续被略过后是否强制回复。
///
/// 只读写回不回策略；不发送消息、不改变私聊授权。写入带 expectedRevision
/// 防重复提交；结果未知时不自动重试，提示重新读取。
class ReplyPolicyCard extends StatefulWidget {
  const ReplyPolicyCard({
    super.key,
    required this.api,
    required this.profileId,
    this.aiLabel = '',
    this.canContactHost,
    this.skippedMessages,
    this.onOpenSkippedMessages,
  });

  final ReplyPolicyApi api;
  final String profileId;
  final String aiLabel;
  final bool Function()? canContactHost;
  final SkippedMessagesApi? skippedMessages;
  final VoidCallback? onOpenSkippedMessages;

  @override
  State<ReplyPolicyCard> createState() => _ReplyPolicyCardState();
}

class _ReplyPolicyCardState extends State<ReplyPolicyCard> {
  ReplyPolicyState? _state;
  bool _busy = false;
  bool _readFailed = false;
  ReplyPolicyProblem? _writeProblem;
  String? _notice;
  bool _draftAlways = false;
  bool _draftForce = true;
  bool _confirming = false;

  bool get _canRequest => widget.canContactHost?.call() ?? true;

  Future<void> _read() async {
    if (_busy || !_canRequest) return;
    setState(() {
      _busy = true;
      _state = null;
      _readFailed = false;
      _writeProblem = null;
      _notice = null;
      _confirming = false;
    });
    final result = await widget.api.read(widget.profileId);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (result is ReplyPolicyLoaded) {
        _remember(result.state);
      } else {
        _readFailed = true;
      }
    });
  }

  void _remember(ReplyPolicyState state) {
    _state = state;
    _draftAlways = state.policy == ReplyPolicy.always;
    _draftForce = state.forceAfterSkips;
    _writeProblem = null;
    _readFailed = false;
  }

  void _changeDraft({bool? always, bool? force}) {
    if (_busy) return;
    setState(() {
      if (always != null) _draftAlways = always;
      if (force != null) _draftForce = force;
      _confirming = false;
      _notice = null;
      _writeProblem = null;
    });
  }

  bool get _dirty {
    final state = _state;
    if (state == null) return false;
    final policy = _draftAlways ? ReplyPolicy.always : ReplyPolicy.judge;
    return policy != state.policy || _draftForce != state.forceAfterSkips;
  }

  Future<void> _write() async {
    final state = _state;
    if (state == null || _busy || !_confirming || !_dirty || !_canRequest) {
      return;
    }
    setState(() {
      _busy = true;
      _state = null;
      _confirming = false;
      _notice = null;
      _writeProblem = null;
    });
    final result = await widget.api.write(
      widget.profileId,
      current: state,
      policy: _draftAlways ? ReplyPolicy.always : ReplyPolicy.judge,
      forceAfterSkips: _draftForce,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (result is ReplyPolicyWritten) {
        _remember(result.state);
        _notice = '回不回设置已保存。';
      } else {
        _writeProblem = result is ReplyPolicyUnavailable
            ? result.problem
            : ReplyPolicyProblem.unknown;
      }
    });
  }

  void _openSkipped() {
    final callback = widget.onOpenSkippedMessages;
    if (callback != null) {
      callback();
      return;
    }
    final api = widget.skippedMessages;
    if (api == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SkippedMessagesScreen(
          api: api,
          profileId: widget.profileId,
          aiLabel: widget.aiLabel,
        ),
      ),
    );
  }

  static String _policyLabel(ReplyPolicy policy) => switch (policy) {
    ReplyPolicy.always => '每句都回',
    ReplyPolicy.judge => '她自己判断',
  };

  Widget _note(String text, String key, {bool error = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
    child: AiConfigNoticeLine(
      text,
      textKey: Key(key),
      problem: error,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final state = _state;
    final canRequest = _canRequest && !_busy;
    final policy = _draftAlways ? ReplyPolicy.always : ReplyPolicy.judge;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: JySlab(
        key: const Key('reply-policy-card'),
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('回不回', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            const Text(
              '默认「她自己判断」：不是每句都回；略过的消息会记录在「她略过的消息」里，可见、可清除。'
              '切到「每句都回」后不再跳过，但表情和重复消息也会回，可能显得话多。',
            ),
            if (_busy)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: JySpace.sm),
                child: JyBusyIndicator(label: '正在读取或提交回不回设置', linear: true),
              ),
            if (!_canRequest && !_busy)
              _note('连接宿主后才能读取或修改回不回。', 'reply-policy-offline'),
            if (_notice case final note?) _note(note, 'reply-policy-notice'),
            if (_writeProblem case final problem?)
              switch (problem) {
                ReplyPolicyProblem.unknown => _note(
                  '提交结果未知，可能已生效。请重新读取；不会自动重试。',
                  'reply-policy-unknown',
                  error: true,
                ),
                ReplyPolicyProblem.conflict => _note(
                  '策略已被其他操作修改。请重新读取并再次确认。',
                  'reply-policy-conflict',
                  error: true,
                ),
                _ => _note(
                  '宿主拒绝更改。请检查权限并重新读取。',
                  'reply-policy-refused',
                  error: true,
                ),
              },
            if (_readFailed)
              _note(
                '无法读取回不回策略。宿主可能不支持该设置，或当前无法访问。',
                'reply-policy-unavailable',
                error: true,
              ),
            if (state == null && !_busy && !_readFailed && _writeProblem == null)
              const Text('尚未读取宿主回不回设置。'),
            if (state == null && !_busy && !_readFailed && _writeProblem == null)
              TextButton.icon(
                key: const Key('reply-policy-read'),
                onPressed: canRequest ? _read : null,
                icon: const Icon(Icons.refresh),
                label: const Text('读取当前回不回设置'),
              ),
            if (state != null) ...[
              _note(
                '当前策略：${_policyLabel(state.policy)} · 版本 ${state.revision}',
                'reply-policy-state',
              ),
              _note(
                state.skippedSinceReply == 0
                    ? '自上次回复以来没有略过记录。'
                    : '自上次回复以来略过 ${state.skippedSinceReply} 条。',
                'reply-policy-skipped-count',
              ),
              SwitchListTile(
                key: const Key('reply-policy-always'),
                contentPadding: EdgeInsets.zero,
                title: const Text('每句都回'),
                subtitle: Text(
                  _draftAlways
                      ? '每句话都会回；不再产生略过记录。'
                      : '她自己判断要不要回；不回的消息会记录。',
                ),
                value: _draftAlways,
                onChanged: canRequest
                    ? (value) => _changeDraft(always: value)
                    : null,
              ),
              SwitchListTile(
                key: const Key('reply-policy-force'),
                contentPadding: EdgeInsets.zero,
                title: const Text('连续被略过后强制回复'),
                subtitle: const Text('同一个人连续 3 条被略过，下一条强制回复；可关闭。'),
                value: _draftForce,
                onChanged: canRequest
                    ? (value) => _changeDraft(force: value)
                    : null,
              ),
              if (widget.skippedMessages != null ||
                  widget.onOpenSkippedMessages != null)
                TextButton.icon(
                  key: const Key('reply-policy-skipped'),
                  onPressed: _openSkipped,
                  icon: const Icon(Icons.visibility_outlined),
                  label: const Text('查看她略过的消息'),
                ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton(
                    key: const Key('reply-policy-save'),
                    onPressed: canRequest && _dirty
                        ? () => setState(() => _confirming = true)
                        : null,
                    child: const Text('保存回不回设置'),
                  ),
                ],
              ),
              if (_confirming) ...[
                const SizedBox(height: 8),
                Text(
                  '确认改为「${_policyLabel(policy)}」？',
                  style: Theme.of(context).textTheme.titleSmall,
                  key: const Key('reply-policy-confirm-title'),
                ),
                const SizedBox(height: 4),
                Text(
                  '连续被略过后强制回复：${_draftForce ? '开' : '关'}。'
                  '只影响回复策略，不改变私聊授权，也不补发已略过的消息。',
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton(
                      key: const Key('reply-policy-cancel'),
                      onPressed: _busy
                          ? null
                          : () => setState(() => _confirming = false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      key: const Key('reply-policy-confirm'),
                      onPressed: _busy ? null : _write,
                      child: const Text('确认保存'),
                    ),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
