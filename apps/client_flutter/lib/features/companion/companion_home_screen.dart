import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../data/offline_sticky_repository.dart';
import '../../net/companion_api.dart';
import '../../net/own_ai_api.dart';
import '../../net/owner_history_backfill_api.dart';
import '../../net/owner_memory_library_api.dart';
import '../../net/owner_meme_api.dart';
import '../../net/owner_visibility_api.dart';
import '../../net/sticky_api.dart';
import '../../ui/ui.dart';
import '../sticky/sticky_notes_screen.dart';
import 'about_me_screen.dart';
import 'agent_schedules_screen.dart';
import 'companion_common.dart';
import 'diary_screen.dart';
import 'history_backfill_screen.dart';
import 'memory_library_screen.dart';
import 'owner_meme_screen.dart';
import 'proposal_inbox_screen.dart';
import 'schedule_screen.dart';
import 'visibility_screen.dart';

/// 记忆与陪伴入口页：选择要查看的 AI，再进入四个子页面。
///
/// 所有数据都经过 [CompanionApi] 严格解析宿主回执；Android 上同一 API 带本机
/// 加密只读缓存，离线时可看上次读取的档案/日记/日程/待决事项。
class CompanionHomeScreen extends StatefulWidget {
  const CompanionHomeScreen({
    super.key,
    this.api,
    this.loadOwnedAi,
    this.stickyRepositoryFor,
    this.stickyActionsFor,
    this.stickySessionActive,
    this.sessionContext,
    this.sessionChanges,
    this.onOpenModelAccess,
    this.onOpenAiSettings,
  });

  final CompanionApi? api;
  final Future<List<OwnedAiAccount>> Function()? loadOwnedAi;

  /// Account/AI-scoped encrypted board, available offline when the runtime
  /// restored `ownAiAccounts`. Only canonical own-AI entries are exposed.
  final OfflineStickyRepository? Function(String aiAccountId)?
  stickyRepositoryFor;
  final StickyActions? Function(String aiAccountId)? stickyActionsFor;

  /// Explicit lock/account/AI predicate used by the CR-12 target-board route.
  final bool Function(String aiAccountId)? stickySessionActive;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  /// Opens the guarded 模型接入 route, forwarded to [DiaryScreen] and used by
  /// the gaps note. Null keeps those surfaces text-only (no dead button).
  final VoidCallback? onOpenModelAccess;

  /// Opens the AI configuration of [aiAccountId], where 「自动记忆」 lives.
  /// Null keeps the memory library's unauthorized state text-only.
  final void Function(String aiAccountId)? onOpenAiSettings;

  @override
  State<CompanionHomeScreen> createState() => _CompanionHomeScreenState();
}

class _CompanionHomeScreenState extends State<CompanionHomeScreen> {
  List<OwnedAiAccount>? _ais;
  String? _selectedAiId;
  bool _loading = false;
  bool _failed = false;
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
  void didUpdateWidget(CompanionHomeScreen oldWidget) {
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
      _ais = null;
      _selectedAiId = null;
      _loading = false;
      _failed = false;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  Future<void> _load() async {
    final load = widget.loadOwnedAi;
    if (load == null || !mounted || _loading || !_sessionMatches) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final ais = await load();
      final active = [
        for (final ai in ais)
          if (!ai.disabled) ai,
      ];
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _ais = List<OwnedAiAccount>.unmodifiable(active);
        if (_selectedAiId == null ||
            !active.any((ai) => ai.accountId == _selectedAiId)) {
          _selectedAiId = active.isEmpty ? null : active.first.accountId;
        }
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

  OwnedAiAccount? get _selectedAi {
    final ais = _ais;
    final id = _selectedAiId;
    if (ais == null || id == null) return null;
    for (final ai in ais) {
      if (ai.accountId == id) return ai;
    }
    return null;
  }

  void _open(Widget Function(CompanionApi api, OwnedAiAccount ai) build) {
    final api = widget.api;
    final ai = _selectedAi;
    if (api == null || ai == null || !_sessionMatches) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => build(api, ai),
      ),
    );
  }

  void _openSticky(OwnedAiAccount ai) {
    final repository = widget.stickyRepositoryFor?.call(ai.accountId);
    bool active() => widget.stickySessionActive?.call(ai.accountId) ?? true;
    if (repository == null || !_sessionMatches || !active()) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => JySessionDismiss(
          active: active,
          changes: widget.sessionChanges,
          child: StickyNotesScreen(
            repository: repository,
            actions: widget.stickyActionsFor?.call(ai.accountId),
            aiAccountId: ai.accountId,
            aiDisplayName: ai.displayName,
            sessionContext: widget.sessionContext,
            sessionChanges: widget.sessionChanges,
            sessionActive: active,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.api != null || widget.loadOwnedAi != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('记忆与陪伴'),
        actions: [
          IconButton(
            key: const Key('companion-refresh'),
            tooltip: '刷新 AI 列表',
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
    panelKey: const Key('companion-session-invalid'),
    icon: Icons.lock_outline_rounded,
    title: '记忆与陪伴已清除',
    detail: '登录、锁定或账号已变化；内容已清除，请重新打开页面。',
  );

  Widget _body(BuildContext context, bool bound) {
    if (_loading && _ais == null) {
      return Center(
        key: const ValueKey('companion-loading'),
        child: const Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取你的 AI'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('companion-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '记忆与陪伴需要接入宿主连接；离线时不编辑、不推断。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('companion-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取你的 AI',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('companion-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final ais = _ais ?? const <OwnedAiAccount>[];
    final ai = _selectedAi;
    final stickyRepository = ai == null
        ? null
        : widget.stickyRepositoryFor?.call(ai.accountId);
    final text = Theme.of(context).textTheme;
    final onlineCompanion = widget.api != null;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          const CompanionHint(
            '她记得你、写下自己的日记、记得你们的约定，并把需要你决定的事集中到收件箱。'
            '所有正文在宿主加密存储；日记正文需要她同意分享后才能看。',
          ),
          if (ais.isEmpty)
            CompanionStatusPanel(
              panelKey: const Key('companion-no-ai'),
              icon: Icons.smart_toy_outlined,
              title: '还没有自己的 AI',
              detail: '先在「AI 运行配置」里创建一个 AI，再回来查看记忆与陪伴。',
            )
          else ...[
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.md),
              child: ai == null
                  ? const SizedBox.shrink()
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '查看哪一位 AI',
                          style: text.labelMedium?.copyWith(
                            color: JyPalette.of(context).text3,
                          ),
                        ),
                        const SizedBox(height: JySpace.xs),
                        DropdownButtonFormField<String>(
                          key: const Key('companion-ai-selector'),
                          initialValue: ai.accountId,
                          decoration: const InputDecoration(
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                          items: [
                            for (final row in ais)
                              DropdownMenuItem(
                                key: Key(
                                  'companion-ai-option-${row.accountId}',
                                ),
                                value: row.accountId,
                                child: Text(row.displayName),
                              ),
                          ],
                          onChanged: (value) =>
                              setState(() => _selectedAiId = value),
                        ),
                      ],
                    ),
            ),
            if (ai != null) ...[
              if (!onlineCompanion)
                const CompanionHint(
                  '当前离线：只可打开本机加密的便利贴缓存；'
                  '关于我、日记、约定和收件箱需要连接宿主。',
                ),
              if (onlineCompanion) ...[
              _EntryTile(
                entryKey: const Key('open-about-me'),
                icon: Icons.badge_outlined,
                title: '关于我',
                subtitle: '她怎么称呼你、你的喜好与禁忌、重要日子',
                onTap: () => _open(
                  (api, ai) => AboutMeScreen(
                    api: api,
                    aiAccountId: ai.accountId,
                    aiDisplayName: ai.displayName,
                    sessionContext: widget.sessionContext,
                    sessionChanges: widget.sessionChanges,
                  ),
                ),
              ),
              _EntryTile(
                entryKey: const Key('open-memory-library'),
                icon: Icons.library_books_outlined,
                title: '记忆库',
                subtitle: '只读：上下文用量、健康度、长期记忆与情景摘要',
                onTap: () => _open(
                  (api, ai) => MemoryLibraryScreen(
                    api: OwnerMemoryLibraryApi(api.connection),
                    aiAccountId: ai.accountId,
                    aiDisplayName: ai.displayName,
                    sessionContext: widget.sessionContext,
                    sessionChanges: widget.sessionChanges,
                    onOpenAutoMemory: widget.onOpenAiSettings == null
                        ? null
                        : () => widget.onOpenAiSettings!(ai.accountId),
                  ),
                ),
              ),
              _EntryTile(
                entryKey: const Key('open-owner-meme'),
                icon: Icons.emoji_emotions_outlined,
                title: '梗库',
                subtitle: '默认关、每 AI 独立；仅本机处理，远程服务默认关闭',
                onTap: () => _open(
                  (api, ai) => OwnerMemeScreen(
                    api: OwnerMemeApi(api.connection),
                    aiAccountId: ai.accountId,
                    aiDisplayName: ai.displayName,
                    sessionContext: widget.sessionContext,
                    sessionChanges: widget.sessionChanges,
                  ),
                ),
              ),
              _EntryTile(
                entryKey: const Key('open-visibility'),
                icon: Icons.visibility_outlined,
                title: '可见性与健康',
                subtitle: '只读：生效授权、门槛原因与字节口径用量',
                onTap: () => _open(
                  (api, ai) => VisibilityScreen(
                    api: OwnerVisibilityApi(api.connection),
                    aiAccountId: ai.accountId,
                    aiDisplayName: ai.displayName,
                    sessionContext: widget.sessionContext,
                    sessionChanges: widget.sessionChanges,
                  ),
                ),
              ),
              _EntryTile(
                entryKey: const Key('open-agent-schedules'),
                icon: Icons.schedule_outlined,
                title: 'Agent 定时任务',
                subtitle: '查看计划、下次执行与最近结果；可暂停或恢复',
                onTap: () => _open(
                  (api, ai) => AgentSchedulesScreen(
                    api: AgentSchedulesApi(api.connection),
                    aiAccountId: ai.accountId,
                    aiDisplayName: ai.displayName,
                    sessionContext: widget.sessionContext,
                    sessionChanges: widget.sessionChanges,
                  ),
                ),
              ),
              _EntryTile(
                entryKey: const Key('open-diary'),
                icon: Icons.auto_stories_outlined,
                title: 'AI 日记',
                subtitle: '她每天写下的感受；正文需她同意分享',
                onTap: () => _open(
                  (api, ai) => DiaryScreen(
                    api: api,
                    aiAccountId: ai.accountId,
                    aiDisplayName: ai.displayName,
                    sessionContext: widget.sessionContext,
                    sessionChanges: widget.sessionChanges,
                    onOpenModelAccess: widget.onOpenModelAccess,
                  ),
                ),
              ),
              _EntryTile(
                entryKey: const Key('open-schedule'),
                icon: Icons.event_available_outlined,
                title: '约定日程',
                subtitle: '你们的约定、候选与提醒；以宿主日程为准',
                onTap: () => _open(
                  (api, ai) => ScheduleScreen(
                    api: api,
                    aiAccountId: ai.accountId,
                    aiDisplayName: ai.displayName,
                    sessionContext: widget.sessionContext,
                    sessionChanges: widget.sessionChanges,
                  ),
                ),
              ),
              _EntryTile(
                entryKey: const Key('open-history-backfill'),
                icon: Icons.history_outlined,
                title: '历史回填',
                subtitle: '一次性授权旧对话范围；默认不回填，执行即用尽',
                onTap: () => _open(
                  (api, ai) => HistoryBackfillScreen(
                    api: OwnerHistoryBackfillApi(api.connection),
                    aiAccountId: ai.accountId,
                    aiDisplayName: ai.displayName,
                    sessionContext: widget.sessionContext,
                    sessionChanges: widget.sessionChanges,
                  ),
                ),
              ),
              _EntryTile(
                entryKey: const Key('open-proposal-inbox'),
                icon: Icons.inbox_outlined,
                title: '提议收件箱',
                subtitle: '档案提议、日记分享、约定候选，都等你决定',
                onTap: () => _open(
                  (api, ai) => ProposalInboxScreen(
                    api: api,
                    aiAccountId: ai.accountId,
                    aiDisplayName: ai.displayName,
                    sessionContext: widget.sessionContext,
                    sessionChanges: widget.sessionChanges,
                  ),
                ),
              ),
              ],
              if (stickyRepository != null)
                _EntryTile(
                  entryKey: const Key('open-sticky-notes'),
                  icon: Icons.sticky_note_2_outlined,
                  title: '便利贴',
                  subtitle: '已确认的待办、承诺、链接与想法；离线可读，清空可待同步',
                  onTap: () => _openSticky(ai),
                ),
            ],
          ],
          const SizedBox(height: JySpace.md),
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '本片已接通：关于我、日记数据与分享审批、约定与提醒位点、'
                    '统一收件箱与已确认便利贴目标板。'
                    '日记正文由 B0 预算模型生成：在「模型接入」配置文本绑定与预算后即可自动写。'
                    '尚未接入：模型抽取约定、系统通知推送、人格 P0 与 pending 记忆的收件箱登记。',
                    key: const Key('companion-gaps'),
                    style: text.bodySmall?.copyWith(
                      color: JyPalette.of(context).text3,
                    ),
                  ),
                  if (widget.onOpenModelAccess != null)
                    TextButton(
                      key: const Key('companion-open-model-access'),
                      onPressed: widget.onOpenModelAccess,
                      child: const Text('去配置模型与预算'),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: JySpace.xxl),
        ],
      ),
    );
  }
}

class _EntryTile extends StatelessWidget {
  const _EntryTile({
    required this.entryKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final Key entryKey;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.md),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: JySlab(
            child: ListTile(
              key: entryKey,
              contentPadding: EdgeInsets.zero,
              leading: JyIconTile(icon: icon),
              title: Text(title),
              subtitle: Text(subtitle),
              trailing: const Icon(Icons.chevron_right),
              onTap: onTap,
            ),
          ),
        ),
      ),
    );
  }
}