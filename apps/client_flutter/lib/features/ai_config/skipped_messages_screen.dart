import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/reply_policy_api.dart';
import '../../net/skipped_messages_api.dart';
import '../../ui/ui.dart';
import 'ai_config_problem_line.dart';

/// 「她略过的消息」列表页：时间、理由、来源会话，可清除。
///
/// 只读列表；清除是不可逆的显式操作，二次确认且不自动重试。
class SkippedMessagesScreen extends StatefulWidget {
  const SkippedMessagesScreen({
    super.key,
    required this.api,
    required this.profileId,
    this.aiLabel = '',
  });

  final SkippedMessagesApi api;
  final String profileId;
  final String aiLabel;

  @override
  State<SkippedMessagesScreen> createState() => _SkippedMessagesScreenState();
}

class _SkippedMessagesScreenState extends State<SkippedMessagesScreen> {
  SkippedMessagePage? _page;
  bool _loading = true;
  bool _clearing = false;
  bool _confirmClear = false;
  SkippedMessagesProblem? _problem;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_clearing) return;
    setState(() {
      _loading = true;
      _problem = null;
      _notice = null;
    });
    final result = await widget.api.read(widget.profileId, limit: 100);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (result is SkippedMessagesLoaded) {
        _page = result.page;
      } else {
        _problem = result is SkippedMessagesUnavailable
            ? result.problem
            : SkippedMessagesProblem.unknown;
      }
    });
  }

  Future<void> _clear() async {
    if (_clearing || !_confirmClear) return;
    setState(() {
      _clearing = true;
      _confirmClear = false;
      _notice = null;
      _problem = null;
    });
    final result = await widget.api.clear(widget.profileId);
    if (!mounted) return;
    setState(() {
      _clearing = false;
      if (result is SkippedMessagesCleared) {
        _page = const SkippedMessagePage(items: [], total: 0);
        _notice = '已清除 ${result.cleared} 条略过记录。';
      } else {
        _problem = result is SkippedMessagesUnavailable
            ? result.problem
            : SkippedMessagesProblem.unknown;
      }
    });
  }

  static String _policyLabel(ReplyPolicy policy) => switch (policy) {
    ReplyPolicy.always => '每句都回',
    ReplyPolicy.judge => '她自己判断',
  };

  static String _time(DateTime at) {
    final local = at.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  Widget _body() {
    if (_loading) {
      return const Center(child: JyBusyIndicator(label: '正在读取她略过的消息'));
    }
    final problem = _problem;
    if (problem != null) {
      final message = switch (problem) {
        SkippedMessagesProblem.refused => '无权读取略过记录，或该 AI 不可见。',
        SkippedMessagesProblem.conflict => '宿主状态冲突；请重新读取。',
        SkippedMessagesProblem.unknown => '提交结果未知，可能已生效。请重新读取；不会自动重试。',
        SkippedMessagesProblem.unavailable => '无法读取略过记录；宿主可能不支持或当前不可访问。',
      };
      return ListView(
        padding: const EdgeInsets.all(JySpace.lg),
        children: [
          AiConfigProblemLine(message, textKey: const Key('skipped-messages-problem')),
          const SizedBox(height: JySpace.md),
          OutlinedButton.icon(
            key: const Key('skipped-messages-retry'),
            onPressed: _load,
            icon: const Icon(Icons.refresh),
            label: const Text('重新读取'),
          ),
        ],
      );
    }
    final page = _page;
    if (page == null || page.items.isEmpty) {
      return ListView(
        padding: const EdgeInsets.all(JySpace.lg),
        children: [
          if (_notice case final note?)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.md),
              child: AiConfigNoticeLine(
                note,
                textKey: const Key('skipped-messages-notice'),
                problem: false,
              ),
            ),
          SizedBox(
            height: 320,
            child: StatusPanel(
              key: const Key('skipped-messages-empty'),
              icon: Icons.inbox_outlined,
              title: '没有略过记录',
              detail: '她选择不回的消息会显示在这里；「每句都回」模式下不会产生略过记录。',
            ),
          ),
        ],
      );
    }
    return ListView(
      padding: const EdgeInsets.all(JySpace.lg),
      children: [
        Text(
          '共 ${page.total} 条，显示最近 ${page.items.length} 条。'
          '这里只记录回复决策元数据，不是聊天正文。',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (_notice case final note?)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: AiConfigNoticeLine(
              note,
              textKey: const Key('skipped-messages-notice'),
              problem: false,
            ),
          ),
        const SizedBox(height: JySpace.sm),
        for (final item in page.items)
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.sm),
            child: JySlab(
              key: Key('skipped-message-${item.id}'),
              tone: JyTone.raised,
              padding: const EdgeInsets.all(JySpace.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _time(item.at),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 2),
                  Text('来源：${item.senderAccountId}'),
                  Text('会话：${item.conversationId}'),
                  Text('理由：${item.reason.isEmpty ? '未记录理由' : item.reason}'),
                  Text('当时策略：${_policyLabel(item.policy)}'),
                ],
              ),
            ),
          ),
        const SizedBox(height: JySpace.md),
        OutlinedButton.icon(
          key: const Key('skipped-messages-clear'),
          onPressed: _clearing
              ? null
              : () => setState(() => _confirmClear = true),
          icon: const Icon(Icons.delete_outline),
          label: Text(_clearing ? '正在清除…' : '清除全部略过记录'),
        ),
        if (_confirmClear) ...[
          const SizedBox(height: JySpace.sm),
          Text(
            '确认清除全部略过记录？此操作不可撤销。',
            key: const Key('skipped-messages-clear-title'),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: JySpace.sm),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton(
                key: const Key('skipped-messages-clear-cancel'),
                onPressed: _clearing
                    ? null
                    : () => setState(() => _confirmClear = false),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('skipped-messages-clear-confirm'),
                onPressed: _clearing ? null : _clear,
                child: const Text('确认清除'),
              ),
            ],
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        widget.aiLabel.isEmpty ? '她略过的消息' : '她略过的消息 · ${widget.aiLabel}',
      ),
    ),
    body: _body(),
  );
}
