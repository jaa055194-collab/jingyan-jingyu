import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/owner_model_proactive_api.dart';
import '../../net/proactive_plan_projection.dart';
import '../../net/time_zone_fields.dart';
import '../../net/time_zones_api.dart';
import '../../ui/ui.dart';
import 'ai_config_problem_line.dart';
import 'proactive_plan_status.dart';
import 'proactive_time_zone_field.dart';

typedef _Schedule = ({
  int local,
  int? offset,
  int start,
  int end,
  int interval,
  String? zone,
});
typedef _Review = ({OwnerModelProactiveSettings state, _Schedule schedule});

/// A profile-scoped permission editor for model-driven proactive contact.
/// The host alone can invoke the model and send a message; this widget never
/// initiates a message or changes direct-chat consent.
class OwnerModelProactiveCard extends StatefulWidget {
  const OwnerModelProactiveCard({
    super.key,
    required this.api,
    required this.profileId,
    required this.aiLabel,
    required this.isCurrent,
    required this.canContactHost,
    this.onOpenModelAccess,
  });

  final OwnerModelProactiveApi api;
  final String profileId;
  final String aiLabel;
  final bool Function() isCurrent;
  final bool Function() canContactHost;

  /// P1 dead-end repair: optional action to open model/budget configuration when
  /// the budget gate blocks authorization. Null keeps the honest text-only note.
  final VoidCallback? onOpenModelAccess;

  @override
  State<OwnerModelProactiveCard> createState() =>
      _OwnerModelProactiveCardState();
}

class _OwnerModelProactiveCardState extends State<OwnerModelProactiveCard>
    with AutomaticKeepAliveClientMixin<OwnerModelProactiveCard> {
  final _local = TextEditingController();
  final _offset = TextEditingController();
  final _zone = TextEditingController();
  final _start = TextEditingController();
  final _end = TextEditingController();
  final _interval = TextEditingController();
  OwnerModelProactiveSettings? _state;
  _Review? _review;
  ProactiveHistoryPage? _history;
  bool _historyLoading = false;
  int? _revertTarget;
  bool _globalReview = false;
  _Schedule? _saveDraft;
  bool _busy = false;
  ProactiveProblem? _readProblem;
  ProactiveProblem? _writeProblem;
  String? _notice;

  @override
  bool get wantKeepAlive => true;

  bool get _current => mounted && widget.isCurrent();
  bool get _canRequest =>
      _current &&
      widget.canContactHost() &&
      ModalRoute.isCurrentOf(context) == true;

  @override
  void dispose() {
    for (final field in [_local, _offset, _zone, _start, _end, _interval]) {
      field.dispose();
    }
    super.dispose();
  }

  static int? _minute(String raw) {
    final match = RegExp(r'^(\d{2}):(\d{2})$').firstMatch(raw);
    if (match == null) return null;
    final hour = int.parse(match[1]!);
    final minute = int.parse(match[2]!);
    return hour < 24 && minute < 60 ? hour * 60 + minute : null;
  }

  static int? _fixedOffset(String raw) {
    final match = RegExp(r'^([+-])(\d{2}):(\d{2})$').firstMatch(raw);
    if (match == null) return null;
    final hours = int.parse(match[2]!);
    final minutes = int.parse(match[3]!);
    final total = hours * 60 + minutes;
    if (minutes >= 60 || total > 840) return null;
    return match[1] == '-' ? -total : total;
  }

  static int? _intervalMinutes(String raw) {
    final value = int.tryParse(raw);
    return value != null && value >= 60 && value <= 10080 ? value : null;
  }

  static String _time(int minute) =>
      '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';
  static String _signed(int minute) =>
      '${minute < 0 ? '-' : '+'}${_time(minute.abs())}';

  static _Schedule _saved(OwnerModelProactiveSettings state) => (
    local: state.localMinute,
    offset: state.offsetMinutes,
    start: state.quietStartMinute,
    end: state.quietEndMinute,
    interval: state.intervalMinutes,
    zone: state.plan.timeZoneId,
  );

  /// 本次草稿相对已存设置的时区更新：不变 / 写入 IANA / 清除并回退显式偏移。
  static ProactiveTimeZoneUpdate _zoneUpdate(
    OwnerModelProactiveSettings state,
    _Schedule target,
  ) {
    final saved = state.plan.timeZoneId;
    if (target.zone == saved) return const ProactiveTimeZoneUnchanged();
    if (target.zone == null) return const ProactiveTimeZoneCleared();
    return ProactiveTimeZoneSet(target.zone!);
  }

  static String _zoneLabel(_Schedule schedule) => switch (schedule) {
    _ when schedule.zone != null => '${schedule.zone}（IANA）',
    _ when schedule.offset != null => 'UTC${_signed(schedule.offset!)}',
    _ => '未设置时区',
  };

  _Schedule? get _draft {
    final local = _minute(_local.text);
    final offsetText = _offset.text.trim();
    final offset = offsetText.isEmpty ? null : _fixedOffset(offsetText);
    final zoneText = _zone.text.trim();
    final zone = zoneText.isEmpty ? null : zoneText;
    final start = _minute(_start.text);
    final end = _minute(_end.text);
    final interval = _intervalMinutes(_interval.text);
    if (local == null ||
        (offsetText.isNotEmpty && offset == null) ||
        (zone != null && !isValidIanaTimeZoneId(zone)) ||
        // 显式偏移与 IANA 时区至少要有一个，否则宿主无法判定计划。
        (offset == null && zone == null) ||
        start == null ||
        end == null ||
        interval == null ||
        start == end) {
      return null;
    }
    return (
      local: local,
      offset: offset,
      start: start,
      end: end,
      interval: interval,
      zone: zone,
    );
  }

  void _remember(OwnerModelProactiveSettings state) {
    _state = state;
    _local.text = _time(state.localMinute);
    _offset.text = state.offsetMinutes == null
        ? ''
        : _signed(state.offsetMinutes!);
    _zone.text = state.plan.timeZoneId ?? '';
    _start.text = _time(state.quietStartMinute);
    _end.text = _time(state.quietEndMinute);
    _interval.text = '${state.intervalMinutes}';
    _history = null;
    _revertTarget = null;
    _saveDraft = null;
    _writeProblem = null;
    _readProblem = null;
  }

  void _anchor() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current && ModalRoute.isCurrentOf(context) == true) {
        Scrollable.ensureVisible(context, alignment: 0.03);
      }
    });
  }

  Future<void> _load({
    OwnerModelProactiveSettings? expected,
    _Schedule? schedule,
  }) async {
    if (!_canRequest || _busy || _review != null) return;
    final reviewing = schedule != null;
    if (reviewing &&
        (!identical(expected, _state) ||
            expected == null ||
            !expected.prerequisitesReady ||
            !expected.budgetReady ||
            _draft != schedule)) {
      return;
    }
    setState(() {
      _busy = true;
      _state = null;
      _readProblem = null;
      _notice = null;
      _globalReview = false;
      _saveDraft = null;
    });
    final result = await widget.api.readSettings(widget.profileId);
    if (!_current) return;
    setState(() {
      _busy = false;
      if (!_canRequest || result is! ProactiveSettingsLoaded) {
        _readProblem = result is ProactiveUnavailable
            ? result.problem
            : ProactiveProblem.unavailable;
        return;
      }
      final fresh = result.state;
      if (reviewing) {
        final original = expected!;
        if (fresh.revision != original.revision ||
            fresh.enabled != original.enabled ||
            fresh.chatRevision != original.chatRevision ||
            fresh.globalRevision != original.globalRevision ||
            fresh.socialLevel != original.socialLevel ||
            _saved(fresh) != _saved(original) ||
            !fresh.prerequisitesReady ||
            !fresh.budgetReady) {
          _writeProblem = ProactiveProblem.conflict;
          return;
        }
        _state = fresh;
        _review = (state: fresh, schedule: schedule);
      } else {
        _remember(fresh);
      }
    });
    _anchor();
  }

  Future<void> _write(
    OwnerModelProactiveSettings expected, {
    _Review? approval,
    _Schedule? schedule,
  }) async {
    if (!_canRequest || _busy || !identical(expected, _state)) return;
    final enabled = approval != null;
    if (enabled) {
      if (!identical(approval, _review) ||
          !identical(approval.state, expected) ||
          !expected.prerequisitesReady ||
          !expected.budgetReady) {
        return;
      }
    } else if (schedule != null) {
      // Draft save while unauthorized: the host only checks the revision CAS,
      // so the enable gates (budget, level, pair) must not block it.
      if (expected.enabled || _review != null || _saveDraft != schedule) {
        return;
      }
    } else if (!expected.enabled || _review != null) {
      return;
    }
    final target = approval?.schedule ?? schedule ?? _saved(expected);
    final zoneUpdate = _zoneUpdate(expected, target);
    setState(() {
      _busy = true;
      _state = null;
      _review = null;
      _notice = null;
      _globalReview = false;
      _saveDraft = null;
    });
    var result = await widget.api.writeSettings(
      widget.profileId,
      current: expected,
      enabled: enabled,
      localMinute: target.local,
      offsetMinutes: target.offset,
      quietStartMinute: target.start,
      quietEndMinute: target.end,
      intervalMinutes: target.interval,
      timeZone: zoneUpdate,
    );
    if (!_current) return;
    // 旧宿主不支持带 timeZoneId 的 PUT（400）：回退到只提交 offsetMinutes，
    // 并如实说明时区选择未生效；新宿主的 400 是真实拒绝，不回退。
    if (result is ProactiveUnavailable &&
        result.problem == ProactiveProblem.refused &&
        zoneUpdate is! ProactiveTimeZoneUnchanged &&
        !proactivePlanProjected(expected.plan)) {
      final fallback = await widget.api.writeSettings(
        widget.profileId,
        current: expected,
        enabled: enabled,
        localMinute: target.local,
        offsetMinutes: target.offset,
        quietStartMinute: target.start,
        quietEndMinute: target.end,
        intervalMinutes: target.interval,
      );
      if (!_current) return;
      if (fallback is ProactiveSettingsWritten) {
        setState(() {
          _busy = false;
          _remember(fallback.state);
          _notice = '当前宿主不支持 IANA 时区，已保留固定偏移；时区选择未生效。';
        });
        _anchor();
        return;
      }
    }
    setState(() {
      _busy = false;
      if (result is ProactiveSettingsWritten) {
        _remember(result.state);
        _notice = enabled
            ? '授权已保存；不保证发送。'
            : schedule != null
            ? '设置已保存；授权状态不变。'
            : '已关闭此 AI 的授权；原时间与频率设置已保留。';
      } else {
        _writeProblem = result is ProactiveUnavailable
            ? result.problem
            : ProactiveProblem.unknown;
      }
    });
    _anchor();
  }

  Future<void> _saveGlobal(OwnerModelProactiveSettings expected) async {
    if (!_canRequest ||
        _busy ||
        !_globalReview ||
        !identical(_state, expected)) {
      return;
    }
    setState(() {
      _busy = true;
      _state = null;
      _review = null;
      _globalReview = false;
      _notice = null;
      _saveDraft = null;
    });
    final result = await widget.api.writeGlobalStop(
      current: GlobalProactiveStop(
        revision: expected.globalRevision,
        blocked: expected.globalBlocked,
      ),
      blocked: !expected.globalBlocked,
    );
    if (!_current) return;
    setState(() {
      _busy = false;
      if (result is! GlobalProactiveStopWritten) {
        _writeProblem = result is ProactiveUnavailable
            ? result.problem
            : ProactiveProblem.unknown;
        return;
      }
    });
    // Global stop also revokes the per-AI grant; re-read the fresh state.
    await _load();
  }

  Future<void> _loadHistory() async {
    final state = _state;
    if (!_canRequest ||
        _busy ||
        _historyLoading ||
        _review != null ||
        state == null ||
        !identical(_state, state)) {
      return;
    }
    setState(() {
      _historyLoading = true;
      _writeProblem = null;
      _notice = null;
      _revertTarget = null;
    });
    final result = await widget.api.readHistory(widget.profileId);
    if (!_current) return;
    setState(() {
      _historyLoading = false;
      if (result is ProactiveHistoryLoaded) {
        _history = result.page;
      } else {
        _writeProblem = result is ProactiveUnavailable
            ? result.problem
            : ProactiveProblem.unknown;
      }
    });
  }

  Future<void> _revert(ProactiveHistoryEntry entry) async {
    final state = _state;
    if (!_canRequest ||
        _busy ||
        state == null ||
        !identical(_state, state) ||
        _revertTarget != entry.revision) {
      return;
    }
    setState(() {
      _busy = true;
      _state = null;
      _history = null;
      _revertTarget = null;
      _notice = null;
      _writeProblem = null;
    });
    final result = await widget.api.revert(
      widget.profileId,
      current: state,
      targetRevision: entry.revision,
    );
    if (!_current) return;
    setState(() {
      _busy = false;
      if (result is ProactiveSettingsReverted) {
        _remember(result.state);
        _notice = '已改回版本 ${entry.revision}；这次回滚已写入历史。';
      } else {
        _writeProblem = result is ProactiveUnavailable
            ? result.problem
            : ProactiveProblem.unknown;
      }
    });
    _anchor();
  }

  static String _actorLabel(ProactiveActor actor) => switch (actor) {
    ProactiveActor.owner => '主人',
    ProactiveActor.self => '她自己',
  };

  static String _historySummary(Map<String, Object?> snapshot) {
    String? time(Object? value) =>
        value is int && value >= 0 && value < 1440 ? _time(value) : null;
    final enabled = snapshot['enabled'];
    final local = time(snapshot['localMinute']);
    final start = time(snapshot['quietStartMinute']);
    final end = time(snapshot['quietEndMinute']);
    final interval = snapshot['intervalMinutes'];
    final parts = <String>[
      if (enabled is bool) '启用：${enabled ? '是' : '否'}',
      if (local != null) '每日 $local',
      if (start != null && end != null) '静默 $start–$end',
      if (interval is int) '间隔 $interval 分钟',
    ];
    return parts.isEmpty ? '（无摘要）' : parts.join(' · ');
  }

  String? _gate(OwnerModelProactiveSettings state) {
    if (state.globalBlocked) return '账户级停止已开启；解除后也不会自动恢复授权。';
    if (state.chatRevision == null) return '缺少有效的本人 AI 私聊许可。';
    if (!state.prerequisitesReady) return '仅社交等级 L3 或 L4 可授权。';
    if (!state.budgetReady) {
      return state.enabled ? '预算暂不可用；已保存授权不变，条件不满足的时段会跳过。' : '预算暂不可用；目前不能授权。';
    }
    return null;
  }

  static String _budgetStatus(OwnerModelProactiveSettings state) {
    if (state.budgetReady) return 'B3 预算：可用';
    return switch (state.budgetBlockReason) {
      'b3NotConfigured' => 'B3 预算：未配置',
      'b3Exhausted' => 'B3 预算：已耗尽',
      'b3UsageUnknown' => 'B3 预算：用量未知，待对账',
      'budgetInvalid' => 'B3 预算：配置无效',
      _ => 'B3 预算：不可用（宿主未提供原因）',
    };
  }

  static String _scheduleStatus(OwnerModelProactiveSettings state) =>
      state.offsetMinutes == null
      ? 'UTC 偏移/计划：未设置固定 UTC 偏移'
      : 'UTC 偏移/计划：已设置 UTC${_signed(state.offsetMinutes!)} · 每日 ${_time(state.localMinute)}';

  Widget _field(
    String key,
    TextEditingController controller,
    String label,
    String hint, {
    required bool editable,
    String? error,
    bool offset = false,
    bool numeric = false,
  }) => TextField(
    key: Key('owner-model-proactive-$key'),
    controller: controller,
    enabled: editable,
    keyboardType: numeric ? TextInputType.number : TextInputType.text,
    autocorrect: false,
    enableSuggestions: false,
    inputFormatters: [
      LengthLimitingTextInputFormatter(
        offset
            ? 6
            : numeric
            ? 5
            : 5,
      ),
      if (numeric) FilteringTextInputFormatter.digitsOnly,
    ],
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      errorText: error,
    ),
    onChanged: (_) => setState(() => _notice = null),
  );

  Widget _note(String text, String key, {bool error = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: JySpace.xs),
    child: AiConfigNoticeLine(
      text,
      textKey: Key('owner-model-proactive-$key'),
      problem: error,
    ),
  );

  /// Read failures are split by the API's Problem enum: the proactive-contact
  /// settings route is mounted by default, so a 4xx or parse failure is never
  /// "host may not support this setting".
  static String _readProblemText(ProactiveProblem problem) => switch (problem) {
    ProactiveProblem.refused =>
      '宿主拒绝了读取：该 AI 档案不存在、不可见或当前账号无权限。请先在「我的 AI」确认该 AI 已创建/登记后重试。',
    ProactiveProblem.malformed => '宿主响应无法解析，请确认宿主已升级到与客户端匹配的版本后重试。',
    _ => '暂时无法读取，请检查宿主连接后重试。',
  };

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (!_current) return const SizedBox.shrink();
    final state = _state;
    final approval = _review;
    final draft = _draft;
    final canRequest = _canRequest && !_busy;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: JySlab(
        padding: EdgeInsets.zero,
        key: const Key('owner-model-proactive-card'),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('本人模型主动联系', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 4),
              const Text(
                '默认关闭。开启后该 AI 会在 B3 预算内，于本人私聊中主动发出简短问候；使用模型但不会读取记忆或聊天历史，不保证发送；到期后 15 分钟内可补发，超过补发窗不追发。',
              ),
              if (_busy)
                const JyBusyIndicator(label: '正在读取或提交模型主动联系', linear: true),
              if (!widget.canContactHost() && !_busy)
                _note('连接宿主后才能读取或修改。', 'offline'),
              if (_notice case final note?) _note(note, 'saved'),
              if (_writeProblem case final problem?)
                switch (problem) {
                  ProactiveProblem.unknown => _note(
                    '提交结果未知，可能已生效。请重新读取；不会自动重试。',
                    'unknown',
                    error: true,
                  ),
                  ProactiveProblem.conflict => _note(
                    '宿主状态或私聊条件已变化。请重新读取并再次确认。',
                    'conflict',
                    error: true,
                  ),
                  _ => _note('宿主拒绝更改。请检查权限并重新读取。', 'refused', error: true),
                },
              if (_readProblem case final problem?)
                _note(_readProblemText(problem), 'unavailable', error: true),
              if (state == null &&
                  !_busy &&
                  _readProblem == null &&
                  _writeProblem == null)
                const Text('尚未读取宿主授权状态。'),
              if (approval == null && state == null)
                TextButton.icon(
                  key: const Key('owner-model-proactive-read'),
                  onPressed: canRequest ? _load : null,
                  icon: const Icon(Icons.refresh),
                  label: const Text('读取当前主动联系设置'),
                ),
              if (state != null && approval == null) ...[
                _note(state.enabled ? '已授权模型主动联系' : '未授权模型主动联系', 'state'),
                if (_gate(state) case final gate?) _note(gate, 'gate'),
                if (!state.budgetReady && widget.onOpenModelAccess != null)
                  TextButton(
                    key: const Key('owner-model-proactive-open-model-access'),
                    onPressed: widget.onOpenModelAccess,
                    child: const Text('去配置预算/模型'),
                  ),
                _note(
                  '上次发送：${state.lastSentAt == null ? '尚未发送' : state.lastSentAt!.toLocal().toIso8601String()}',
                  'last-sent',
                ),
                _note(
                  '账户停止：${state.globalBlocked ? '已开启' : '未开启'}',
                  'gate-global',
                ),
                _note(
                  '社交等级：${state.socialLevel ?? '未设置'}${const {'L3', 'L4'}.contains(state.socialLevel) ? '' : '（需 L3/L4）'}',
                  'gate-social-level',
                ),
                _note(
                  '私聊许可：${state.chatRevision == null ? '缺失' : '已授权'}',
                  'gate-direct-consent',
                ),
                _note(_budgetStatus(state), 'budget-level'),
                ProactivePlanStatus(
                  keyPrefix: 'owner-model-proactive',
                  plan: state.plan,
                  enabled: state.enabled,
                  globalBlocked: state.globalBlocked,
                  legacyOffsetMinutes: state.offsetMinutes,
                ),
                _note(_scheduleStatus(state), 'gate-schedule'),
                _note(
                  '静默窗：${_time(state.quietStartMinute)}–${_time(state.quietEndMinute)}${state.quietStartMinute > state.quietEndMinute ? '（跨午夜）' : ''}',
                  'quiet-status',
                ),
                _note(
                  state.actor == null
                      ? '最近变更：旧宿主未记录来源、时间和理由。'
                      : '最近变更：${_actorLabel(state.actor!)} · ${state.changedAt!.toLocal().toIso8601String()}'
                            '${state.reason == null || state.reason!.isEmpty ? '' : ' · 理由：${state.reason}'}',
                  'proactive-source',
                ),
                const SizedBox(height: 8),
                _field(
                  'local',
                  _local,
                  '每日本地时间',
                  'HH:MM',
                  editable: canRequest,
                  error: _minute(_local.text) == null
                      ? '请输入 24 小时制时间，例如 09:00'
                      : null,
                ),
                const SizedBox(height: 8),
                ProactiveTimeZoneField(
                  keyPrefix: 'owner-model-proactive',
                  controller: _zone,
                  editable: canRequest,
                  savedZoneId: state.plan.timeZoneId,
                  zonesApi: TimeZonesApi(widget.api.connection),
                  onChanged: () => setState(() => _notice = null),
                ),
                if (state.plan.timeZoneId == null &&
                    state.offsetMinutes != null)
                  _note(
                    '旧设置：当前只按固定偏移 UTC${_signed(state.offsetMinutes!)} 计划；'
                    '选择 IANA 时区并保存后，由宿主解析夏令时。',
                    'zone-migration',
                  ),
                const SizedBox(height: 8),
                _field(
                  'offset',
                  _offset,
                  '显式偏移（UTC±HH:MM）',
                  '+08:00',
                  editable: canRequest,
                  offset: true,
                  error:
                      _offset.text.isNotEmpty &&
                          _fixedOffset(_offset.text) == null
                      ? '请输入 ±HH:MM，范围为 ±14:00'
                      : null,
                ),
                const SizedBox(height: 4),
                const Text(
                  '未设置 IANA 时区时使用该固定偏移（不会随旅行或夏令时变化）；'
                  '偏移与 IANA 时区至少填一项，否则宿主无法判定计划。',
                ),
                const SizedBox(height: 8),
                _field(
                  'quiet-start',
                  _start,
                  '静默开始',
                  'HH:MM',
                  editable: canRequest,
                  error: _minute(_start.text) == null ? '请输入 24 小时制时间' : null,
                ),
                const SizedBox(height: 8),
                _field(
                  'quiet-end',
                  _end,
                  '静默结束',
                  'HH:MM',
                  editable: canRequest,
                  error: _minute(_end.text) == null
                      ? '请输入 24 小时制时间'
                      : _minute(_start.text) == _minute(_end.text)
                      ? '结束必须不同于开始'
                      : null,
                ),
                const SizedBox(height: 4),
                const Text('静默可跨午夜。设定时刻落在静默内时，顺延至静默结束再判断；到期后 15 分钟内可补发（08:14:59 仍会进入投递检查，08:15:00 过期），超过补发窗不追发。'),
                const SizedBox(height: 8),
                _field(
                  'interval',
                  _interval,
                  '最短间隔（分钟）',
                  '1440',
                  editable: canRequest,
                  numeric: true,
                  error: _intervalMinutes(_interval.text) == null
                      ? '请输入 60–10080 之间的整数分钟'
                      : null,
                ),
                const SizedBox(height: 4),
                const Text('两次主动联系之间的最短间隔，默认 1440（每天一次）。'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton(
                      key: const Key('owner-model-proactive-review'),
                      onPressed:
                          canRequest &&
                              draft != null &&
                              state.prerequisitesReady &&
                              state.budgetReady &&
                              (!state.enabled || draft != _saved(state))
                          ? () => _load(expected: state, schedule: draft)
                          : null,
                      child: Text(state.enabled ? '复核并保存设置' : '复核并授权'),
                    ),
                    if (state.enabled)
                      OutlinedButton(
                        key: const Key('owner-model-proactive-disable'),
                        onPressed: canRequest ? () => _write(state) : null,
                        child: const Text('关闭授权（保留设置）'),
                      ),
                    if (!state.enabled)
                      TextButton(
                        key: const Key('owner-model-proactive-save'),
                        onPressed:
                            canRequest &&
                                draft != null &&
                                draft != _saved(state)
                            ? () => setState(() => _saveDraft = draft)
                            : null,
                        child: const Text('保存设置（保持未授权）'),
                      ),
                  ],
                ),
                if (!state.enabled)
                  const Text('保存设置不会开启主动联系；满足门槛后仍需“复核并授权”并再次确认。'),
                if (_saveDraft case final pending?) ...[
                  const SizedBox(height: 8),
                  Text(
                    '确认保存主动联系设置',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '每日 ${_time(pending.local)}（${_zoneLabel(pending)}）\n静默 ${_time(pending.start)}–${_time(pending.end)}${pending.start > pending.end ? '（跨午夜）' : ''}\n最短间隔 ${pending.interval} 分钟',
                  ),
                  const SizedBox(height: 8),
                  const Text('仅保存时间与频率；授权状态保持未授权，不会开启主动联系。'),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      TextButton(
                        key: const Key('owner-model-proactive-save-cancel'),
                        onPressed: () => setState(() => _saveDraft = null),
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        key: const Key('owner-model-proactive-save-confirm'),
                        onPressed:
                            canRequest &&
                                _draft == pending &&
                                identical(_state, state)
                            ? () => _write(state, schedule: pending)
                            : null,
                        child: const Text('确认保存'),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 8),
                const Divider(),
                Text(
                  '最近变更历史（她也可以自己改）',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 4),
                const Text(
                  '显示每次变更是谁改的、旧值变成什么、时间和理由；可一键改回旧版本。'
                  '主人改的值她也可能覆盖，但历史都会保留。',
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: OutlinedButton.icon(
                    key: const Key('owner-model-proactive-history-read'),
                    onPressed: canRequest ? _loadHistory : null,
                    icon: const Icon(Icons.history),
                    label: Text(_historyLoading ? '正在读取变更历史…' : '读取最近变更历史'),
                  ),
                ),
                if (_history case final page?)
                  if (page.items.isEmpty)
                    const Padding(
                      padding: EdgeInsets.only(top: JySpace.sm),
                      child: Text('还没有变更历史。'),
                    )
                  else
                    for (final entry in page.items)
                      Padding(
                        padding: const EdgeInsets.only(top: JySpace.sm),
                        child: JySlab(
                          key: Key(
                            'owner-model-proactive-history-${entry.revision}',
                          ),
                          tone: JyTone.raised,
                          padding: const EdgeInsets.all(JySpace.sm),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '版本 ${entry.revision} · ${_actorLabel(entry.actor)} · ${entry.changedAt.toLocal().toIso8601String()}',
                                style: Theme.of(context).textTheme.titleSmall,
                              ),
                              Text(
                                '理由：${entry.reason.isEmpty ? '未记录理由' : entry.reason}',
                              ),
                              Text('旧值：${_historySummary(entry.before)}'),
                              Text('新值：${_historySummary(entry.after)}'),
                              if (entry.revision < state.revision)
                                Align(
                                  alignment: AlignmentDirectional.centerStart,
                                  child: TextButton(
                                    key: Key(
                                      'owner-model-proactive-revert-${entry.revision}',
                                    ),
                                    onPressed: canRequest
                                        ? () => setState(
                                            () =>
                                                _revertTarget = entry.revision,
                                          )
                                        : null,
                                    child: Text('改回版本 ${entry.revision}'),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                if (_revertTarget case final target?) ...[
                  const SizedBox(height: JySpace.sm),
                  Text(
                    '确认改回版本 $target？',
                    key: const Key('owner-model-proactive-revert-title'),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 4),
                  const Text('会写入一条新的回滚历史；不会修改人格卡或代码。'),
                  const SizedBox(height: JySpace.sm),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      TextButton(
                        key: const Key('owner-model-proactive-revert-cancel'),
                        onPressed: _busy
                            ? null
                            : () => setState(() => _revertTarget = null),
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        key: const Key('owner-model-proactive-revert-confirm'),
                        onPressed: _busy
                            ? null
                            : () {
                                ProactiveHistoryEntry? entry;
                                for (final item
                                    in _history?.items ??
                                        const <ProactiveHistoryEntry>[]) {
                                  if (item.revision == target) {
                                    entry = item;
                                    break;
                                  }
                                }
                                if (entry != null) _revert(entry);
                              },
                        child: const Text('确认改回'),
                      ),
                    ],
                  ),
                ],
                const Divider(),
                SwitchListTile(
                  key: const Key('owner-model-proactive-global-stop'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('账户级停止全部模型主动联系'),
                  subtitle: Text(
                    state.globalBlocked
                        ? '已停止；解除后仍须逐个授权。'
                        : '未全局停止；不代表任何 AI 已获得授权。',
                  ),
                  value: state.globalBlocked,
                  onChanged: canRequest
                      ? (_) {
                          if (_canRequest &&
                              !_busy &&
                              !_globalReview &&
                              identical(_state, state)) {
                            setState(() => _globalReview = true);
                          }
                        }
                      : null,
                ),
              ],
              if (approval != null) ...[
                const SizedBox(height: 8),
                Text(
                  '确认本人私聊授权',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  'AI：${widget.aiLabel} · ${widget.profileId}\n范围：仅当前符合条件的本人 AI 私聊\n等级：${approval.state.socialLevel} · 预算当前可用',
                ),
                const SizedBox(height: 8),
                Text(
                  '每日 ${_time(approval.schedule.local)}（${_zoneLabel(approval.schedule)}）\n静默 ${_time(approval.schedule.start)}–${_time(approval.schedule.end)}${approval.schedule.start > approval.schedule.end ? '（跨午夜）' : ''}\n最短间隔 ${approval.schedule.interval} 分钟',
                ),
                const SizedBox(height: 8),
                const Text('静默内到期会顺延至静默结束再判断。仅保存使用模型的许可，不保证发送；到期后 15 分钟内可补发（08:14:59 仍会进入投递检查，08:15:00 过期），超过补发窗不追发。'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton(
                      key: const Key('owner-model-proactive-cancel'),
                      onPressed: () {
                        setState(() => _review = null);
                        _anchor();
                      },
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      key: const Key('owner-model-proactive-confirm'),
                      onPressed: canRequest
                          ? () => _write(approval.state, approval: approval)
                          : null,
                      child: Text(approval.state.enabled ? '确认保存设置' : '确认授权'),
                    ),
                  ],
                ),
              ],
              if (_globalReview && state != null) ...[
                const SizedBox(height: 8),
                Text(
                  state.globalBlocked ? '解除账户级停止？' : '停止全部模型主动联系？',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  state.globalBlocked
                      ? '只解除账户级阻断，不会开启任何 AI 的主动联系。'
                      : '撤回所有 AI 当前的主动联系授权，保留时间与频率设置。再次开启须逐个确认。',
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton(
                      key: const Key('owner-model-proactive-global-cancel'),
                      onPressed: () => setState(() => _globalReview = false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      key: const Key('owner-model-proactive-global-confirm'),
                      onPressed: canRequest ? () => _saveGlobal(state) : null,
                      child: Text(state.globalBlocked ? '确认解除' : '确认停止'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
