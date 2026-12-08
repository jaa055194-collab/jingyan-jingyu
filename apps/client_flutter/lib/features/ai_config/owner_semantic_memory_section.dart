import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../net/host_connection.dart' show HostReadCancellation;
import '../../net/owner_semantic_memory_api.dart';
import '../../ui/ui.dart';
import 'ai_config_problem_line.dart';

/// Default-off, per-AI Kurolace semantic rerank switch for the owner's own
/// auto-memory entries.
///
/// It only re-orders active T0/T1 memories the owner already authorized. It
/// never collects new content, never reads groups or third-party messages and
/// never downloads a model; a model error falls back to latest-first. The
/// section reads the current grant explicitly, toggles it with one CAS write,
/// and requires a fresh read after a conflict or an unverifiable receipt.
class OwnerSemanticMemorySection extends StatefulWidget {
  const OwnerSemanticMemorySection({
    super.key,
    required this.api,
    required this.profile,
    required this.aiLabel,
    required this.isCurrent,
    required this.canContactHost,
  });

  final OwnerSemanticMemoryApi api;
  final String profile;
  final String aiLabel;
  final bool Function() isCurrent;
  final bool Function() canContactHost;

  @override
  State<OwnerSemanticMemorySection> createState() =>
      _OwnerSemanticMemorySectionState();
}

class _OwnerSemanticMemorySectionState extends State<OwnerSemanticMemorySection>
    with AutomaticKeepAliveClientMixin<OwnerSemanticMemorySection> {
  OwnerSemanticMemorySettings? _settings;
  OwnerSemanticMemoryProblem? _readProblem;
  OwnerSemanticMemoryProblem? _writeProblem;
  OwnerSemanticMemoryProblem? _unknownProblem;
  bool _busy = false;
  bool _saved = false;
  HostReadCancellation? _read;

  @override
  bool get wantKeepAlive => true;

  bool get _current => mounted && widget.isCurrent();
  bool get _canRequest =>
      _current &&
      widget.canContactHost() &&
      ModalRoute.isCurrentOf(context) == true;
  bool get _busyNow => _busy || _read != null;

  @override
  void dispose() {
    _read?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    if (!_canRequest || _busyNow) return;
    final cancellation = HostReadCancellation();
    setState(() {
      _read = cancellation;
      _settings = null;
      _readProblem = null;
      _writeProblem = null;
      _unknownProblem = null;
      _saved = false;
    });
    final result = await widget.api.read(
      widget.profile,
      cancellation: cancellation,
    );
    if (!mounted || !identical(_read, cancellation)) return;
    setState(() {
      _read = null;
      if (!_current) return;
      if (result.state == null) {
        _readProblem = result.problem ?? OwnerSemanticMemoryProblem.unavailable;
        return;
      }
      _settings = result.state;
    });
  }

  Future<void> _toggle(bool enabled) async {
    final settings = _settings;
    if (!_canRequest || _busyNow || settings == null) return;
    if (enabled == settings.semanticEnabled) return;
    setState(() {
      _busy = true;
      _writeProblem = null;
      _unknownProblem = null;
      _saved = false;
    });
    final result = await widget.api.setEnabled(
      widget.profile,
      current: settings,
      semanticEnabled: enabled,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (!_current) return;
      if (result.state != null) {
        _settings = result.state;
        _saved = true;
      } else {
        _showProblem(result.problem);
      }
    });
  }

  void _showProblem(OwnerSemanticMemoryProblem? problem) {
    if (problem == null) return;
    if (problem == OwnerSemanticMemoryProblem.unknown ||
        problem == OwnerSemanticMemoryProblem.conflict) {
      // The host value may already have changed; never display a guessed state.
      _settings = null;
      _unknownProblem = problem;
    } else {
      _writeProblem = problem;
    }
    _saved = false;
  }

  Widget _noticeText(String text, Key key, {bool error = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
    child: AiConfigNoticeLine(text, textKey: key, problem: error),
  );

  String _problemText(OwnerSemanticMemoryProblem problem) => switch (problem) {
    OwnerSemanticMemoryProblem.conflict => '状态已发生变化。请重新读取；旧确认已作废。',
    OwnerSemanticMemoryProblem.unknown => '提交结果未知，可能已经生效。请重新读取；不会自动重试。',
    OwnerSemanticMemoryProblem.refused => '宿主拒绝读取或更改，请检查权限后重新读取。',
    OwnerSemanticMemoryProblem.unavailable => '无法读取或验证 Kurolace 语义检索状态。',
  };

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (!_current) return const SizedBox.shrink();
    final settings = _settings;
    final canRequest = _canRequest && !_busyNow;
    final canWrite = canRequest && settings != null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: JySlab(
        padding: EdgeInsets.zero,
        key: const Key('owner-semantic-memory-section'),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Kurolace 语义检索',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 4),
              const Text(
                '默认关闭。只重排已获授权的生效 T0/T1 记忆；不新增采集，'
                '不读取群聊或第三人内容，不下载模型；出错时回退为按时间倒序。',
              ),
              const SizedBox(height: 4),
              Text(
                '当前 AI：${widget.aiLabel}（${widget.profile}）',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              if (_busyNow)
                const JyBusyIndicator(
                  key: Key('auto-memory-semantic-loading'),
                  label: '正在读取 Kurolace 语义检索状态',
                  linear: true,
                ),
              if (!widget.canContactHost() && !_busyNow)
                _noticeText(
                  '连接宿主后才能读取或修改 Kurolace 语义检索。',
                  const Key('auto-memory-semantic-offline'),
                  error: true,
                ),
              if (_saved)
                _noticeText(
                  '宿主已确认保存。',
                  const Key('auto-memory-semantic-confirmed'),
                ),
              if (_readProblem != null)
                _noticeText(
                  _problemText(_readProblem!),
                  const Key('auto-memory-semantic-read-error'),
                  error: true,
                ),
              if (_writeProblem != null)
                _noticeText(
                  _problemText(_writeProblem!),
                  const Key('auto-memory-semantic-write-error'),
                  error: true,
                ),
              if (_unknownProblem != null)
                _noticeText(
                  _problemText(_unknownProblem!),
                  const Key('auto-memory-semantic-unknown'),
                  error: true,
                ),
              if (settings == null &&
                  !_busyNow &&
                  _readProblem == null &&
                  _unknownProblem == null)
                const Text('尚未读取宿主状态。'),
              if (settings == null ||
                  _unknownProblem != null ||
                  _writeProblem == OwnerSemanticMemoryProblem.conflict)
                OutlinedButton.icon(
                  key: const Key('auto-memory-semantic-read'),
                  onPressed: canRequest ? _load : null,
                  icon: const Icon(Icons.refresh),
                  label: const Text('读取当前设置'),
                ),
              if (settings != null) ...[
                SwitchListTile(
                  key: const Key('auto-memory-semantic'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('开启 Kurolace 语义检索'),
                  subtitle: Text(
                    settings.semanticEnabled
                        ? '已开启；只重排已授权记忆。'
                        : '未开启（默认）；只改变排序。',
                  ),
                  value: settings.semanticEnabled,
                  onChanged: canWrite ? _toggle : null,
                ),
                Text(
                  settings.defaults ? '当前为默认值（未显式设置）。' : '已显式设置。',
                  key: const Key('auto-memory-semantic-defaults'),
                ),
                if (settings.updatedAt != null)
                  Text(
                    '最近更新：${settings.updatedAt!.toIso8601String()}',
                    key: const Key('auto-memory-semantic-updated'),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
