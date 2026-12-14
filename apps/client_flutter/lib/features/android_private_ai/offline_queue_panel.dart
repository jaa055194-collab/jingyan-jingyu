import 'package:material_ui/material_ui.dart';

/// Minimal, read-only view of the local encrypted pending queue.
///
/// Everything shown comes from the local queue; no API response is cached. When
/// this platform has no encrypted vault the queue is disabled and the panel
/// says so explicitly: pending sends are not cached, so the owner must stay
/// online.
class OfflineQueuePanel extends StatefulWidget {
  const OfflineQueuePanel({
    super.key,
    required this.available,
    required this.pendingCount,
    required this.lastSyncAt,
    required this.onRetry,
    required this.onClear,
  });

  final bool available;
  final int pendingCount;
  final DateTime? lastSyncAt;
  final Future<void> Function() onRetry;
  final Future<void> Function() onClear;

  @override
  State<OfflineQueuePanel> createState() => _OfflineQueuePanelState();
}

class _OfflineQueuePanelState extends State<OfflineQueuePanel> {
  bool _busy = false;
  String? _notice;

  String get _lastSyncText {
    final at = widget.lastSyncAt;
    if (at == null) return '最近同步：暂无';
    return '最近同步：${at.toLocal().toIso8601String().substring(0, 16)}';
  }

  Future<void> _run(Future<void> Function() action, String done) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      if (!mounted) return;
      setState(() => _notice = done);
    } catch (_) {
      if (!mounted) return;
      setState(() => _notice = '操作失败或结果未知；不会自动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        key: const Key('offline-queue-clear-dialog'),
        title: const Text('清空待同步队列？'),
        content: const Text('清空后这些待发消息将不再自动补发，且无法恢复。'),
        actions: [
          TextButton(
            key: const Key('offline-queue-clear-cancel'),
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('offline-queue-clear-confirm'),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted) return;
    await _run(widget.onClear, '已清空待同步队列。');
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    if (!widget.available) {
      return Card(
        key: const Key('offline-queue-unavailable'),
        margin: const EdgeInsets.symmetric(vertical: 8),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Text(
            '本机加密存储不可用：离线待发不会缓存，请保持联网。',
            key: const Key('offline-queue-unavailable-text'),
            style: text.bodyMedium,
          ),
        ),
      );
    }
    return Card(
      key: const Key('offline-queue-panel'),
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '待同步：${widget.pendingCount} 条',
              key: const Key('offline-queue-count'),
              style: text.titleMedium,
            ),
            const SizedBox(height: 4),
            Text(_lastSyncText, key: const Key('offline-queue-last-sync')),
            const SizedBox(height: 8),
            Row(
              children: [
                OutlinedButton(
                  key: const Key('offline-queue-retry'),
                  onPressed: _busy ? null : () => _run(widget.onRetry, '已触发同步。'),
                  child: const Text('手动重试'),
                ),
                const SizedBox(width: 12),
                TextButton(
                  key: const Key('offline-queue-clear'),
                  onPressed: _busy ? null : _clear,
                  child: const Text('清空队列'),
                ),
              ],
            ),
            if (_notice != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _notice!,
                  key: const Key('offline-queue-notice'),
                  style: text.bodySmall,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
