import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/voice_call_api.dart';
import '../../ui/ui.dart';

typedef VoiceCallLister = Future<List<VoiceCallView>> Function({
  String? status,
  required int limit,
  DateTime? before,
});

const _statusChoices = <(String?, String)>[
  (null, '全部'),
  ('ringing', '响铃中'),
  ('active', '通话中'),
  ('missed', '未接来电'),
  ('ended', '已结束'),
];

enum _Phase { unbound, loading, empty, denied, unknown, ready }

/// Honest, read-only owner-scoped voice call list.
///
/// Consumes `GET /voice/calls` metadata only (status/对端/时间戳; no audio, no
/// transcript). States are explicit: unbound, loading, empty, denied, unknown,
/// or a ready list with optional "load more" pagination. Nothing here answers,
/// ends or interrupts a call.
class VoiceCallListScreen extends StatefulWidget {
  const VoiceCallListScreen({super.key, this.listCalls, this.pageSize = 50});

  /// Host-backed lister ([VoiceCallApi.listCalls] in production).
  final VoiceCallLister? listCalls;

  /// Page size, 1..100 (host bound).
  final int pageSize;

  @override
  State<VoiceCallListScreen> createState() => _VoiceCallListScreenState();
}

class _VoiceCallListScreenState extends State<VoiceCallListScreen> {
  String? _status;
  final List<VoiceCallView> _items = <VoiceCallView>[];
  _Phase _phase = _Phase.loading;
  String? _notice;
  bool _busy = false;
  bool _hasMore = false;

  @override
  void initState() {
    super.initState();
    if (widget.listCalls == null) {
      _phase = _Phase.unbound;
    } else {
      _load();
    }
  }

  static String _state(String state) => switch (state) {
    'ringing' => '响铃中',
    'active' => '通话中',
    'missed' => '未接来电',
    'ended' => '已结束',
    _ => '未知状态',
  };

  /// v3 用真实时间戳的短格式；原始 UTC 值不省略时区。
  static String _time(DateTime? value) {
    if (value == null) return '无';
    final utc = value.toUtc();
    String two(int part) => part.toString().padLeft(2, '0');
    return '${utc.year}-${two(utc.month)}-${two(utc.day)} '
        '${two(utc.hour)}:${two(utc.minute)} UTC';
  }

  /// 已接通通话的真实时长；未接/进行中不显示（不推测）。
  static String _duration(VoiceCallView call) {
    final start = call.answeredAt;
    final end = call.endedAt;
    if (start == null || end == null) return '';
    final span = end.difference(start);
    if (span.isNegative) return '';
    final minutes = span.inMinutes;
    final seconds = span.inSeconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }

  /// A state colour for the status dot; the text next to it carries the state.
  static Color _stateTone(JyPalette palette, String state) => switch (state) {
    'ringing' => palette.ember,
    'active' => palette.signal,
    'missed' => palette.warning,
    _ => palette.text3,
  };

  Future<void> _load({bool more = false}) async {
    final lister = widget.listCalls;
    if (lister == null || _busy) return;
    setState(() {
      _busy = true;
      _notice = null;
      if (!more) {
        _phase = _Phase.loading;
        _items.clear();
        _hasMore = false;
      }
    });
    try {
      final page = await lister(
        status: _status,
        limit: widget.pageSize,
        before: more && _items.isNotEmpty ? _items.last.startedAt : null,
      );
      if (!mounted) return;
      setState(() {
        _items.addAll(page);
        _hasMore = page.length == widget.pageSize;
        _phase = _items.isEmpty ? _Phase.empty : _Phase.ready;
      });
    } on HostRequestException catch (error) {
      if (!mounted) return;
      setState(() {
        _phase = switch (error.failure.code) {
          FailureCode.unauthenticated || FailureCode.forbidden => _Phase.denied,
          _ => _Phase.unknown,
        };
        _notice = _phase == _Phase.denied
            ? '无权限查看通话列表；不对结果做推测，不会自动重试。'
            : '读取失败或结果未确认；不会自动重试。';
      });
    } on FormatException {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.unknown;
        _notice = '通话列表响应无效或参数无效；不会自动重试。';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.unknown;
        _notice = '读取失败或结果未确认；不会自动重试。';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// v3 页边距：窄屏 16、宽屏 24。
  static double _pagePadding(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= 720
      ? JySpace.pageWide
      : JySpace.pageNarrow;

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    final bound = widget.listCalls != null;
    return Scaffold(
      appBar: AppBar(title: const Text('语音通话列表')),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: EdgeInsets.fromLTRB(
                _pagePadding(context),
                JySpace.xl,
                _pagePadding(context),
                JySpace.x3,
              ),
              children: <Widget>[
                Text(
                  '只读列出当前账号发起的通话元数据（状态、对端与时间戳）。'
                  '不接听、不结束、不播放音频，也不显示转写正文；不代表可接听或已授权。',
                  key: const Key('voice-call-list-note'),
                  style: text.bodySmall?.copyWith(color: palette.text2),
                ),
                const SizedBox(height: JySpace.lg),
                if (!bound)
                  StatusPanel(
                    key: const Key('voice-call-list-unbound'),
                    tone: StatusTone.offline,
                    icon: Icons.link_off_rounded,
                    title: '当前入口未接线宿主连接',
                    detail: '通话列表不可用（需装配 VoiceCallApi）。',
                  )
                else ...<Widget>[
                  _buildTools(context),
                  const SizedBox(height: JySpace.lg),
                  _buildBody(context),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 过滤与刷新是真实的宿主读取工具，放在一个紧凑的开放工具区里。
  Widget _buildTools(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text('状态过滤', style: text.bodySmall?.copyWith(color: palette.text3)),
        const SizedBox(height: JySpace.xs),
        DropdownButtonHideUnderline(
          child: DropdownButton<String?>(
            key: const Key('voice-call-status-filter'),
            value: _status,
            isExpanded: true,
            items: <DropdownMenuItem<String?>>[
              for (final (value, label) in _statusChoices)
                DropdownMenuItem<String?>(value: value, child: Text(label)),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    setState(() => _status = value);
                    _load();
                  },
          ),
        ),
        const SizedBox(height: JySpace.sm),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: FilledButton(
            key: const Key('voice-call-list-refresh'),
            onPressed: _busy ? null : () => _load(),
            child: Text(_busy ? '读取中…' : '刷新'),
          ),
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final JyPalette palette = JyPalette.of(context);
    return switch (_phase) {
      _Phase.loading => const Padding(
        padding: EdgeInsets.symmetric(vertical: JySpace.xxl),
        child: Center(child: JyBusyIndicator(label: '正在读取通话列表')),
      ),
      _Phase.denied => StatusPanel(
        key: const Key('voice-call-list-denied'),
        tone: StatusTone.error,
        icon: Icons.lock_outline_rounded,
        title: '无权限查看通话列表',
        detail: '不对结果做推测，不会自动重试。',
      ),
      _Phase.unknown => StatusPanel(
        key: const Key('voice-call-list-unknown'),
        tone: StatusTone.error,
        icon: Icons.error_outline_rounded,
        title: '没能读取通话列表',
        detail: _notice ?? '读取失败或结果未确认；不会自动重试。',
      ),
      _Phase.empty => StatusPanel(
        key: const Key('voice-call-list-empty'),
        icon: Icons.call_outlined,
        title: '没有可显示的通话',
        detail: '该状态或当前账号下暂无通话记录；可刷新或换一个状态过滤。',
      ),
      _Phase.unbound => StatusPanel(
        key: const Key('voice-call-list-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '当前入口未接线宿主连接',
        detail: '通话列表不可用（需装配 VoiceCallApi）。',
      ),
      _Phase.ready => _buildRows(context, text, palette),
    };
  }

  /// Telegram 式开放列表：圆形头像 + 状态 + 真实对端/时间，发丝线分隔。
  Widget _buildRows(BuildContext context, TextTheme text, JyPalette palette) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (var index = 0; index < _items.length; index++) ...<Widget>[
          if (index > 0)
            Divider(height: 1, thickness: 1, color: palette.hairline),
          JyEntrance(
            index: index,
            child: _row(context, text, palette, _items[index]),
          ),
        ],
        if (_hasMore) ...<Widget>[
          const SizedBox(height: JySpace.sm),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              key: const Key('voice-call-list-load-more'),
              onPressed: _busy ? null : () => _load(more: true),
              child: const Text('加载更多'),
            ),
          ),
        ],
      ],
    );
  }

  Widget _row(
    BuildContext context,
    TextTheme text,
    JyPalette palette,
    VoiceCallView call,
  ) {
    final duration = _duration(call);
    return ListTile(
      key: Key('voice-call-item-${call.callId}'),
      minTileHeight: JySpace.rowMinHeight,
      contentPadding: EdgeInsets.zero,
      leading: const JyAvatar(label: 'AI', size: 44, kind: JyAvatarKind.ai),
      title: Row(
        children: <Widget>[
          ExcludeSemantics(
            child: SizedBox.square(
              dimension: JySpace.sm,
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: _stateTone(palette, call.state),
                  shape: const CircleBorder(),
                ),
              ),
            ),
          ),
          const SizedBox(width: JySpace.sm),
          Expanded(
            child: Text(
              '状态：${_state(call.state)}',
              style: text.titleMedium?.copyWith(color: palette.text1),
            ),
          ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '对端账号：${call.peerAccountId} · 开始：${_time(call.startedAt)}',
            style: text.bodySmall?.copyWith(color: palette.text2),
          ),
          Text(
            '通话标识：${call.callId} · AI 档案：${call.aiId}',
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
        ],
      ),
      trailing: duration.isEmpty
          ? null
          : Text(
              duration,
              style: text.bodySmall?.copyWith(
                color: palette.text3,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
    );
  }
}
