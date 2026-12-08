import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/creative_api.dart';
import '../../net/host_connection.dart';
import '../../platform/native_platform.dart';
import '../../ui/ui.dart';
import 'creative_report_detail.dart';

/// Creative surface for the merged host creative endpoints: relationship
/// weekly/annual reports (CR-03), late-night radio (CR-07), and the owner's
/// explicit report-scope/radio authorization.
///
/// Reports and radio stay read-only. Only the authorization section may replace
/// the owner's current scope/radio choice; it never starts generation, never
/// plays audio and never infers availability. When no host loader is wired
/// (offline or an unbound shell) it reports an honest unknown state instead of
/// inventing content. Empty host lists are honest empty states, distinct from
/// an unbound or failed load.
class CreativeScreen extends StatefulWidget {
  const CreativeScreen({
    super.key,
    this.loadReports,
    this.loadRadio,
    this.loadAuthorizationTargets,
    this.readAuthorization,
    this.saveAuthorization,
    this.sessionContext,
    this.sessionChanges,
    this.saveShareImage,
  });

  /// Host-backed readers. [CreativeApi.listReports] / [CreativeApi.listRadio]
  /// satisfy these once a connection is available; tests inject them directly.
  final Future<List<CreativeReportSummary>> Function()? loadReports;
  final Future<List<CreativeRadioEpisode>> Function()? loadRadio;

  /// Owner-scoped current authorization for every owned AI profile, plus the
  /// explicit read/write pair used to confirm a save. All three are required
  /// before the section is offered; none ever runs against an unbound session.
  final Future<List<CreativeAuthorizationTarget>> Function()?
  loadAuthorizationTargets;
  final Future<CreativeAuthorizationState> Function(String aiId)?
  readAuthorization;
  final Future<CreativeAuthorizationState> Function(
    String aiId, {
    required Set<String> scopes,
    required bool radioEnabled,
  })?
  saveAuthorization;

  /// A non-null runtime identity for this authenticated, unlocked session.
  /// The shell notifies on changes so even transient interruptions invalidate
  /// the previously loaded data.
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  /// Explicit local save boundary for the report share PNG (CR-03 / REQ-118).
  /// Wired by the shell to [NativePlatform.saveImageFile]; tests inject a fake.
  /// Null hides the share action instead of pretending the client can save.
  final Future<PlatformSavedFile?> Function(Uint8List bytes)? saveShareImage;

  @override
  State<CreativeScreen> createState() => _CreativeScreenState();
}

class _CreativeScreenState extends State<CreativeScreen> {
  List<CreativeReportSummary>? _reports;
  List<CreativeRadioEpisode>? _radio;
  bool _loading = false;
  bool _failed = false;
  final _expanded = <String>{};

  List<CreativeAuthorizationTarget>? _authorizationTargets;
  bool _authorizationLoading = false;
  bool _authorizationFailed = false;
  final _scopeDrafts = <String, Set<String>>{};
  final _radioDrafts = <String, bool>{};
  final _saveNotices = <String, String>{};
  final _saveNoticeErrors = <String, bool>{};
  String? _savingAiId;

  static const _scopeLabels = {
    'privateChat': '私聊',
    'groupChat': '群聊',
    'moments': '朋友圈',
  };

  // Like device sessions, this view stays invalidated after leaving the
  // opening session. Reopening the tab must be an explicit user action.
  late final Object? _openingContext;
  late final Listenable? _sessionChanges;
  bool _sessionInvalid = false;

  @override
  void initState() {
    super.initState();
    _openingContext = widget.sessionContext?.call();
    _sessionChanges = widget.sessionChanges;
    _sessionChanges?.addListener(_onSessionChanged);
    _load();
    _loadAuthorization();
  }

  @override
  void didUpdateWidget(CreativeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(_sessionChanges, widget.sessionChanges) ||
        !_sessionMatches) {
      _invalidateSession();
    }
  }

  @override
  void dispose() {
    _sessionChanges?.removeListener(_onSessionChanged);
    super.dispose();
  }

  bool get _sessionMatches =>
      !_sessionInvalid &&
      (widget.sessionContext == null
          ? _sessionChanges == null
          : _openingContext != null &&
                widget.sessionContext!() == _openingContext);

  void _invalidateSession() {
    if (_sessionInvalid) return;
    setState(() {
      _sessionInvalid = true;
      _reports = null;
      _radio = null;
      _loading = false;
      _failed = false;
      _expanded.clear();
      _authorizationTargets = null;
      _authorizationLoading = false;
      _authorizationFailed = false;
      _scopeDrafts.clear();
      _radioDrafts.clear();
      _saveNotices.clear();
      _saveNoticeErrors.clear();
      _savingAiId = null;
    });
  }

  void _onSessionChanged() {
    // Even if the session changes back before the next frame, discard the old
    // list and expanded subtree now instead of letting it become visible again.
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  Future<void> _load() async {
    if (!mounted || !_sessionMatches || _loading) return;
    final reports = widget.loadReports;
    final radio = widget.loadRadio;
    if (reports == null || radio == null) return;
    setState(() {
      _loading = true;
      _failed = false;
      _reports = null;
      _radio = null;
      _expanded.clear();
    });
    try {
      final loadedReports = await reports();
      if (!mounted || !_sessionMatches) return;
      final loadedRadio = await radio();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _reports = List.unmodifiable(loadedReports);
        _radio = List.unmodifiable(loadedRadio);
        _loading = false;
      });
    } catch (_) {
      // Never surface upstream response bodies, ids or provider prose.
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  bool get _authorizationBound =>
      widget.loadAuthorizationTargets != null &&
      widget.readAuthorization != null &&
      widget.saveAuthorization != null;

  Future<void> _refreshAll() async {
    await Future.wait<void>([_load(), _loadAuthorization()]);
  }

  Future<void> _loadAuthorization() async {
    if (!mounted || !_sessionMatches || !_authorizationBound) return;
    if (_authorizationLoading) return;
    setState(() {
      _authorizationLoading = true;
      _authorizationFailed = false;
      _authorizationTargets = null;
      _scopeDrafts.clear();
      _radioDrafts.clear();
      _saveNotices.clear();
      _saveNoticeErrors.clear();
    });
    try {
      final targets = await widget.loadAuthorizationTargets!();
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _authorizationTargets = List.unmodifiable(targets);
        for (final target in targets) {
          _scopeDrafts[target.aiId] = {...target.state.scopes};
          _radioDrafts[target.aiId] = target.state.radioEnabled;
        }
        _authorizationLoading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _authorizationLoading = false;
        _authorizationFailed = true;
      });
    }
  }

  bool _authorizationDirty(CreativeAuthorizationTarget target) {
    final draft = _scopeDrafts[target.aiId];
    final live = target.state.scopes;
    final radio = _radioDrafts[target.aiId];
    return draft == null ||
        radio == null ||
        radio != target.state.radioEnabled ||
        draft.length != live.length ||
        !draft.containsAll(live);
  }

  String _authorizationSummary(Set<String> scopes, bool radioEnabled) {
    final labels = [
      for (final entry in _scopeLabels.entries)
        if (scopes.contains(entry.key)) entry.value,
    ];
    final reports = labels.isEmpty ? '未授权统计范围' : '已授权${labels.join('、')}';
    return '$reports · ${radioEnabled ? '电台已授权' : '电台未授权'}';
  }

  void _toggleScope(String aiId, String scope, bool selected) {
    if (_savingAiId != null) return;
    setState(() {
      final draft = _scopeDrafts.putIfAbsent(aiId, () => <String>{});
      if (selected) {
        draft.add(scope);
      } else {
        draft.remove(scope);
      }
      _saveNotices.remove(aiId);
      _saveNoticeErrors.remove(aiId);
    });
  }

  void _setRadio(String aiId, bool enabled) {
    if (_savingAiId != null) return;
    setState(() {
      _radioDrafts[aiId] = enabled;
      _saveNotices.remove(aiId);
      _saveNoticeErrors.remove(aiId);
    });
  }

  Future<void> _saveTarget(CreativeAuthorizationTarget target) async {
    if (!_sessionMatches ||
        !_authorizationBound ||
        _savingAiId != null ||
        !_authorizationDirty(target)) {
      return;
    }
    final requested = {...?_scopeDrafts[target.aiId]};
    final requestedRadio = _radioDrafts[target.aiId] ?? false;
    setState(() {
      _savingAiId = target.aiId;
      _saveNotices.remove(target.aiId);
      _saveNoticeErrors.remove(target.aiId);
    });
    try {
      final echoed = await widget.saveAuthorization!(
        target.aiId,
        scopes: requested,
        radioEnabled: requestedRadio,
      );
      if (!mounted || !_sessionMatches) return;
      var confirmed = echoed;
      String? warning;
      if (!_sameAuthorization(
        confirmed,
        target.aiId,
        requested,
        requestedRadio,
      )) {
        warning = '授权结果与提交不一致，正在按宿主实际状态显示。';
      }
      try {
        final live = await widget.readAuthorization!(target.aiId);
        if (!mounted || !_sessionMatches) return;
        confirmed = live;
        if (!_sameAuthorization(live, target.aiId, requested, requestedRadio)) {
          warning = '宿主已保存的授权与提交不一致，已显示当前实际状态。';
        }
      } catch (_) {
        warning ??= '保存已提交，但未能回读当前状态；请手动刷新确认。';
      }
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _authorizationTargets = List.unmodifiable([
          for (final item in _authorizationTargets ?? const [])
            if (item.aiId == target.aiId)
              CreativeAuthorizationTarget(
                aiId: item.aiId,
                displayName: item.displayName,
                state: confirmed,
              )
            else
              item,
        ]);
        _scopeDrafts[target.aiId] = {...confirmed.scopes};
        _radioDrafts[target.aiId] = confirmed.radioEnabled;
        _saveNotices[target.aiId] = warning ?? '授权已保存。';
        _saveNoticeErrors[target.aiId] = warning != null;
        _savingAiId = null;
      });
    } catch (error) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _saveNotices[target.aiId] = _authorizationFailure(error);
        _saveNoticeErrors[target.aiId] = true;
        _savingAiId = null;
      });
    }
  }

  bool _sameAuthorization(
    CreativeAuthorizationState state,
    String aiId,
    Set<String> scopes,
    bool radioEnabled,
  ) =>
      state.aiId == aiId &&
      state.radioEnabled == radioEnabled &&
      state.scopes.length == scopes.length &&
      state.scopes.containsAll(scopes);

  String _authorizationFailure(Object error) {
    if (error is HostRequestException) {
      return switch (error.failure.code) {
        FailureCode.unauthenticated => '登录状态已失效，请重新登录后再试。',
        FailureCode.invalidArgument => '授权请求被宿主拒绝，未保存；请刷新后重试。',
        FailureCode.forbidden => '没有权限修改这个 AI 的统计授权。',
        FailureCode.notFound => '这个 AI 档案已不存在，请刷新列表。',
        FailureCode.conflict => '授权状态已变化，请刷新后再试。',
        FailureCode.rateLimited => '操作过于频繁，请稍后重试。',
        _ => '宿主暂不可用，授权结果未确认；请检查连接后重试。',
      };
    }
    if (error is FormatException) {
      return '宿主返回的授权状态无法验证，未显示为已保存；请刷新后重试。';
    }
    return '授权保存失败，结果未确认；请检查连接后重试。';
  }

  static String _kindLabel(String kind) => kind == 'annual' ? '年报' : '周报';

  static String _statusLabel(String status) => switch (status) {
    'generated' => '已生成',
    'missed' => '已错过',
    'deferred' => '待重试',
    _ => '状态未知',
  };

  static String _clip(String text) {
    final trimmed = text.trim();
    if (trimmed.length <= 24) return trimmed;
    return '${trimmed.substring(0, 24)}…';
  }

  static String _topics(CreativeReport report) {
    final labels = report.commonTopics
        .take(3)
        .map((topic) => topic.label)
        .where((label) => label.isNotEmpty)
        .toList();
    return labels.isEmpty ? '' : '共同话题：${labels.join('、')}';
  }

  double get _pagePad => MediaQuery.sizeOf(context).width < 720
      ? JySpace.pageNarrow
      : JySpace.pageWide;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final bound = widget.loadReports != null && widget.loadRadio != null;
    if (!_sessionMatches) {
      return Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: EdgeInsets.all(_pagePad),
              child: StatusPanel(
                key: const Key('creative-session-invalid'),
                icon: Icons.lock_outline_rounded,
                title: '动态已清除',
                detail: '登录、锁定或账号已变化；报告信息已清除，请重新打开动态。',
              ),
            ),
          ),
        ),
      );
    }
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: _pagePad),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _loading
                            ? '正在读取宿主创作数据…'
                            : '报告只读；统计授权可修改。可下拉或点右侧刷新（无自动重试）。',
                        style: text.bodySmall?.copyWith(color: palette.text3),
                      ),
                    ),
                    JyPressable(
                      // No pressed feedback while the button itself is disabled
                      // (unbound host or a load already in flight).
                      enabled: bound && !_loading,
                      borderRadius: BorderRadius.circular(JyRadius.md),
                      child: TextButton.icon(
                        key: const Key('creative-refresh'),
                        onPressed: _loading || !bound ? null : _refreshAll,
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                        label: const Text('刷新'),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(child: _body(context, bound, text)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, bool bound, TextTheme text) {
    final palette = JyPalette.of(context);
    final Widget child;
    if (_loading) {
      child = Center(
        key: const ValueKey('creative-loading'),
        child: const Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取动态'),
        ),
      );
    } else if (!bound) {
      child = Center(
        key: const ValueKey('creative-unbound-state'),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: StatusPanel(
            key: const Key('creative-unbound'),
            tone: StatusTone.offline,
            icon: Icons.link_off_rounded,
            title: '还没有连接宿主',
            detail: '创作内容需要接入宿主连接后显示；宿主读取接口已就绪。',
          ),
        ),
      );
    } else if (_failed) {
      child = Center(
        key: const ValueKey('creative-failed'),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(JySpace.xl),
          child: StatusPanel(
            tone: StatusTone.error,
            icon: Icons.cloud_off_rounded,
            title: '没能读取动态',
            detail: '读取失败，请稍后重试；不会自动重试。',
            action: JyPressable(
              borderRadius: BorderRadius.circular(JyRadius.md),
              child: FilledButton.tonal(
                key: const Key('creative-retry'),
                style: FilledButton.styleFrom(
                  backgroundColor: palette.signalSoft,
                  foregroundColor: palette.onSignalSoft,
                ),
                onPressed: _refreshAll,
                child: const Text('手动重试'),
              ),
            ),
          ),
        ),
      );
    } else {
      child = KeyedSubtree(
        key: const ValueKey('creative-content'),
        child: _content(context, text),
      );
    }
    return JySwitcher(child: child);
  }

  Widget _content(BuildContext context, TextTheme text) {
    final palette = JyPalette.of(context);
    final reports = _reports ?? const <CreativeReportSummary>[];
    final radio = _radio ?? const <CreativeRadioEpisode>[];
    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.only(bottom: JySpace.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: ExcludeSemantics(
                child: Icon(
                  Icons.info_outline_rounded,
                  size: 16,
                  color: palette.text3,
                ),
              ),
            ),
            const SizedBox(width: JySpace.sm),
            Expanded(
              child: Text(
                '数据来自宿主实时读取；以下为只读展示，本页不触发生成或播放。',
                key: const Key('creative-live-note'),
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
          ],
        ),
      ),
      if (_authorizationBound) ...[
        const JySectionHeader(title: '周报统计授权'),
        _authorizationSection(context, text),
        const SizedBox(height: JySpace.lg),
      ],
      const JySectionHeader(title: '关系周报 / 年报'),
      if (reports.isEmpty)
        _emptyCard(
          context,
          '暂无周报或年报。',
          const Key('creative-empty-reports'),
          detail: _authorizationBound
              ? '报告只统计你在上方授权的范围；授权后由宿主按计划生成。'
              : '周报只统计本人授权的范围；授权需先在宿主侧完成。',
        )
      else
        for (var i = 0; i < reports.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.md),
            child: JyEntrance(
              index: i,
              child: _reportCard(context, reports[i]),
            ),
          ),
      const SizedBox(height: JySpace.lg),
      const JySectionHeader(title: '深夜电台'),
      if (radio.isEmpty)
        _emptyCard(context, '暂无电台期次。', const Key('creative-empty-radio'))
      else
        JyGroup(
          children: [for (final episode in radio) _radioRow(context, episode)],
        ),
      const SizedBox(height: JySpace.xl),
    ];
    return RefreshIndicator(
      onRefresh: _refreshAll,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [for (final child in children) _bounded(child)],
      ),
    );
  }

  /// Keeps the single column readable on wide layouts.
  Widget _bounded(Widget child) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 720),
      child: child,
    ),
  );

  Widget _emptyCard(
    BuildContext context,
    String message,
    Key key, {
    String? detail,
  }) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      key: key,
      padding: const EdgeInsets.only(bottom: JySpace.md),
      child: JySlab(
        tone: JyTone.raised,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: ExcludeSemantics(
                child: Icon(
                  Icons.info_outline_rounded,
                  size: 18,
                  color: palette.text3,
                ),
              ),
            ),
            const SizedBox(width: JySpace.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    message,
                    style: text.bodyMedium?.copyWith(color: palette.text2),
                  ),
                  if (detail != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      detail,
                      style: text.bodySmall?.copyWith(color: palette.text3),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _authorizationSection(BuildContext context, TextTheme text) {
    final palette = JyPalette.of(context);
    if (_authorizationLoading) {
      return Padding(
        key: const ValueKey('creative-authorization-loading'),
        padding: const EdgeInsets.symmetric(vertical: JySpace.lg),
        child: const JyBusyIndicator(label: '正在读取统计授权'),
      );
    }
    if (_authorizationFailed) {
      return Padding(
        padding: const EdgeInsets.only(bottom: JySpace.md),
        child: JyBanner(
          message: '没能读取统计授权，请稍后重试；不会自动重试。',
          key: const Key('creative-authorization-failed'),
          onClose: null,
        ),
      );
    }
    final targets =
        _authorizationTargets ?? const <CreativeAuthorizationTarget>[];
    if (targets.isEmpty) {
      return _emptyCard(
        context,
        '还没有可授权的 AI 档案。',
        const Key('creative-authorization-empty'),
        detail: '先创建并设置自己的 AI，再回来授权周报统计范围。',
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: JySpace.sm),
          child: Text(
            '周报和年报只统计这里授权的范围；撤回后，后续报告不再读取对应数据。',
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
        ),
        for (final target in targets)
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.md),
            child: _authorizationCard(context, target, text),
          ),
      ],
    );
  }

  Widget _authorizationCard(
    BuildContext context,
    CreativeAuthorizationTarget target,
    TextTheme text,
  ) {
    final palette = JyPalette.of(context);
    final draft = _scopeDrafts[target.aiId] ?? target.state.scopes;
    final radio = _radioDrafts[target.aiId] ?? target.state.radioEnabled;
    final saving = _savingAiId == target.aiId;
    final disabled = _savingAiId != null;
    final dirty = _authorizationDirty(target);
    final notice = _saveNotices[target.aiId];
    final noticeIsError = _saveNoticeErrors[target.aiId] ?? false;
    return JySlab(
      key: Key('creative-authorization-${target.aiId}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ExcludeSemantics(
                child: Icon(
                  Icons.insights_outlined,
                  size: 20,
                  color: palette.text2,
                ),
              ),
              const SizedBox(width: JySpace.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      target.displayName,
                      style: text.titleMedium?.copyWith(color: palette.text1),
                    ),
                    Text(
                      '宿主当前：${_authorizationSummary(target.state.scopes, target.state.radioEnabled)}',
                      key: Key('creative-auth-state-${target.aiId}'),
                      style: text.bodySmall?.copyWith(color: palette.text3),
                    ),
                  ],
                ),
              ),
              if (dirty)
                Text(
                  '未保存',
                  style: text.labelSmall?.copyWith(color: palette.signal),
                ),
            ],
          ),
          const SizedBox(height: JySpace.sm),
          Text('统计范围', style: text.labelMedium?.copyWith(color: palette.text2)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final entry in _scopeLabels.entries)
                FilterChip(
                  key: Key('creative-auth-scope-${entry.key}-${target.aiId}'),
                  label: Text(entry.value),
                  selected: draft.contains(entry.key),
                  onSelected: disabled
                      ? null
                      : (selected) =>
                            _toggleScope(target.aiId, entry.key, selected),
                ),
            ],
          ),
          const SizedBox(height: JySpace.xs),
          SwitchListTile(
            key: Key('creative-auth-radio-${target.aiId}'),
            contentPadding: EdgeInsets.zero,
            value: radio,
            onChanged: disabled
                ? null
                : (value) => _setRadio(target.aiId, value),
            title: const Text('深夜电台授权'),
            subtitle: const Text('独立于周报范围；关闭即撤回电台生成授权。'),
          ),
          if (notice != null) ...[
            const SizedBox(height: JySpace.xs),
            JyBanner(
              message: notice,
              key: Key('creative-auth-notice-${target.aiId}'),
              kind: noticeIsError ? JyBannerKind.error : JyBannerKind.success,
            ),
          ],
          const SizedBox(height: JySpace.sm),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              key: Key('creative-auth-save-${target.aiId}'),
              onPressed: dirty && !disabled ? () => _saveTarget(target) : null,
              child: saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('保存授权'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _reportCard(BuildContext context, CreativeReportSummary summary) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final key = ValueKey((summary.aiId, summary.kind, summary.periodKey));
    final icon = summary.kind == 'annual'
        ? Icons.auto_awesome_outlined
        : Icons.article_outlined;
    final title = Text(
      '${_kindLabel(summary.kind)} · ${summary.periodKey}',
      style: text.titleMedium?.copyWith(color: palette.text1),
    );
    final leading = JyIconTile(icon: icon, color: palette.onEmberSoft);
    final report = summary.report;
    final usable =
        summary.status == 'generated' &&
        report != null &&
        report.kind == summary.kind &&
        report.periodKey == summary.periodKey;
    final status = _statusLabel(summary.status);
    final topics = usable ? _topics(report) : '';
    final subtitle = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'AI：${summary.aiId}',
          style: text.bodySmall?.copyWith(color: palette.text2),
        ),
        Text(switch ((summary.status, usable, topics.isEmpty)) {
          ('generated', false, _) => '$status · 缺少报告内容',
          ('generated', true, false) => '$status · $topics',
          _ => status,
        }, style: text.bodyMedium?.copyWith(color: palette.text2)),
      ],
    );
    if (!usable) {
      return JySlab(
        padding: EdgeInsets.zero,
        child: ListTile(
          key: key,
          leading: leading,
          title: title,
          subtitle: subtitle,
        ),
      );
    }
    final id = '${summary.aiId}|${summary.kind}|${summary.periodKey}';
    final expanded = _expanded.contains(id);
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return JyPressable(
      borderRadius: BorderRadius.circular(JyRadius.lg),
      child: JySlab(
        padding: EdgeInsets.zero,
        child: ExpansionTile(
          key: key,
          leading: leading,
          title: title,
          subtitle: subtitle,
          trailing: JyChevron(expanded: expanded),
          onExpansionChanged: (open) =>
              setState(() => open ? _expanded.add(id) : _expanded.remove(id)),
          expansionAnimationStyle: reduceMotion
              ? AnimationStyle.noAnimation
              : AnimationStyle(
                  duration: JyMotion.of(context, JyDurations.standard),
                  curve: JyCurves.enter,
                  reverseCurve: JyCurves.exit,
                ),
          children: [
            CreativeReportDetail(
              report: report,
              aiId: summary.aiId,
              saveShareImage: widget.saveShareImage,
              sessionChanges: _sessionChanges,
              sessionActive: () => _sessionMatches,
            ),
          ],
        ),
      ),
    );
  }

  Widget _radioRow(BuildContext context, CreativeRadioEpisode episode) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return ListTile(
      key: ValueKey('radio-${episode.dateKey}'),
      minTileHeight: JySpace.rowMinHeight,
      leading: JyIconTile(
        icon: episode.playableOffline
            ? Icons.offline_pin_outlined
            : Icons.play_circle_outline,
        color: palette.onEmberSoft,
      ),
      title: Text(
        episode.dateKey,
        style: text.titleMedium?.copyWith(
          color: palette.text1,
          fontFeatures: JyTypography.tabularFigures,
        ),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            // Only the host flag: whether the host marks the audio reference
            // playable offline. It says nothing about this client's abilities.
            '音色 ${_clip(episode.voiceId)} · 宿主标记：'
            '${episode.playableOffline ? '可离线播放' : '在线播放'}',
            style: text.bodyMedium?.copyWith(color: palette.text2),
          ),
          Text(
            // This client reads metadata and the script only: there is no
            // audio download, cache or playback here, whichever host flag.
            '本端不提供音频下载、缓存或播放。',
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
          Text(
            _clip(episode.script.text),
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
        ],
      ),
    );
  }
}
