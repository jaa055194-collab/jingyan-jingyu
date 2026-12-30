import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../ui/ui.dart';
import '../diagnostics/module_test_panel.dart';
import 'avatar_mode.dart';
import 'live2d_import_panel.dart';
import 'live2d_local_import.dart';
import 'public_vrm_panel.dart';
import 'street3d_entry.dart';
import 'street3d_quality.dart';
import 'vrm_import_panel.dart';
import 'world_offline.dart';
import 'world_pill.dart';

/// Read-only owner-villa state injected by the shell for the World screen.
class WorldVillaSummary {
  const WorldVillaSummary({
    required this.style,
    this.mainColor,
    this.pendingSync = false,
    this.cachedAt,
    this.failedNotice,
  });

  /// Host RoomStyle wire value (`seaside`, `forest`, ...).
  final String style;

  /// Optional `#RRGGBB` main colour.
  final String? mainColor;

  /// Local edits that still wait for a host sync.
  final bool pendingSync;

  /// When the local encrypted cache was last written.
  final DateTime? cachedAt;

  /// Honest sync failure notice, if any.
  final String? failedNotice;
}

/// Independent 3D world / avatar module surface (FR-12: not embedded in chat).
///
/// The landing view uses bundled artwork. The real street is created only
/// by the shell's navigation callback. Villa edits and each device's local
/// avatar pickers retain their own state while the shortcuts scroll to them.
class WorldScreen extends StatefulWidget {
  const WorldScreen({
    super.key,
    required this.model,
    required this.onOpenSetup,
    this.onOpenStreet,
    this.openLive2D,
    this.onAvatarEnabled,
    this.onSaveVilla,
    this.villa,
  });
  final ShellViewModel model;
  final VoidCallback onOpenSetup;

  /// Opens the 3D street page; without it the page shows no street entry.
  final VoidCallback? onOpenStreet;

  /// Opens the model picker; tests inject a fake. Null uses the real picker.
  final Future<Live2DImportSession?> Function()? openLive2D;

  /// Notifies the resident chat card after the enabled model changes.
  final VoidCallback? onAvatarEnabled;

  /// Saves the owner's villa locally (and best-effort syncs when online).
  /// Null keeps the villa card hidden, so old shells/tests keep working.
  final Future<void> Function({required String style, String? mainColor})?
  onSaveVilla;

  /// Current owner-villa state injected by the shell; null = nothing local yet.
  final WorldVillaSummary? villa;

  @override
  State<WorldScreen> createState() => _WorldScreenState();
}

class _WorldScreenState extends State<WorldScreen> {
  static const _colors = <({String name, String hex})>[
    (name: '海蓝', hex: '#4F8FBF'),
    (name: '森绿', hex: '#6B8E5A'),
    (name: '暖木', hex: '#B07C5A'),
    (name: '暮紫', hex: '#8A7BB8'),
  ];

  /// Content column cap on wide layouts; the page keeps one readable column.
  static const double _contentMaxWidth = 720;

  final _avatarAnchor = GlobalKey();
  final _villaAnchor = GlobalKey();

  (ShellViewModel, String?, Object?) get _scope => (
    widget.model,
    widget.model.connectedAccountId,
    widget.model.ownAiSessionContext,
  );
  late (ShellViewModel, String?, Object?) _editingScope;
  String _style = 'modern';
  String? _mainColor;
  bool _saving = false;
  bool _dirty = false;
  String? _feedback;

  @override
  void initState() {
    super.initState();
    _editingScope = _scope;
    _syncFromVilla();
  }

  @override
  void didUpdateWidget(covariant WorldScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_editingScope != _scope) {
      _editingScope = _scope;
      _dirty = false;
      _saving = false;
      _feedback = null;
      _syncFromVilla();
    } else if (!_dirty && oldWidget.villa != widget.villa) {
      _syncFromVilla();
    }
  }

  void _syncFromVilla() {
    final villa = widget.villa;
    if (villa == null) {
      _style = 'modern';
      _mainColor = null;
      return;
    }
    _style = OfflineWorldDataSource.villaStyleLabels.containsKey(villa.style)
        ? villa.style
        : 'modern';
    _mainColor = villa.mainColor;
  }

  Future<void> _saveVilla() async {
    final onSave = widget.onSaveVilla;
    final editingScope = _editingScope;
    if (onSave == null || _saving || editingScope != _scope) return;
    setState(() {
      _saving = true;
      _feedback = null;
    });
    try {
      await onSave(style: _style, mainColor: _mainColor);
      if (!mounted || editingScope != _scope) return;
      setState(() {
        _saving = false;
        _dirty = false;
        _feedback = '已保存到本机，联网后自动同步。';
      });
    } catch (_) {
      if (!mounted || editingScope != _scope) return;
      setState(() {
        _saving = false;
        _feedback = '保存失败，请稍后重试。';
      });
    }
  }

  /// Horizontal page padding: 16 on phone-width layouts, 24 on wide ones.
  double _pagePad(BuildContext context) =>
      MediaQuery.sizeOf(context).width < 720
      ? JySpace.pageNarrow
      : JySpace.pageWide;

  @override
  Widget build(BuildContext context) {
    // A plain scroll view builds every row, so the optional setup action can
    // still be scrolled into view on a short screen with large text.
    final palette = JyPalette.of(context);
    final double pagePad = _pagePad(context);
    final bool showVilla =
        widget.onSaveVilla != null && widget.model.authenticated;
    return SingleChildScrollView(
      key: const Key('world-page'),
      padding: EdgeInsetsDirectional.fromSTEB(
        pagePad,
        JySpace.lg,
        pagePad,
        JySpace.x5,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _contentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              // First entrance plays once per route; each section only rises
              // 8px with a short stagger, so nothing loops and `pumpAndSettle`
              // always finishes. Indices are fixed so hiding the villa section
              // never replays the others.
              JyEntrance(index: 0, child: _focalBlock(context, palette)),
              if (showVilla)
                JyEntrance(
                  key: _villaAnchor,
                  index: 1,
                  child: _villaSection(context, palette),
                ),
              JyEntrance(
                key: _avatarAnchor,
                index: 2,
                child: _avatarSection(context, palette),
              ),
              JyEntrance(index: 3, child: _toolsSection(context, palette)),
            ],
          ),
        ),
      ),
    );
  }

  // ---- focal block ---------------------------------------------------------

  Widget _focalBlock(BuildContext context, JyPalette palette) {
    final TextTheme text = Theme.of(context).textTheme;
    final bool onboarded = widget.model.onboarded;
    final WorldVillaSummary? villa = widget.villa;
    final String? villaLabel = villa == null
        ? null
        : OfflineWorldDataSource.villaStyleLabels[villa.style] ?? villa.style;

    final Widget title = Semantics(
      container: true,
      header: true,
      child: Text(
        '世界与形象',
        key: const Key('world-title'),
        style: text.displaySmall?.copyWith(color: palette.text1),
      ),
    );
    final WorldPill status = onboarded
        ? WorldPill(
            key: const Key('world-setup-status'),
            label: '已设置',
            icon: Icons.check_rounded,
            foreground: palette.text1,
            iconColor: palette.success,
            background: palette.success.withValues(alpha: 0.14),
            textStyle: text.labelLarge,
            semanticLabel: '世界设置状态：已设置',
          )
        : WorldPill(
            key: const Key('world-setup-status'),
            label: '未设置',
            icon: Icons.remove_rounded,
            foreground: palette.text2,
            background: palette.raised,
            textStyle: text.labelLarge,
            semanticLabel: '世界设置状态：未设置',
          );

    final bool canSetup = widget.model.authenticated && !widget.model.busy;
    final Widget action = FilledButton.icon(
      key: const Key('world-open-setup'),
      onPressed: canSetup ? widget.onOpenSetup : null,
      icon: const Icon(Icons.tune),
      label: const Text('设置形象与房间（可选）'),
    );

    final model = widget.model;
    final runtime = model is ClientRuntime ? model : null;
    final canDecorate = widget.onSaveVilla != null && model.authenticated;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: title),
            const SizedBox(width: JySpace.sm),
            IconButton(
              key: const Key('world-open-avatar'),
              tooltip: '形象管理',
              onPressed: () => _reveal(_avatarAnchor),
              icon: const Icon(Icons.person_outline_rounded),
            ),
          ],
        ),
        // People who deferred setup need a reachable way back to it, even
        // on a short landscape screen. Never hide it below the cover.
        if (!onboarded) ...[
          const SizedBox(height: JySpace.md),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: JyPressable(
              borderRadius: BorderRadius.circular(JyRadius.md),
              enabled: canSetup,
              child: action,
            ),
          ),
        ],
        const SizedBox(height: JySpace.md),
        Street3DEntry(
          onOpen: widget.onOpenStreet,
          enabled: model.authenticated,
          homeLabel: villaLabel,
        ),
        const SizedBox(height: JySpace.md),
        LayoutBuilder(
          builder: (context, constraints) {
            final stacked =
                constraints.maxWidth < 300 ||
                MediaQuery.textScalerOf(context).scale(1) > 1.5;
            final width = stacked || !canDecorate
                ? constraints.maxWidth
                : (constraints.maxWidth - JySpace.md) / 2;
            Widget shortcut(
              Key key,
              IconData icon,
              String label,
              String detail,
              GlobalKey anchor, {
              bool highlighted = false,
            }) => SizedBox(
              width: width,
              child: Material(
                color: highlighted
                    ? Color.lerp(palette.slab, palette.signalSoft, .55)
                    : palette.slab,
                shape: JyShapes.slab,
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: key,
                  onTap: () => _reveal(anchor),
                  child: Padding(
                    padding: const EdgeInsets.all(JySpace.lg),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(icon, color: palette.signal),
                        const SizedBox(height: JySpace.sm),
                        Text(
                          label,
                          style: text.titleMedium?.copyWith(
                            color: palette.text1,
                          ),
                        ),
                        const SizedBox(height: JySpace.xs),
                        Text(
                          detail,
                          style: text.bodySmall?.copyWith(color: palette.text2),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
            return Wrap(
              spacing: JySpace.md,
              runSpacing: JySpace.md,
              children: [
                if (canDecorate)
                  shortcut(
                    const Key('world-decorate-home'),
                    Icons.cottage_outlined,
                    '装扮我的家',
                    villa?.pendingSync == true ? '改动待同步' : '风格与主色',
                    _villaAnchor,
                    highlighted: true,
                  ),
                shortcut(
                  const Key('world-manage-avatar'),
                  Icons.auto_awesome_outlined,
                  '我的形象',
                  'VRM / Live2D',
                  _avatarAnchor,
                ),
              ],
            );
          },
        ),
        if (runtime != null) ...[
          const SizedBox(height: JySpace.md),
          _preferences(context, runtime),
        ],
        const SizedBox(height: JySpace.lg),
        Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.sm,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            status,
            Text(
              onboarded ? '形象与房间已设置。' : '形象和房间可稍后设置，聊天不受影响。',
              key: const Key('world-setup-summary'),
              style: text.bodyMedium?.copyWith(color: palette.text2),
            ),
          ],
        ),
      ],
    );
  }

  void _reveal(GlobalKey anchor) {
    final target = anchor.currentContext;
    if (target == null) return;
    Scrollable.ensureVisible(
      target,
      duration: JyMotion.reducedOf(context) ? Duration.zero : JyDurations.panel,
      curve: JyCurves.enter,
    );
  }

  Widget _preferences(BuildContext context, ClientRuntime model) {
    final palette = JyPalette.of(context);
    final canManage =
        model.authenticated &&
        !model.locked &&
        model.online &&
        model.connection != null;
    return JyGroup(
      children: [
        ListTile(
          key: const Key('world-public-avatar'),
          leading: Icon(Icons.people_outline_rounded, color: palette.signal),
          title: const Text('好友可见的形象'),
          subtitle: canManage ? null : const Text('连接宿主后可管理公开的 VRM'),
          trailing: const Icon(Icons.chevron_right_rounded),
          enabled: canManage,
          onTap: canManage ? () => _openPublicAvatar(model) : null,
        ),
        ListTile(
          key: const Key('world-quality'),
          leading: Icon(Icons.tune_rounded, color: palette.signal),
          title: const Text('街区画质'),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(model.street3dQuality.label),
              const Icon(Icons.chevron_right_rounded),
            ],
          ),
          onTap: () => _selectQuality(model),
        ),
      ],
    );
  }

  void _openPublicAvatar(ClientRuntime model) {
    final session = model.ownAiSessionContext;
    final owner = model.connectedAccountId;
    final connection = model.connection;
    final service = model.publicVrm;
    bool active() =>
        mounted &&
        identical(widget.model, model) &&
        model.authenticated &&
        !model.locked &&
        model.online &&
        session != null &&
        session == model.ownAiSessionContext &&
        owner != null &&
        owner == model.connectedAccountId &&
        connection != null &&
        identical(connection, model.connection);
    if (service == null || !active()) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => JySessionDismiss(
          active: active,
          changes: model,
          child: PublicVrmPanel(
            service: service,
            allowPicker: !model.appLockEnabled,
            isActive: active,
          ),
        ),
      ),
    );
  }

  Future<void> _selectQuality(ClientRuntime model) async {
    final selection = await showJySheet<Street3DQuality>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: JySpace.md),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
                child: Text(
                  '街区画质',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              for (final tier in Street3DQuality.values.reversed)
                ListTile(
                  key: Key('world-quality-${tier.wire}'),
                  title: Text(tier.label),
                  subtitle: Text(tier.detail),
                  selected: tier == model.street3dQuality,
                  trailing: tier == model.street3dQuality
                      ? const Icon(Icons.check_rounded)
                      : null,
                  onTap: () => Navigator.of(sheetContext).pop(tier),
                ),
              const Padding(
                padding: EdgeInsets.all(JySpace.lg),
                child: Text('下次进入街区时生效。'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted ||
        selection == null ||
        !identical(model, widget.model) ||
        model.locked ||
        !model.authenticated) {
      return;
    }
    try {
      await model.setStreet3DQuality(selection);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('画质未能保存，请稍后再试。')));
      }
    }
  }

  Widget _liveNote(BuildContext context, JyPalette palette) {
    final TextTheme text = Theme.of(context).textTheme;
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
            '在线数据来自宿主实时读取。查看封面不修改世界配置，装扮可以先保存到本机。',
            key: const Key('world-live-note'),
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
        ),
      ],
    );
  }

  // ---- sections ------------------------------------------------------------

  /// Shared open section shell: a hairline, an optional section title and the
  /// content. Sections keep the page flat instead of stacking equal cards.
  Widget _section(
    BuildContext context,
    JyPalette palette, {
    Key? key,
    String title = '',
    Widget? trailing,
    required List<Widget> children,
  }) {
    final TextTheme text = Theme.of(context).textTheme;
    return Column(
      key: key,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SizedBox(height: JySpace.xxl),
        Divider(height: 1, thickness: 1, color: palette.hairline),
        const SizedBox(height: JySpace.lg),
        if (title.isNotEmpty) ...<Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Semantics(
                  container: true,
                  header: true,
                  child: Text(
                    title,
                    style: text.titleLarge?.copyWith(color: palette.text1),
                  ),
                ),
              ),
              if (trailing != null) ...<Widget>[
                const SizedBox(width: JySpace.sm),
                trailing,
              ],
            ],
          ),
          const SizedBox(height: JySpace.md),
        ],
        ...children,
      ],
    );
  }

  Widget _avatarSection(BuildContext context, JyPalette palette) {
    final TextTheme text = Theme.of(context).textTheme;
    final controller = AvatarModeController.device;
    return _section(
      context,
      palette,
      title: '形象模型（各端本地）',
      children: <Widget>[
        Text(
          '模型文件留在本机。启用后仅同步类型和形象引用，其他设备可使用不同模型。'
          '要让好友看到模型，需另行确认上传 VRM。请确保你有权使用所选模型。',
          style: text.bodyMedium?.copyWith(color: palette.text2),
        ),
        const SizedBox(height: JySpace.md),
        ListenableBuilder(
          listenable: controller,
          builder: (context, _) => SegmentedButton<AvatarMode>(
            key: const Key('avatar-mode'),
            segments: const [
              ButtonSegment<AvatarMode>(
                value: AvatarMode.vrm,
                label: Text('VRM（默认）'),
              ),
              ButtonSegment<AvatarMode>(
                value: AvatarMode.live2d,
                label: Text('Live2D'),
              ),
            ],
            selected: {controller.mode},
            onSelectionChanged:
                widget.model.authenticated &&
                    !widget.model.busy &&
                    !widget.model.appLockEnabled
                ? (selection) {
                    controller.setMode(selection.first);
                    widget.onAvatarEnabled?.call();
                  }
                : null,
          ),
        ),
        const SizedBox(height: JySpace.sm),
        Text(
          '聊天页按此选择显示 VRM 或 Live2D；缺模型或缺映射时回退默认 VRM。',
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
        const SizedBox(height: JySpace.lg),
        VrmImportPanel(
          enabled:
              widget.model.authenticated &&
              !widget.model.busy &&
              !widget.model.appLockEnabled,
          onAvatarEnabled: widget.onAvatarEnabled,
          onAvatarReference: _writeAvatarReference,
        ),
        const Divider(height: JySpace.x5),
        Live2DImportPanel(
          key: ValueKey((
            'live2d',
            widget.model,
            widget.model.connectedAccountId,
            widget.model.ownAiSessionContext,
            widget.model.appLockEnabled,
          )),
          enabled:
              widget.model.authenticated &&
              !widget.model.busy &&
              !widget.model.appLockEnabled,
          open: widget.openLive2D ?? openLocalLive2DZip,
          onAvatarEnabled: widget.onAvatarEnabled,
          onAvatarReference: _writeAvatarReference,
        ),
        if (widget.model.appLockEnabled) ...<Widget>[
          const SizedBox(height: JySpace.sm),
          Text(
            '应用锁已开启，暂不支持切换到系统文件选择器。',
            style: text.bodySmall?.copyWith(color: palette.warning),
          ),
        ],
      ],
    );
  }

  /// Mirrors the enabled avatar to the host as a reference only: kind and
  /// modelId, never model bytes. The device store stays the rendering authority.
  Future<void> _writeAvatarReference(String kind, String modelId) async {
    await widget.model.syncAvatarReference(kind: kind, modelId: modelId);
  }

  Widget _villaSection(BuildContext context, JyPalette palette) {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final WorldVillaSummary? villa = widget.villa;
    final WorldPill? villaPill = villa == null
        ? null
        : villa.pendingSync
        ? WorldPill(
            key: const Key('world-villa-status'),
            label: '待同步',
            icon: Icons.cloud_upload_outlined,
            foreground: palette.text1,
            iconColor: palette.warning,
            background: palette.warning.withValues(alpha: 0.16),
            semanticLabel: '我的别墅状态：待同步',
          )
        : WorldPill(
            key: const Key('world-villa-status'),
            label: '已保存',
            icon: Icons.check_rounded,
            foreground: palette.text2,
            iconColor: palette.success,
            background: palette.raised,
            semanticLabel: '我的别墅状态：已保存',
          );

    final List<Widget> stateLines = <Widget>[];
    if (villa == null) {
      stateLines.add(
        Text(
          '还没有保存过自己的别墅布局；选择风格后可先存到本机。',
          key: const Key('world-villa-empty'),
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
      );
    } else {
      final String label =
          OfflineWorldDataSource.villaStyleLabels[villa.style] ?? villa.style;
      stateLines.add(
        Text(
          '当前布局：$label',
          key: const Key('world-villa-current'),
          style: text.bodySmall?.copyWith(color: palette.text2),
        ),
      );
      if (villa.pendingSync) {
        stateLines.add(
          Text(
            '别墅改动待联网同步。',
            key: const Key('world-villa-pending'),
            style: text.bodySmall?.copyWith(color: palette.warning),
          ),
        );
      }
      final DateTime? cachedAt = villa.cachedAt;
      if (cachedAt != null) {
        stateLines.add(
          Text(
            '本机加密缓存：${_timeLabel(cachedAt)}',
            key: const Key('world-villa-cached'),
            style: text.bodySmall?.copyWith(
              color: palette.text3,
              fontFeatures: JyTypography.tabularFigures,
            ),
          ),
        );
      }
      final String? failedNotice = villa.failedNotice;
      if (failedNotice != null) {
        stateLines.add(
          Text(
            failedNotice,
            key: const Key('world-villa-failed'),
            style: text.bodySmall?.copyWith(color: scheme.error),
          ),
        );
      }
    }
    final String? feedback = _feedback;

    return _section(
      context,
      palette,
      key: const Key('world-villa-card'),
      title: '我的别墅',
      trailing: villaPill,
      children: <Widget>[
        Text(
          '选择风格和主色，先保存到本机；联网后自动同步到宿主。',
          style: text.bodyMedium?.copyWith(color: palette.text2),
        ),
        const SizedBox(height: JySpace.xs),
        Text(
          '3D 街区 v1 只渲染外观风格与主色；室内家具数据按宿主校验保存，暂不绘制。',
          key: const Key('world-villa-render-note'),
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
        if (stateLines.isNotEmpty) ...<Widget>[
          const SizedBox(height: JySpace.md),
          for (final Widget line in stateLines)
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.xs),
              child: line,
            ),
        ],
        const SizedBox(height: JySpace.md),
        Text('外观风格', style: text.labelLarge?.copyWith(color: palette.text2)),
        const SizedBox(height: JySpace.sm),
        Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.sm,
          children: <Widget>[
            for (final entry in OfflineWorldDataSource.villaStyleLabels.entries)
              ChoiceChip(
                key: Key('world-villa-style-${entry.key}'),
                label: Text(entry.value),
                selected: _style == entry.key,
                onSelected: _saving
                    ? null
                    : (_) => setState(() {
                        _style = entry.key;
                        _dirty = true;
                      }),
              ),
          ],
        ),
        const SizedBox(height: JySpace.lg),
        Text('主色（可选）', style: text.labelLarge?.copyWith(color: palette.text2)),
        const SizedBox(height: JySpace.sm),
        Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.sm,
          children: <Widget>[
            _colorDot(
              context,
              key: const Key('world-villa-color-default'),
              color: null,
              label: '默认主色',
            ),
            for (final color in _colors)
              _colorDot(
                context,
                key: Key('world-villa-color-${color.name}'),
                color: color.hex,
                label: color.name,
              ),
          ],
        ),
        const SizedBox(height: JySpace.lg),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            enabled: !_saving,
            child: FilledButton.icon(
              key: const Key('world-villa-save'),
              onPressed: _saving ? null : _saveVilla,
              icon: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_outlined),
              label: Text(_saving ? '保存中…' : '保存到本机（联网后同步）'),
            ),
          ),
        ),
        if (feedback != null) ...<Widget>[
          const SizedBox(height: JySpace.sm),
          Semantics(
            liveRegion: true,
            child: Text(
              feedback,
              key: const Key('world-villa-feedback'),
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
          ),
        ],
      ],
    );
  }

  /// The read-only diagnostics probe stays a quiet tool entry at the page
  /// end: it is not part of the world itself and must not compete with it.
  Widget _toolsSection(BuildContext context, JyPalette palette) {
    return _section(
      context,
      palette,
      title: '3D 街区',
      children: <Widget>[
        Text(
          'Android 使用 WebView 打开街区。进入后才加载场景，退出后释放。离线时仅显示本机可用的缓存内容。',
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: palette.text2),
        ),
        const SizedBox(height: JySpace.md),
        _liveNote(context, palette),
        const SizedBox(height: JySpace.md),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: JyPressable(
            borderRadius: BorderRadius.circular(JyRadius.md),
            child: TextButton.icon(
              key: const Key('world-open-perf'),
              onPressed: _openProbe,
              icon: const Icon(Icons.monitor_heart_outlined),
              label: const Text('打开模块测试与性能探针'),
            ),
          ),
        ),
      ],
    );
  }

  void _openProbe() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          appBar: AppBar(title: const Text('模块测试与性能探针')),
          body: const ModuleTestPanel(),
        ),
      ),
    );
  }

  Widget _colorDot(
    BuildContext context, {
    required Key key,
    required String? color,
    required String label,
  }) {
    final selected = _mainColor == color;
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: InkWell(
        key: key,
        customBorder: const CircleBorder(),
        onTap: _saving
            ? null
            : () => setState(() {
                _mainColor = color;
                _dirty = true;
              }),
        child: Padding(
          // 44dp disc inside a 48dp touch target.
          padding: const EdgeInsets.all(2),
          child: Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color == null
                  ? scheme.surfaceContainerHighest
                  : _parseColor(color),
              border: Border.all(
                color: selected ? scheme.primary : scheme.outlineVariant,
                width: selected ? 3 : 1,
              ),
            ),
            child: color == null
                ? Icon(Icons.block, size: 18, color: scheme.onSurfaceVariant)
                : selected
                ? Icon(Icons.check, size: 18, color: scheme.onPrimary)
                : null,
          ),
        ),
      ),
    );
  }

  static Color _parseColor(String hex) =>
      Color(0xFF000000 | int.parse(hex.substring(1), radix: 16));

  static String _timeLabel(DateTime at) {
    final local = at.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }
}
