import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/companion_api.dart';
import '../../ui/ui.dart';
import 'companion_common.dart';

/// FR-51「关于我」档案页面。
///
/// 数据全部来自宿主回执：AI 只能提议修改，owner 在此显式编辑；每次保存都
/// 走宿主修订号（乐观并发），历史可回滚。离线时展示本机缓存并只读。
class AboutMeScreen extends StatefulWidget {
  const AboutMeScreen({
    super.key,
    this.api,
    this.aiAccountId,
    this.aiDisplayName,
    this.sessionContext,
    this.sessionChanges,
  });

  final CompanionApi? api;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  @override
  State<AboutMeScreen> createState() => _AboutMeScreenState();
}

class _AboutMeScreenState extends State<AboutMeScreen> {
  AboutMeSnapshot? _snapshot;
  AboutMeContextSettings? _context;
  bool _contextBusy = false;
  bool _contextFailed = false;
  bool _loading = false;
  bool _failed = false;
  bool _fromCache = false;
  DateTime? _cachedAt;
  String? _notice;
  bool _busy = false;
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
  }

  @override
  void didUpdateWidget(AboutMeScreen oldWidget) {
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
      _snapshot = null;
      _context = null;
      _contextBusy = false;
      _contextFailed = false;
      _loading = false;
      _failed = false;
      _notice = null;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || _loading ||
        !_sessionMatches) {
      return;
    }
    unawaited(_loadContext());
    setState(() {
      _loading = true;
      _failed = false;
      _notice = null;
    });
    try {
      final snapshot = await api.aboutMe(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _snapshot = snapshot;
        _fromCache = api.fromCache;
        _cachedAt = api.cachedAt;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  Future<void> _loadContext() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || !mounted || !_sessionMatches) return;
    try {
      final settings = await api.aboutMeContext(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _context = settings;
        _contextFailed = false;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _context = null;
        _contextFailed = true;
      });
    }
  }

  Future<void> _toggleContext(bool enabled) async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    final current = _context;
    if (api == null ||
        aiId == null ||
        current == null ||
        _contextBusy ||
        _fromCache ||
        !_sessionMatches) {
      return;
    }
    if (enabled && !current.enabled) {
      final approved = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          key: const Key('about-me-context-disclosure'),
          title: const Text('在对话中使用关于我？'),
          content: const Text(
            '开启后，你保存的关于我会用于这个 AI 的对话。\n\n'
            '只会注入 ≤120 字摘要；关闭后这个 AI 的对话不再使用关于我。',
          ),
          actions: [
            TextButton(
              key: const Key('about-me-context-cancel'),
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('about-me-context-confirm'),
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('确认开启'),
            ),
          ],
        ),
      );
      if (approved != true || !mounted || !_sessionMatches) return;
    }
    setState(() => _contextBusy = true);
    try {
      final saved = await api.setAboutMeContext(
        aiId,
        expectedRevision: current.revision,
        enabled: enabled,
      );
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _context = saved;
        _contextFailed = false;
        _notice = enabled
            ? '已开启：这个 AI 的对话会使用关于我。'
            : '已关闭：这个 AI 的对话不再使用关于我。';
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(
        () => _notice = '开关保存失败或结果未知，请刷新后重试；不会自动重试。',
      );
    } finally {
      if (mounted) setState(() => _contextBusy = false);
    }
  }

  Future<void> _openEditor() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    final current = _snapshot;
    if (api == null ||
        aiId == null ||
        current == null ||
        _busy ||
        _fromCache ||
        !_sessionMatches) {
      return;
    }
    final saved = await showJySheet<({AboutMeSnapshot snapshot, String reason})>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _AboutMeEditorSheet(
        aiDisplayName: widget.aiDisplayName,
        initial: current,
        save: api.saveAboutMe,
        aiAccountId: aiId,
      ),
    );
    if (saved == null || !mounted || !_sessionMatches) return;
    setState(() {
      _snapshot = saved.snapshot;
      _notice = saved.reason;
      _fromCache = false;
      _cachedAt = null;
    });
  }

  Future<void> _openHistory() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null || _busy || !_sessionMatches) return;
    setState(() => _busy = true);
    try {
      final items = await api.aboutMeHistory(aiId);
      if (!mounted || !_sessionMatches) return;
      final rolled = await showDialog<AboutMeSnapshot>(
        context: context,
        builder: (dialogContext) => Dialog(
          insetPadding: const EdgeInsets.all(JySpace.lg),
          child: _AboutMeHistoryPanel(
            items: items,
            onRollback: (revision) => api.rollbackAboutMe(
              aiId,
              revision: revision,
            ),
          ),
        ),
      );
      if (rolled == null || !mounted || !_sessionMatches) return;
      setState(() {
        _snapshot = rolled;
        _notice = '已回滚到修订 ${rolled.revision}（新的修订，不删除历史）。';
        _fromCache = false;
        _cachedAt = null;
      });
    } catch (_) {
      if (!mounted || !_sessionMatches) return;
      setState(() => _notice = '读取历史失败，请稍后手动重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.api != null && widget.aiAccountId != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.aiDisplayName == null
              ? '关于我'
              : '关于我 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('about-me-history'),
            tooltip: '修改历史与回滚',
            onPressed: _busy || !bound || !_sessionMatches ? null : _openHistory,
            icon: const Icon(Icons.history_rounded),
          ),
          IconButton(
            key: const Key('about-me-refresh'),
            tooltip: '刷新档案',
            onPressed: _loading || !bound || !_sessionMatches ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: _sessionMatches ? _body(context, bound) : _sessionInvalidBody(),
        ),
      ),
    );
  }

  Widget _sessionInvalidBody() => CompanionStatusPanel(
    panelKey: const Key('about-me-session-invalid'),
    icon: Icons.lock_outline_rounded,
    title: '档案已清除',
    detail: '登录、锁定或账号已变化；档案信息已清除，请重新打开页面。',
  );

  Widget _body(BuildContext context, bool bound) {
    if (_loading) {
      return Center(
        key: const ValueKey('about-me-loading'),
        child: const Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取档案'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('about-me-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '「关于我」需要接入宿主连接后显示；离线时不编辑、不推断。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('about-me-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取档案',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('about-me-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final snapshot = _snapshot;
    if (snapshot == null) return const SizedBox.shrink();
    final profile = snapshot.profile;
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          if (_fromCache) CompanionOfflineBanner(cachedAt: _cachedAt),
          const CompanionHint(
            '档案只对这位 AI 可见；敏感字段整体加密存储，不进导出、朋友圈或其它 AI 上下文。'
            '每轮对话只注入 ≤120 字摘要，全文由 AI 按需读取。',
          ),
          if (_notice != null)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: JySlab(
                key: const Key('about-me-notice'),
                tone: JyTone.raised,
                child: Text(
                  _notice!,
                  style: text.bodyMedium?.copyWith(color: palette.text2),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.md),
            child: Text(
              '修订 ${snapshot.revision}'
              '${snapshot.updatedAt == null ? '' : ' · 更新于 ${formatCompanionMoment(snapshot.updatedAt!)}'}',
              key: const Key('about-me-revision'),
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.md),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: JySlab(
                  key: const Key('about-me-context-card'),
                  child: _context == null
                      ? Text(
                          _contextFailed
                              ? '暂时无法读取「在对话中使用关于我」开关，请刷新后重试。'
                              : '正在读取对话开关…',
                          key: const Key('about-me-context-status'),
                          style: text.bodyMedium?.copyWith(color: palette.text2),
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SwitchListTile(
                              key: const Key('about-me-context-switch'),
                              contentPadding: EdgeInsets.zero,
                              title: const Text('在对话中使用关于我'),
                              subtitle: Text(
                                _context!.enabled
                                    ? '已开启：保存的关于我会用于这个 AI 的对话。'
                                    : '已关闭：这个 AI 的对话不会使用关于我。',
                              ),
                              value: _context!.enabled,
                              onChanged: _contextBusy || _fromCache
                                  ? null
                                  : (value) => _toggleContext(value),
                            ),
                            if (_context!.defaults)
                              Text(
                                '当前为默认开启（尚未显式确认）。开启后，你保存的关于我会用于这个 AI 的对话；'
                                '不需要可随时关闭。',
                                key: const Key('about-me-context-default-note'),
                                style: text.bodySmall?.copyWith(
                                  color: palette.text3,
                                ),
                              ),
                          ],
                        ),
                ),
              ),
            ),
          ),
          if (profile.isEmpty)
            CompanionStatusPanel(
              panelKey: const Key('about-me-empty'),
              icon: Icons.badge_outlined,
              title: '还没有填写档案',
              detail: '写下她该怎么称呼你、你的喜好与禁忌，还有重要的日子。',
              action: _fromCache
                  ? null
                  : FilledButton(
                      key: const Key('about-me-empty-create'),
                      onPressed: _openEditor,
                      child: const Text('填写关于我'),
                    ),
            )
          else ...[
            _fieldCard(context, '称呼', profile.addressTerm, '她怎么叫你'),
            _fieldCard(context, '生日', profile.birthday, 'MM-DD 或 YYYY-MM-DD'),
            _fieldCard(context, '喜好', profile.likes, null),
            _fieldCard(context, '禁忌/雷区', profile.taboos, null),
            _fieldCard(context, '作息', profile.routine, null),
            _daysCard(context, profile),
            _fieldCard(
              context,
              '时区',
              _offsetLabel(profile.timezoneOffsetMinutes),
              '重要日子与提醒按此时区换算',
            ),
          ],
          const SizedBox(height: JySpace.md),
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Text(
                'AI 只能提议修改档案，提议会进入统一提议收件箱，由你同意后才生效。'
                '农历重要日子只显示换算结果，不静默补提醒。',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
          ),
          const SizedBox(height: JySpace.xxl),
        ],
      ),
    );
  }

  Widget _fieldCard(
    BuildContext context,
    String label,
    String? value,
    String? hint,
  ) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.md),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: SizedBox(
            width: double.infinity,
            child: JySlab(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: text.labelMedium?.copyWith(color: palette.text3),
                  ),
                  const SizedBox(height: JySpace.xs),
                  Text(
                    value == null || value.trim().isEmpty ? '未填写' : value,
                    key: Key('about-me-field-$label'),
                    style: text.titleMedium?.copyWith(
                      color: value == null || value.trim().isEmpty
                          ? palette.text3
                          : palette.text1,
                    ),
                  ),
                  if (hint != null)
                    Padding(
                      padding: const EdgeInsets.only(top: JySpace.xs),
                      child: Text(
                        hint,
                        style: text.bodySmall?.copyWith(color: palette.text3),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _daysCard(BuildContext context, AboutMeProfile profile) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.md),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: SizedBox(
            width: double.infinity,
            child: JySlab(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '重要日子',
                    style: text.labelMedium?.copyWith(color: palette.text3),
                  ),
                  const SizedBox(height: JySpace.xs),
                  if (profile.importantDays.isEmpty)
                    Text(
                      '未填写',
                      style: text.titleMedium?.copyWith(color: palette.text3),
                    )
                  else
                    for (final day in profile.importantDays)
                      Padding(
                        padding: const EdgeInsets.only(top: JySpace.xs),
                        child: Row(
                          children: [
                            Text(
                              day.date,
                              style: text.titleMedium?.copyWith(
                                color: palette.text1,
                                fontFeatures: JyTypography.tabularFigures,
                              ),
                            ),
                            const SizedBox(width: JySpace.sm),
                            Expanded(
                              child: Text(
                                day.label,
                                style: text.bodyMedium?.copyWith(
                                  color: palette.text2,
                                ),
                              ),
                            ),
                            Text(
                              day.calendar == 'lunar'
                                  ? (day.leapMonth ? '农历·闰月' : '农历')
                                  : '公历',
                              style: text.bodySmall?.copyWith(
                                color: palette.text3,
                              ),
                            ),
                          ],
                        ),
                      ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  static String _offsetLabel(int minutes) {
    final sign = minutes < 0 ? '-' : '+';
    final total = minutes.abs();
    final hours = (total ~/ 60).toString().padLeft(2, '0');
    final mins = (total % 60).toString().padLeft(2, '0');
    return 'UTC$sign$hours:$mins';
  }
}

/// 编辑档案的底部面板：所有字段显式填写，保存时整档提交。
class _AboutMeEditorSheet extends StatefulWidget {
  const _AboutMeEditorSheet({
    required this.aiDisplayName,
    required this.initial,
    required this.aiAccountId,
    required this.save,
  });

  final String? aiDisplayName;
  final AboutMeSnapshot initial;
  final String aiAccountId;
  final Future<AboutMeSnapshot> Function(
    String aiId, {
    required AboutMeProfile profile,
    int? expectedRevision,
  })
  save;

  @override
  State<_AboutMeEditorSheet> createState() => _AboutMeEditorSheetState();
}

class _AboutMeEditorSheetState extends State<_AboutMeEditorSheet> {
  late final TextEditingController _addressTerm;
  late final TextEditingController _birthday;
  late final TextEditingController _likes;
  late final TextEditingController _taboos;
  late final TextEditingController _routine;
  late int _offsetMinutes;
  late List<AboutMeDay> _days;
  bool _saving = false;
  String? _error;
  final Map<String, String> _fieldErrors = {};

  @override
  void initState() {
    super.initState();
    final profile = widget.initial.profile;
    _addressTerm = TextEditingController(text: profile.addressTerm ?? '');
    _birthday = TextEditingController(text: profile.birthday ?? '');
    _likes = TextEditingController(text: profile.likes ?? '');
    _taboos = TextEditingController(text: profile.taboos ?? '');
    _routine = TextEditingController(text: profile.routine ?? '');
    _offsetMinutes = profile.timezoneOffsetMinutes;
    _days = List<AboutMeDay>.from(profile.importantDays);
  }

  @override
  void dispose() {
    _addressTerm.dispose();
    _birthday.dispose();
    _likes.dispose();
    _taboos.dispose();
    _routine.dispose();
    super.dispose();
  }

  static final RegExp _monthDay = RegExp(r'^\d{2}-\d{2}$');
  static final RegExp _fullDate = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  String? _validate() {
    _fieldErrors.clear();
    final birthday = _birthday.text.trim();
    if (birthday.isNotEmpty &&
        !_monthDay.hasMatch(birthday) &&
        !_fullDate.hasMatch(birthday)) {
      _fieldErrors['birthday'] = '生日格式为 MM-DD 或 YYYY-MM-DD';
    } else if (birthday.isNotEmpty &&
        _monthDay.hasMatch(birthday) &&
        !_validMonthDay(birthday)) {
      _fieldErrors['birthday'] = '生日月日不合法';
    }
    if (_days.any((day) => day.label.trim().isEmpty || !_validMonthDay(day.date))) {
      _fieldErrors['days'] = '每个重要日子都需要 1–40 字标题和合法的 MM-DD';
    }
    if (_addressTerm.text.trim().length > 30) {
      _fieldErrors['addressTerm'] = '称呼最多 30 字';
    }
    return _fieldErrors.isEmpty ? null : '请检查标红的字段';
  }

  static bool _validMonthDay(String value) {
    if (!_monthDay.hasMatch(value)) return false;
    final month = int.parse(value.substring(0, 2));
    final day = int.parse(value.substring(3, 5));
    return month >= 1 && month <= 12 && day >= 1 && day <= 31;
  }

  Future<void> _save() async {
    if (_saving) return;
    final error = _validate();
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final profile = AboutMeProfile(
      addressTerm: _nonEmpty(_addressTerm.text),
      birthday: _nonEmpty(_birthday.text),
      likes: _nonEmpty(_likes.text),
      taboos: _nonEmpty(_taboos.text),
      routine: _nonEmpty(_routine.text),
      importantDays: List<AboutMeDay>.unmodifiable(_days),
      timezoneOffsetMinutes: _offsetMinutes,
    );
    try {
      final saved = await widget.save(
        widget.aiAccountId,
        profile: profile,
        expectedRevision: widget.initial.revision,
      );
      if (!mounted) return;
      Navigator.of(context).pop((
        snapshot: saved,
        reason: '已保存关于我档案（修订 ${saved.revision}）。',
      ));
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败，档案未更改；请检查连接后重试。';
      });
    }
  }

  static String? _nonEmpty(String raw) {
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: EdgeInsets.only(
        left: JySpace.lg,
        right: JySpace.lg,
        top: JySpace.lg,
        bottom: MediaQuery.viewInsetsOf(context).bottom + JySpace.lg,
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              widget.aiDisplayName == null
                  ? '编辑关于我'
                  : '编辑关于我 · ${widget.aiDisplayName}',
              style: text.titleLarge?.copyWith(color: palette.text1),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              '这些内容只用于你和这位 AI 的相处；保存后生成一个新修订，可在历史里回滚。',
              style: text.bodySmall?.copyWith(color: palette.text3),
            ),
            const SizedBox(height: JySpace.md),
            TextField(
              key: const Key('about-me-address-term'),
              controller: _addressTerm,
              enabled: !_saving,
              maxLength: 30,
              decoration: InputDecoration(
                labelText: '称呼（她怎么叫你）',
                hintText: '例如：小宝',
                border: const OutlineInputBorder(),
                errorText: _fieldErrors['addressTerm'],
              ),
            ),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('about-me-birthday'),
              controller: _birthday,
              enabled: !_saving,
              maxLength: 10,
              decoration: InputDecoration(
                labelText: '生日（可选）',
                hintText: '06-15 或 1995-06-15',
                border: const OutlineInputBorder(),
                errorText: _fieldErrors['birthday'],
              ),
            ),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('about-me-likes'),
              controller: _likes,
              enabled: !_saving,
              maxLength: 500,
              maxLines: 2,
              decoration: const InputDecoration(
                labelText: '喜好',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('about-me-taboos'),
              controller: _taboos,
              enabled: !_saving,
              maxLength: 500,
              maxLines: 2,
              decoration: const InputDecoration(
                labelText: '禁忌/雷区（敏感，整体加密）',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: JySpace.sm),
            TextField(
              key: const Key('about-me-routine'),
              controller: _routine,
              enabled: !_saving,
              maxLength: 200,
              decoration: const InputDecoration(
                labelText: '作息',
                hintText: '例如：一般 23:00 后睡，早上 8 点起',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: JySpace.md),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '重要日子',
                    style: text.labelLarge?.copyWith(color: palette.text1),
                  ),
                ),
                TextButton.icon(
                  key: const Key('about-me-add-day'),
                  onPressed: _saving || _days.length >= 20
                      ? null
                      : () => setState(
                          () => _days.add(
                            const AboutMeDay(
                              label: '',
                              date: '01-01',
                              calendar: 'gregorian',
                              leapMonth: false,
                            ),
                          ),
                        ),
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text('添加'),
                ),
              ],
            ),
            if (_fieldErrors['days'] != null)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.xs),
                child: Text(
                  _fieldErrors['days']!,
                  key: const Key('about-me-days-error'),
                  style: text.bodySmall?.copyWith(color: palette.danger),
                ),
              ),
            for (var index = 0; index < _days.length; index++)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.sm),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 96,
                      child: TextFormField(
                        key: Key('about-me-day-date-$index'),
                        initialValue: _days[index].date,
                        enabled: !_saving,
                        decoration: const InputDecoration(
                          labelText: 'MM-DD',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        onChanged: (value) => _days[index] = AboutMeDay(
                          label: _days[index].label,
                          date: value.trim(),
                          calendar: _days[index].calendar,
                          leapMonth: _days[index].leapMonth,
                        ),
                      ),
                    ),
                    const SizedBox(width: JySpace.sm),
                    Expanded(
                      child: TextFormField(
                        key: Key('about-me-day-label-$index'),
                        initialValue: _days[index].label,
                        enabled: !_saving,
                        maxLength: 40,
                        decoration: const InputDecoration(
                          labelText: '标题',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        onChanged: (value) => _days[index] = AboutMeDay(
                          label: value.trim(),
                          date: _days[index].date,
                          calendar: _days[index].calendar,
                          leapMonth: _days[index].leapMonth,
                        ),
                      ),
                    ),
                    const SizedBox(width: JySpace.xs),
                    Column(
                      children: [
                        DropdownButton<String>(
                          key: Key('about-me-day-calendar-$index'),
                          value: _days[index].calendar,
                          onChanged: _saving
                              ? null
                              : (value) => setState(() {
                                  final calendar = value ?? 'gregorian';
                                  _days[index] = AboutMeDay(
                                    label: _days[index].label,
                                    date: _days[index].date,
                                    calendar: calendar,
                                    leapMonth: calendar == 'lunar'
                                        ? _days[index].leapMonth
                                        : false,
                                  );
                                }),
                          items: const [
                            DropdownMenuItem(
                              value: 'gregorian',
                              child: Text('公历'),
                            ),
                            DropdownMenuItem(
                              value: 'lunar',
                              child: Text('农历'),
                            ),
                          ],
                        ),
                        if (_days[index].calendar == 'lunar')
                          Row(
                            children: [
                              Checkbox(
                                key: Key('about-me-day-leap-$index'),
                                value: _days[index].leapMonth,
                                onChanged: _saving
                                    ? null
                                    : (value) => setState(() {
                                        _days[index] = AboutMeDay(
                                          label: _days[index].label,
                                          date: _days[index].date,
                                          calendar: 'lunar',
                                          leapMonth: value ?? false,
                                        );
                                      }),
                              ),
                              Text(
                                '闰月',
                                style: text.bodySmall,
                              ),
                            ],
                          ),
                        TextButton(
                          key: Key('about-me-day-remove-$index'),
                          onPressed: _saving
                              ? null
                              : () => setState(() => _days.removeAt(index)),
                          child: const Text('删除'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            const SizedBox(height: JySpace.sm),
            Text(
              '时区偏移：${_AboutMeScreenState._offsetLabel(_offsetMinutes)}'
              '（重要日子与提醒按此时区换算；本机时区由系统提供）',
              key: const Key('about-me-editor-offset'),
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: Text(
                  _error!,
                  key: const Key('about-me-editor-error'),
                  style: text.bodyMedium?.copyWith(color: palette.danger),
                ),
              ),
            const SizedBox(height: JySpace.md),
            FilledButton(
              key: const Key('about-me-save'),
              onPressed: _saving ? null : _save,
              child: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('保存档案'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 历史与回滚面板：只展示字段名与时间；回滚需要显式确认。
class _AboutMeHistoryPanel extends StatelessWidget {
  const _AboutMeHistoryPanel({required this.items, required this.onRollback});

  final List<AboutMeHistoryItem> items;
  final Future<AboutMeSnapshot> Function(int revision) onRollback;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.all(JySpace.lg),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '档案修改历史',
            style: text.titleLarge?.copyWith(color: palette.text1),
          ),
          const SizedBox(height: JySpace.xs),
          Text(
            '每次保存或 AI 提议通过都会留下一个修订；回滚会生成新修订，历史不删除。',
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
          const SizedBox(height: JySpace.md),
          Flexible(
            child: items.isEmpty
                ? Text(
                    '还没有修改记录。',
                    key: const Key('about-me-history-empty'),
                    style: text.bodyMedium?.copyWith(color: palette.text3),
                  )
                : ListView.separated(
                    shrinkWrap: true,
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final item = items[index];
                      final fields = item.fields
                          .map((field) => aboutMeFieldLabels[field] ?? field)
                          .join('、');
                      return ListTile(
                        key: Key('about-me-history-item-${item.revision}'),
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          '修订 ${item.revision} · ${_actorLabel(item.actor)}',
                          style: text.titleSmall?.copyWith(color: palette.text1),
                        ),
                        subtitle: Text(
                          '${formatCompanionMoment(item.createdAt)}'
                          '${fields.isEmpty ? '' : ' · $fields'}'
                          '${item.reason == null ? '' : ' · ${item.reason}'}',
                          style: text.bodySmall?.copyWith(color: palette.text3),
                        ),
                        trailing: TextButton(
                          key: Key('about-me-rollback-${item.revision}'),
                          onPressed: () async {
                            final confirmed = await showDialog<bool>(
                              context: context,
                              builder: (dialogContext) => AlertDialog(
                                key: const Key('about-me-rollback-dialog'),
                                title: Text('回滚到修订 ${item.revision}？'),
                                content: const Text(
                                  '会以该修订的快照生成一个新修订；之后的修改仍需重新做。',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(dialogContext, false),
                                    child: const Text('取消'),
                                  ),
                                  FilledButton(
                                    key: const Key('about-me-rollback-confirm'),
                                    onPressed: () =>
                                        Navigator.pop(dialogContext, true),
                                    child: const Text('确认回滚'),
                                  ),
                                ],
                              ),
                            );
                            if (confirmed != true || !context.mounted) return;
                            try {
                              final snapshot = await onRollback(item.revision);
                              if (context.mounted) {
                                Navigator.pop(context, snapshot);
                              }
                            } catch (_) {
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('回滚失败，档案未更改。')),
                                );
                              }
                            }
                          },
                          child: const Text('回滚'),
                        ),
                      );
                    },
                  ),
          ),
          const SizedBox(height: JySpace.md),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const Key('about-me-history-close'),
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ),
        ],
      ),
    );
  }

  static String _actorLabel(String actor) => switch (actor) {
    'owner' => '你',
    'ai_proposal' => '她的提议',
    'rollback' => '回滚',
    _ => actor,
  };
}