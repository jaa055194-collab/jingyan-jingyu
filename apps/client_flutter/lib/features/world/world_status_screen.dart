import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/host_connection.dart';
import '../../net/world_api.dart';
import '../../ui/ui.dart';
import 'public_vrm_panel.dart';
import 'public_vrm_service.dart';
import 'world_pill.dart';

/// Honest, read-only status of one host world. No 3D rendering, no model bytes,
/// no paths and no secrets are shown; every section is reported independently.
enum WorldReadStatus { present, missing, denied, unknown, unconfigured }

class WorldSection {
  const WorldSection(this.title, this.status, this.lines);

  final String title;
  final WorldReadStatus status;
  final List<String> lines;
}

class WorldStatusSnapshot {
  const WorldStatusSnapshot(this.spaceId, this.sections);

  final String spaceId;
  final List<WorldSection> sections;
}

/// Read-only "世界状态" screen.
///
/// Layout and presence are queried for the space id the developer enters; no
/// default space is invented. Avatars are fetched independently of the space.
/// A failed/malformed section is reported as missing/denied/unknown without
/// leaking transport details and without blocking the other sections.
///
/// v3 layout: the explanation and the query stay together as one clear
/// read-only tool group; each section is an open block under a hairline with
/// its own status capsule (colour plus the status word). Reading shows only
/// the real progress; switching results does not replay an entrance.
class WorldStatusScreen extends StatefulWidget {
  const WorldStatusScreen({
    super.key,
    this.initialSpaceId = '',
    this.load,
    this.title = '世界状态',
    this.publicVrmService,
  });

  final String initialSpaceId;
  final Future<WorldStatusSnapshot> Function(String spaceId)? load;
  final String title;

  /// When provided, opens the account-level public-VRM manager from the app bar.
  final PublicVrmService? publicVrmService;

  /// Sequential GET-only projection. Each section fails independently.
  static Future<WorldStatusSnapshot> loadFrom(
    WorldApi api,
    String spaceId,
  ) async {
    final id = spaceId.trim();
    final sections = <WorldSection>[];
    if (id.isEmpty) {
      sections.add(
        const WorldSection('世界布局', WorldReadStatus.unconfigured, [
          '未指定空间标识；世界布局按空间查询，不做默认推断',
        ]),
      );
      sections.add(
        const WorldSection('在场', WorldReadStatus.unconfigured, [
          '未指定空间标识；不展示任何在场推断',
        ]),
      );
    } else {
      try {
        final layout = await api.layout(id);
        sections.add(
          WorldSection('世界布局', WorldReadStatus.present, [
            '空间：${layout.spaceId} · 版本 ${layout.version}',
            '风格：${layout.style}',
            if (layout.mainColor != null) '主色：${layout.mainColor}',
            '房间 ${layout.rooms.length} 个',
            for (final room in layout.rooms)
              '· ${room.name}（${room.furniture.length} 件家具）',
            '更新：${layout.updatedAt.toIso8601String()}',
          ]),
        );
      } catch (error) {
        sections.add(_errorSection('世界布局', error));
      }
      try {
        final presence = await api.presence(id);
        sections.add(
          WorldSection('在场', WorldReadStatus.present, [
            if (presence.isEmpty) '当前没有在场记录',
            for (final record in presence.take(20))
              '${record.residentId} · ${_motionLabel(record.motion)} · '
                  '(${record.x.toStringAsFixed(1)}, '
                  '${record.y.toStringAsFixed(1)}, '
                  '${record.z.toStringAsFixed(1)})',
            if (presence.length > 20) '…共 ${presence.length} 条',
          ]),
        );
      } catch (error) {
        sections.add(_errorSection('在场', error));
      }
    }
    try {
      final avatars = await api.avatars();
      sections.add(
        WorldSection('形象', WorldReadStatus.present, [
          if (avatars.isEmpty) '当前账号没有已注册形象',
          for (final avatar in avatars.take(20))
            '${avatar.avatarId} · ${avatar.kind} · ${avatar.modelId} · '
                'rev ${avatar.profileRev} · owner ${avatar.ownerId}',
          if (avatars.length > 20) '…共 ${avatars.length} 条',
        ]),
      );
    } catch (error) {
      sections.add(_errorSection('形象', error));
    }
    return WorldStatusSnapshot(id, sections);
  }

  static WorldSection _errorSection(String title, Object error) {
    if (error is HostRequestException) {
      final code = error.failure.code;
      if (code == FailureCode.notFound) {
        return WorldSection(title, WorldReadStatus.missing, ['未找到（可能不存在或不可见）']);
      }
      if (code == FailureCode.forbidden ||
          code == FailureCode.unauthenticated) {
        return WorldSection(title, WorldReadStatus.denied, ['未认证或无权限']);
      }
    }
    return WorldSection(title, WorldReadStatus.unknown, ['读取失败或结果未知；不会自动重试']);
  }

  static String _motionLabel(String motion) => switch (motion) {
    'idle' => '静止',
    'walk' => '行走',
    'sit' => '坐下',
    'wave' => '挥手',
    _ => motion,
  };

  @override
  State<WorldStatusScreen> createState() => _WorldStatusScreenState();
}

class _WorldStatusScreenState extends State<WorldStatusScreen> {
  late final TextEditingController _space;
  WorldStatusSnapshot? _snapshot;
  bool _loading = true;
  bool _unknown = false;

  @override
  void initState() {
    super.initState();
    _space = TextEditingController(text: widget.initialSpaceId);
    _space.addListener(_onSpaceChanged);
    _load();
  }

  void _onSpaceChanged() {
    // Display-only rebuild so the empty/unconfigured hint tracks the field.
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _space.removeListener(_onSpaceChanged);
    _space.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final load = widget.load;
    if (load == null) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _unknown = true;
      });
      return;
    }
    if (mounted) {
      setState(() {
        _loading = true;
        _unknown = false;
      });
    }
    try {
      final snapshot = await load(_space.text.trim());
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _loading = false;
        _unknown = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _snapshot = null;
        _loading = false;
        _unknown = true;
      });
    }
  }

  double _pagePad(BuildContext context) =>
      MediaQuery.sizeOf(context).width < 720
      ? JySpace.pageNarrow
      : JySpace.pageWide;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final WorldStatusSnapshot? snapshot = _snapshot;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          if (widget.publicVrmService != null)
            IconButton(
              tooltip: '公开 VRM（好友可见）',
              icon: const Icon(Icons.public),
              onPressed: () {
                Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => PublicVrmPanel(service: widget.publicVrmService!),
                ));
              },
            ),
        ],
      ),
      body: SafeArea(
        // Top-aligned, full-height scroll area: a short page starts right
        // under the app bar instead of floating in the middle of the body.
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            // A plain scroll view: every section is built, so the honest
            // per-section status stays findable on any viewport (the page is
            // still a normal scrollable page).
            child: SingleChildScrollView(
              key: const Key('world-status-page'),
              padding: EdgeInsetsDirectional.fromSTEB(
                _pagePad(context),
                JySpace.lg,
                _pagePad(context),
                JySpace.xl,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _helpNote(palette, text),
                  const SizedBox(height: JySpace.xxl),
                  _queryArea(palette, text),
                  if (_loading)
                    Padding(
                      key: const Key('world-status-loading'),
                      padding: const EdgeInsets.symmetric(vertical: JySpace.xl),
                      child: Center(child: JyBusyIndicator(label: '正在读取世界状态')),
                    ),
                  if (_unknown)
                    Padding(
                      padding: const EdgeInsets.only(top: JySpace.lg),
                      child: JySlab(
                        key: const Key('world-status-unknown'),
                        tone: JyTone.raised,
                        radius: JyRadius.md,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            ExcludeSemantics(
                              child: Icon(
                                Icons.help_outline_rounded,
                                size: 20,
                                color: palette.text2,
                              ),
                            ),
                            const SizedBox(width: JySpace.md),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    '状态未知（未知≠错误）：未连接宿主或读取失败；不会自动重试。',
                                    style: text.bodyMedium?.copyWith(
                                      color: palette.text1,
                                    ),
                                  ),
                                  const SizedBox(height: JySpace.xs),
                                  Text(
                                    '未知不代表已配置，也不代表未配置；这不是错误，也不是权限判定。',
                                    style: text.bodyMedium?.copyWith(
                                      color: palette.text2,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (snapshot != null)
                    for (final section in snapshot.sections)
                      _SectionView(section: section),
                  const SizedBox(height: JySpace.md),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The read-only explanation. One text, so screen readers read it in order.
  Widget _helpNote(JyPalette palette, TextTheme text) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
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
            '只读世界状态：展示宿主已返回的安全元数据；不做 3D 渲染、不读取模型字节、文件路径或任何密钥。'
            '世界布局与在场按空间查询，需显式填写空间标识；未找到/无权限/未知均如实标注，未知≠错误。',
            key: const Key('world-help'),
            style: text.bodySmall?.copyWith(color: palette.text2),
          ),
        ),
      ],
    );
  }

  /// The query tool group: the explanation above it, the field, the honest
  /// empty-space hint and the refresh action. Everything stays disabled while
  /// a read is in flight, and no default space is invented.
  Widget _queryArea(JyPalette palette, TextTheme text) {
    final bool canRefresh = widget.load != null && !_loading;
    return JySlab(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              ExcludeSemantics(
                child: Icon(
                  Icons.manage_search_rounded,
                  size: 20,
                  color: palette.text2,
                ),
              ),
              const SizedBox(width: JySpace.sm),
              Expanded(
                child: Semantics(
                  container: true,
                  header: true,
                  child: Text(
                    '只读检查',
                    style: text.titleMedium?.copyWith(color: palette.text1),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: JySpace.md),
          TextField(
            key: const Key('world-space-id'),
            controller: _space,
            decoration: const InputDecoration(
              labelText: '空间标识（需显式填写）',
              helperText: '留空则不读取世界布局/在场（形象仍按当前账号读取）；不填不做默认推断',
              // The helper carries honest scope text; wrap it instead of
              // cutting it at a large text scale.
              helperMaxLines: 4,
            ),
            onSubmitted: (_) => _load(),
          ),
          if (widget.load != null && !_loading && _space.text.trim().isEmpty)
            Padding(
              key: const Key('world-space-unconfigured'),
              padding: const EdgeInsets.only(top: JySpace.xs),
              child: Text(
                '未填写空间标识：布局/在场为空不读取，形象仍按当前账号读取。未知≠错误，不代表未配置。',
                style: text.bodySmall?.copyWith(color: palette.text2),
              ),
            ),
          const SizedBox(height: JySpace.sm),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: JyPressable(
              borderRadius: BorderRadius.circular(JyRadius.md),
              enabled: canRefresh,
              child: TextButton.icon(
                key: const Key('world-status-refresh'),
                onPressed: canRefresh ? _load : null,
                icon: const Icon(Icons.refresh_rounded),
                label: Text(_loading ? '加载中…' : '刷新/加载'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// One read-only section: a hairline, the section title and its status capsule
/// on one row (the capsule moves below the title when the text scale does not
/// fit), then every returned line on its own row.
class _SectionView extends StatelessWidget {
  const _SectionView({required this.section});

  final WorldSection section;

  static String _label(WorldReadStatus status) => switch (status) {
    WorldReadStatus.present => '已读取',
    WorldReadStatus.missing => '未找到',
    WorldReadStatus.denied => '无权限',
    WorldReadStatus.unknown => '未知',
    WorldReadStatus.unconfigured => '未指定',
  };

  /// The capsule for the section state. Colour is a soft semantic tint, the
  /// icon carries the semantic colour and the label keeps the text colour, so
  /// the state never depends on colour alone.
  WorldPill _pill(JyPalette palette) {
    final String label = _label(section.status);
    return switch (section.status) {
      WorldReadStatus.present => WorldPill(
        key: Key('world-section-pill-${section.title}'),
        label: label,
        icon: Icons.check_circle_outline_rounded,
        foreground: palette.text1,
        iconColor: palette.success,
        background: palette.success.withValues(alpha: 0.14),
        semanticLabel: '状态：$label',
      ),
      WorldReadStatus.missing => WorldPill(
        key: Key('world-section-pill-${section.title}'),
        label: label,
        icon: Icons.search_off_rounded,
        foreground: palette.text2,
        background: palette.raised,
        semanticLabel: '状态：$label',
      ),
      WorldReadStatus.denied => WorldPill(
        key: Key('world-section-pill-${section.title}'),
        label: label,
        icon: Icons.lock_outline_rounded,
        foreground: palette.text1,
        iconColor: palette.warning,
        background: palette.warning.withValues(alpha: 0.16),
        semanticLabel: '状态：$label',
      ),
      WorldReadStatus.unknown => WorldPill(
        key: Key('world-section-pill-${section.title}'),
        label: label,
        icon: Icons.help_outline_rounded,
        foreground: palette.text2,
        background: palette.raised,
        semanticLabel: '状态：$label',
      ),
      WorldReadStatus.unconfigured => WorldPill(
        key: Key('world-section-pill-${section.title}'),
        label: label,
        icon: Icons.remove_rounded,
        foreground: palette.text3,
        background: palette.raised,
        semanticLabel: '状态：$label',
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Column(
      key: Key('world-section-${section.title}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SizedBox(height: JySpace.xxl),
        Divider(height: 1, thickness: 1, color: palette.hairline),
        const SizedBox(height: JySpace.lg),
        // The title wraps; the capsule drops below it only when the row cannot
        // fit, which keeps both readable at the largest text scale.
        LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final Widget title = Semantics(
              container: true,
              header: true,
              child: Text(
                section.title,
                style: text.titleMedium?.copyWith(color: palette.text1),
              ),
            );
            final WorldPill pill = _pill(palette);
            // Half of the row at most for the title: the capsule keeps its
            // intrinsic width and drops below the title when both do not fit.
            final double titleMaxWidth = constraints.maxWidth > 240
                ? constraints.maxWidth - 140
                : constraints.maxWidth;
            return Wrap(
              spacing: JySpace.sm,
              runSpacing: JySpace.sm,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: titleMaxWidth),
                  child: title,
                ),
                pill,
              ],
            );
          },
        ),
        const SizedBox(height: JySpace.sm),
        for (final line in section.lines)
          Padding(
            padding: const EdgeInsets.only(bottom: JySpace.xs + 2),
            child: Text(
              line,
              style: text.bodyMedium?.copyWith(
                color: palette.text2,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
          ),
      ],
    );
  }
}
