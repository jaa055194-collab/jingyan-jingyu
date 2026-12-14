import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/companion_api.dart';
import '../../net/host_connection.dart';
import '../../net/owner_diary_material_api.dart';
import '../../ui/ui.dart';
import '../moments/generated_image_view.dart';
import 'companion_common.dart';
import 'diary_material_section.dart';

/// FR-52「AI 日记」页面。
///
/// 日记默认只有她自己可见；owner 能看到"有这一天、她写了没写"，正文必须
/// 等她通过收件箱同意分享。没有配置模型 writer 时宿主返回 modelUnavailable，
/// 页面如实提示而不是伪造一篇日记。
class DiaryScreen extends StatefulWidget {
  const DiaryScreen({
    super.key,
    this.api,
    this.aiAccountId,
    this.aiDisplayName,
    this.loadIllustration,
    this.sessionContext,
    this.sessionChanges,
    this.onOpenModelAccess,
  });

  final CompanionApi? api;
  final String? aiAccountId;
  final String? aiDisplayName;
  final Future<Uint8List> Function(String generationId)? loadIllustration;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  /// Opens the guarded 模型接入 route. Null (callers without a ShellViewModel)
  /// keeps the modelUnavailable notice as honest text without an action.
  final VoidCallback? onOpenModelAccess;

  @override
  State<DiaryScreen> createState() => _DiaryScreenState();
}

class _DiaryScreenState extends State<DiaryScreen> {
  List<DiaryEntry>? _entries;
  bool _loading = false;
  bool _failed = false;
  bool _fromCache = false;
  DateTime? _cachedAt;
  String? _notice;
  /// True only for the modelUnavailable notice, which may gain the
  /// 「去配置模型与预算」action when [DiaryScreen.onOpenModelAccess] is set.
  bool _modelUnavailableNotice = false;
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
  void didUpdateWidget(DiaryScreen oldWidget) {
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
      _entries = null;
      _loading = false;
      _failed = false;
      _notice = null;
      _modelUnavailableNotice = false;
    });
  }

  void _onSessionChanged() {
    if (mounted && !_sessionMatches) _invalidateSession();
  }

  Future<void> _load() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null ||
        aiId == null ||
        !mounted ||
        _loading ||
        !_sessionMatches) {
      return;
    }
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final entries = await api.diary(aiId);
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _entries = entries;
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

  Future<void> _generateToday() async {
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null ||
        aiId == null ||
        _busy ||
        _fromCache ||
        !_sessionMatches) {
      return;
    }
    setState(() {
      _busy = true;
      _notice = null;
      _modelUnavailableNotice = false;
    });
    try {
      final result = await api.generateDiary(
        aiId,
        utcOffsetMinutes: DateTime.now().timeZoneOffset.inMinutes,
      );
      if (!mounted || !_sessionMatches) return;
      setState(() {
        _notice = result.duplicate
            ? '宿主确认这一天的日记已经写过，未重复生成。'
            : result.entry.skipped
            ? '这一天没有可写的素材，宿主已记录跳过原因（${_skipLabel(result.entry.skippedReason)}）。'
            : '宿主已写好 ${result.entry.day} 的日记；她会在提议收件箱里问你要不要看。';
      });
      await _load();
    } catch (error) {
      if (!mounted || !_sessionMatches) return;
      final failure = error is HostRequestException ? error.failure : null;
      setState(() {
        _modelUnavailableNotice = failure?.code == FailureCode.modelUnavailable;
        _notice = _modelUnavailableNotice
            ? '宿主还没有可用的日记模型（B0 预算层），所以今天不会生成日记；不会用模板伪造。'
            : '生成失败，宿主没有写日记；请稍后手动重试。';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<Uint8List> _loadIllustration(String generationId) async {
    final injected = widget.loadIllustration;
    if (injected != null) return injected(generationId);
    final api = widget.api;
    final aiId = widget.aiAccountId;
    if (api == null || aiId == null) throw StateError('diary api unavailable');
    return (await api.readDiaryIllustration(aiId, generationId)).bytes;
  }

  @override
  Widget build(BuildContext context) {
    final bound = widget.api != null && widget.aiAccountId != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.aiDisplayName == null
              ? 'AI 日记'
              : '她的日记 · ${widget.aiDisplayName}',
        ),
        actions: [
          IconButton(
            key: const Key('diary-refresh'),
            tooltip: '刷新日记',
            onPressed: _loading || !bound || !_sessionMatches ? null : _load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      floatingActionButton: bound && _sessionMatches
          ? FloatingActionButton.extended(
              key: const Key('diary-generate'),
              onPressed: _busy || _fromCache || _loading
                  ? null
                  : _generateToday,
              icon: const Icon(Icons.edit_note_rounded),
              label: const Text('让她写今天的日记'),
            )
          : null,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: JySpace.md),
          child: _sessionMatches
              ? _body(context, bound)
              : _sessionInvalidBody(),
        ),
      ),
    );
  }

  Widget _sessionInvalidBody() => CompanionStatusPanel(
    panelKey: const Key('diary-session-invalid'),
    icon: Icons.lock_outline_rounded,
    title: '日记已清除',
    detail: '登录、锁定或账号已变化；日记信息已清除，请重新打开页面。',
  );

  Widget _body(BuildContext context, bool bound) {
    if (_loading) {
      return Center(
        key: const ValueKey('diary-loading'),
        child: const Padding(
          padding: EdgeInsets.all(JySpace.xl),
          child: JyBusyIndicator(label: '正在读取她的日记'),
        ),
      );
    }
    if (!bound) {
      return CompanionStatusPanel(
        panelKey: const Key('diary-unbound'),
        tone: StatusTone.offline,
        icon: Icons.link_off_rounded,
        title: '还没有连接宿主',
        detail: '日记只保存在宿主；离线时只能看到本机上次读取的缓存。',
      );
    }
    if (_failed) {
      return CompanionStatusPanel(
        panelKey: const Key('diary-failed'),
        tone: StatusTone.error,
        icon: Icons.cloud_off_rounded,
        title: '没能读取日记',
        detail: '读取失败，请稍后手动重试；不会自动重试。',
        action: FilledButton.tonal(
          key: const Key('diary-retry'),
          onPressed: _load,
          child: const Text('手动重试'),
        ),
      );
    }
    final entries = _entries ?? const <DiaryEntry>[];
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          if (_fromCache) CompanionOfflineBanner(cachedAt: _cachedAt),
          const CompanionHint(
            '日记是她自己的感受，默认只对她自己可见；正文需要她在提议收件箱里同意后才能看到。'
            '当天没有对话也没有生活事件时会跳过并记录原因，开机最多补 1 天。',
          ),
          if (!_fromCache && widget.api != null && widget.aiAccountId != null)
            DiaryMaterialSection(
              api: OwnerDiaryMaterialApi(widget.api!.connection),
              aiAccountId: widget.aiAccountId!,
              isCurrent: () => _sessionMatches,
              canContactHost: () => !_fromCache,
            ),
          if (_notice != null)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: JySlab(
                key: const Key('diary-notice'),
                tone: JyTone.raised,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _notice!,
                      style: text.bodyMedium?.copyWith(color: palette.text2),
                    ),
                    if (_modelUnavailableNotice &&
                        widget.onOpenModelAccess != null)
                      Padding(
                        padding: const EdgeInsets.only(top: JySpace.xs),
                        child: TextButton(
                          key: const Key('diary-open-model-access'),
                          onPressed: widget.onOpenModelAccess,
                          child: const Text('去配置模型与预算'),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          if (entries.isEmpty)
            CompanionStatusPanel(
              panelKey: const Key('diary-empty'),
              icon: Icons.auto_stories_outlined,
              title: '还没有日记',
              detail: _fromCache
                  ? '本机缓存里还没有她的日记。'
                  : '她还没有写过日记；等今天 23:30 后或手动让她写一篇。',
            )
          else
            for (final entry in entries)
              Padding(
                padding: const EdgeInsets.only(bottom: JySpace.md),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: _DiaryCard(
                      entry: entry,
                      loadIllustration: _loadIllustration,
                    ),
                  ),
                ),
              ),
          const SizedBox(height: JySpace.xxl),
        ],
      ),
    );
  }

  static String _skipLabel(String? reason) => switch (reason) {
    'no_material' => '当天没有素材',
    'budget_exhausted' => '用量额度不足',
    'model_unavailable' => '模型不可用',
    'invalid_generation' => '生成结果不符合格式',
    'generation_error' => '生成临时失败',
    _ => '未说明',
  };
}

class _DiaryCard extends StatelessWidget {
  const _DiaryCard({required this.entry, required this.loadIllustration});

  final DiaryEntry entry;
  final Future<Uint8List> Function(String generationId) loadIllustration;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final content = entry.content;
    return JySlab(
      key: Key('diary-card-${entry.day}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                entry.day,
                style: text.titleMedium?.copyWith(
                  color: palette.text1,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
              const Spacer(),
              if (entry.generated && entry.generatedLabel != null)
                Padding(
                  padding: const EdgeInsets.only(right: JySpace.xs),
                  child: _DiaryPill(
                    key: Key('diary-generated-${entry.day}'),
                    label: entry.generatedLabel!,
                  ),
                ),
              _DiaryPill(
                label: entry.skipped
                    ? '跳过'
                    : entry.visible
                    ? '她同意给你看'
                    : '私密',
              ),
            ],
          ),
          if (entry.skipped)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                '这一天没有写：${_skipLabel(entry.skippedReason)}。',
                key: Key('diary-skipped-${entry.day}'),
                style: text.bodyMedium?.copyWith(color: palette.text2),
              ),
            )
          else if (content != null)
            Padding(
              padding: const EdgeInsets.only(top: JySpace.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    content,
                    key: Key('diary-content-${entry.day}'),
                    style: text.bodyMedium?.copyWith(color: palette.text1),
                  ),
                  if (entry.visible &&
                      entry.attachmentId != null &&
                      entry.generationId != null) ...[
                    const SizedBox(height: JySpace.sm),
                    Ac12GeneratedImage(
                      boxKey: Key('diary-image-box-${entry.day}'),
                      loadingKey: Key('diary-image-loading-${entry.day}'),
                      imageKey: Key('diary-illustration-${entry.day}'),
                      errorKey: Key('diary-image-error-${entry.day}'),
                      identity: entry.generationId,
                      semanticLabel: '宿主生成的日记插画',
                      load: () => loadIllustration(entry.generationId!),
                    ),
                    const SizedBox(height: JySpace.xs),
                    Text(
                      '宿主生成插画，不是真实照片。',
                      style: text.bodySmall?.copyWith(color: palette.text3),
                    ),
                  ],
                ],
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                entry.sharePending
                    ? '她写完了一篇日记，正在提议收件箱里问你要不要看。'
                    : '这一天的正文仍只对她自己可见。',
                key: Key('diary-private-${entry.day}'),
                style: text.bodyMedium?.copyWith(color: palette.text3),
              ),
            ),
        ],
      ),
    );
  }

  static String _skipLabel(String? reason) => switch (reason) {
    'no_material' => '没有可写的素材',
    'budget_exhausted' => '用量额度不足',
    'model_unavailable' => '模型不可用',
    'invalid_generation' => '生成结果不符合格式',
    'generation_error' => '生成临时失败',
    _ => '未说明',
  };
}

class _DiaryPill extends StatelessWidget {
  const _DiaryPill({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.sm,
        vertical: JySpace.xs,
      ),
      decoration: BoxDecoration(
        color: palette.emberSoft,
        borderRadius: BorderRadius.circular(JyRadius.sm),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: palette.onEmberSoft),
      ),
    );
  }
}
