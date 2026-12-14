import 'package:material_ui/material_ui.dart';

import '../android_private_ai/offline_queue_panel.dart';

/// What the offline section needs from the private-chat controller.
abstract interface class OfflineQueueBinding {
  /// False when this platform has no encrypted vault: nothing is cached.
  bool get available;

  Future<int> pendingCount();
  Future<DateTime?> lastSyncAt();

  /// Replays the queue through the same host push the ordinary sync uses.
  Future<void> retry();

  /// Empties the local queue.
  Future<void> clear();
}

/// Collapsible 「离线待发」 block mounted on the Android private chat page.
///
/// It reads the real local queue when it opens, and its two actions call the
/// controller's replay and clear. No API response is cached: every number on
/// screen comes from the local queue.
class OfflineQueueSection extends StatefulWidget {
  const OfflineQueueSection({super.key, required this.binding});

  final OfflineQueueBinding binding;

  @override
  State<OfflineQueueSection> createState() => _OfflineQueueSectionState();
}

class _OfflineQueueSectionState extends State<OfflineQueueSection> {
  int _pending = 0;
  DateTime? _lastSync;
  bool _loaded = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final count = await widget.binding.pendingCount();
      final last = await widget.binding.lastSyncAt();
      if (!mounted) return;
      setState(() {
        _pending = count;
        _lastSync = last;
        _loaded = true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loaded = true);
    }
  }

  Future<void> _after(Future<void> Function() action, String done) async {
    try {
      await action();
      if (!mounted) return;
      setState(() => _notice = done);
    } catch (_) {
      if (!mounted) return;
      setState(() => _notice = '操作失败或结果未知；不会自动重试。');
    }
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    return ExpansionTile(
      key: const Key('offline-queue-section'),
      title: const Text('离线待发'),
      subtitle: Text(_loaded ? '待同步 $_pending 条' : '正在读取本地队列…'),
      onExpansionChanged: (expanded) {
        if (expanded) _reload();
      },
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: OfflineQueuePanel(
            available: widget.binding.available,
            pendingCount: _pending,
            lastSyncAt: _lastSync,
            onRetry: () => _after(widget.binding.retry, '已触发同步。'),
            onClear: () => _after(widget.binding.clear, '已清空待同步队列。'),
          ),
        ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(
              _notice!,
              key: const Key('offline-queue-section-notice'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
      ],
    );
  }
}
