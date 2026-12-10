import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../ui/ui.dart';
import '../diagnostics/module_test_panel.dart';
import 'avatar_mode.dart';
import 'live2d_import_panel.dart';
import 'live2d_local_import.dart';
import 'street3d_entry.dart';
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
/// The page is the quiet entrance to the independent world module, not a wall
/// of equal cards: a single focal block with the real setup state and its next
/// action, then open sections separated by hairlines for the avatar model, the
/// owner's villa, the 3D street and the read-only diagnostics probe.
///
/// The 3D street section is its own widget (Street3DEntry), which says where
/// the street runs so far and opens it as a separate page. Per product
/// direction each terminal uses its own locally uploaded avatar model; there
/// is no cross-device avatar consistency requirement.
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

  /// The focal block switches from the stacked phone layout to two columns
  /// (text + world mark) from this content width up.
  static const double _wideFocalWidth = 560;

  String _style = 'modern';
  String? _mainColor;
  bool _saving = false;
  bool _dirty = false;
  String? _feedback;

  @override
  void initState() {
    super.initState();
    _syncFromVilla();
  }

  @override
  void didUpdateWidget(covariant WorldScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dirty && oldWidget.villa != widget.villa) _syncFromVilla();
  }

  void _syncFromVilla() {
    final villa = widget.villa;
    if (villa == null) return;
    _style = OfflineWorldDataSource.villaStyleLabels.containsKey(villa.style)
        ? villa.style
        : 'modern';
    _mainColor = villa.mainColor;
  }

  Future<void> _saveVilla() async {
    final onSave = widget.onSaveVilla;
    if (onSave == null || _saving) return;
    setState(() {
      _saving = true;
      _feedback = null;
    });
    try {
      await onSave(style: _style, mainColor: _mainColor);
      if (!mounted) return;
      setState(() {
        _saving = false;
        _dirty = false;
        _feedback = '已保存到本机，联网后自动同步。';
      });
    } catch (_) {
      if (!mounted) return;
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
              JyEntrance(index: 1, child: _avatarSection(context, palette)),
              if (showVilla)
                JyEntrance(index: 2, child: _villaSection(context, palette)),
              JyEntrance(index: 3, child: _streetSection(context, palette)),
              JyEntrance(index: 4, child: _toolsSection(context, palette)),
            ],
          ),
        ),
      ),
    );
  }

  // ---- focal block ---------------------------------------------------------

  /// The page's only focal title, the real setup state, its next action and
  /// the honest data-source note. It stays open: no card around it.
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

    final Widget details = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.sm,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            status,
            if (villaLabel != null)
              Text(
                '我的别墅 · $villaLabel',
                style: text.labelLarge?.copyWith(color: palette.text2),
              ),
          ],
        ),
        const SizedBox(height: JySpace.md),
        Text(
          onboarded ? '形象与房间已设置。' : '形象和房间属于可选世界设置，可稍后在这里完成；聊天不受影响。',
          key: const Key('world-setup-summary'),
          style: text.bodyLarge?.copyWith(color: palette.text2),
        ),
        if (!onboarded) ...<Widget>[
          const SizedBox(height: JySpace.lg),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: JyPressable(
              borderRadius: BorderRadius.circular(JyRadius.md),
              enabled: canSetup,
              child: action,
            ),
          ),
        ],
        const SizedBox(height: JySpace.lg),
        _liveNote(context, palette),
      ],
    );

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool wide = constraints.maxWidth >= _wideFocalWidth;
        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    title,
                    const SizedBox(height: JySpace.md),
                    details,
                  ],
                ),
              ),
              const SizedBox(width: JySpace.xxl),
              _worldMark(palette, onboarded: onboarded, size: 144),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(child: title),
                const SizedBox(width: JySpace.md),
                _worldMark(palette, onboarded: onboarded, size: 72),
              ],
            ),
            const SizedBox(height: JySpace.md),
            details,
          ],
        );
      },
    );
  }

  /// The page's subject: a world mark whose rings spread once when the setup
  /// is still pending, and stay quiet once it is done. It is decorative; the
  /// status words next to it carry the meaning. Reduced motion keeps it still.
  Widget _worldMark(
    JyPalette palette, {
    required bool onboarded,
    required double size,
  }) {
    return ExcludeSemantics(
      child: JySonarRings(
        size: size,
        rings: size >= 100 ? 3 : 2,
        color: palette.signal,
        pulseOnAppear: !onboarded,
        child: Icon(
          Icons.public_rounded,
          size: size * 0.3,
          color: palette.signal,
        ),
      ),
    );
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
            '数据来自宿主实时读取；除「我的别墅」可先保存到本机外，不修改世界配置。',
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
          '以各终端本地上传的模型为准：手机端与电脑端可以使用不同模型。'
          '应用与服务器不校验模型授权，风险由上传者承担。',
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
            onSelectionChanged: widget.model.authenticated &&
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

  Widget _streetSection(BuildContext context, JyPalette palette) {
    return _section(
      context,
      palette,
      children: <Widget>[
        Street3DEntry(
          onOpen: widget.onOpenStreet,
          enabled: widget.model.authenticated,
          prominent: widget.model.onboarded,
        ),
      ],
    );
  }

  /// The read-only diagnostics probe stays a quiet tool entry at the page
  /// end: it is not part of the world itself and must not compete with it.
  Widget _toolsSection(BuildContext context, JyPalette palette) {
    return _section(
      context,
      palette,
      children: <Widget>[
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
