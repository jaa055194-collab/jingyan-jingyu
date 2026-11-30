import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../ui/ui.dart';
import '../diagnostics/module_test_panel.dart';
import 'live2d_import_panel.dart';
import 'live2d_local_import.dart';
import 'street3d_entry.dart';
import 'world_offline.dart';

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
/// This is the shell entry: it surfaces room/avatar setup status and entry
/// points. The 3D street section is its own widget (Street3DEntry), which
/// says where the street runs so far and opens it as a separate page.
/// Per product direction each terminal uses its own locally uploaded avatar
/// model; there is no cross-device avatar consistency requirement.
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

  @override
  Widget build(BuildContext context) {
    // A plain scroll view builds every row, so the optional setup action can
    // still be scrolled into view on a short screen with large text.
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(JySpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          JySlab(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '世界与形象',
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
                const SizedBox(height: JySpace.sm),
                Text(
                  widget.model.onboarded
                      ? '形象与房间已设置。'
                      : '形象和房间属于可选世界设置，可稍后在这里完成；聊天不受影响。',
                ),
                const SizedBox(height: JySpace.xs),
                Text(
                  '数据来自宿主实时读取；除「我的别墅」可先保存到本机外，不修改世界配置。',
                  key: const Key('world-live-note'),
                  style: text.bodySmall?.copyWith(color: palette.text3),
                ),
                if (!widget.model.onboarded) ...[
                  const SizedBox(height: JySpace.lg),
                  FilledButton.icon(
                    key: const Key('world-open-setup'),
                    onPressed: widget.model.authenticated && !widget.model.busy
                        ? widget.onOpenSetup
                        : null,
                    icon: const Icon(Icons.tune),
                    label: const Text('设置形象与房间（可选）'),
                  ),
                ],
              ],
            ),
          ),
          if (widget.onSaveVilla != null && widget.model.authenticated) ...[
            const SizedBox(height: JySpace.md),
            _villaCard(context, palette, text),
          ],
          const SizedBox(height: JySpace.md),
          JySlab(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '形象模型（各端本地）',
                  style: text.titleMedium?.copyWith(color: palette.text1),
                ),
                const SizedBox(height: JySpace.sm),
                const Text('以各终端本地上传的模型为准：手机端与电脑端可以使用不同模型；上传即用，不校验授权（个人使用）。'),
                const SizedBox(height: JySpace.md),
                Live2DImportPanel(
                  key: ValueKey((
                    'live2d', widget.model, widget.model.connectedAccountId,
                    widget.model.ownAiSessionContext, widget.model.appLockEnabled,
                  )),
                  enabled: widget.model.authenticated &&
                      !widget.model.busy &&
                      !widget.model.appLockEnabled,
                  open: widget.openLive2D ?? openLocalLive2DZip,
                  onAvatarEnabled: widget.onAvatarEnabled,
                ),
                if (widget.model.appLockEnabled)
                  const Text('应用锁已开启，暂不支持切换到系统文件选择器。'),
              ],
            ),
          ),
          const SizedBox(height: JySpace.md),
          Street3DEntry(
            onOpen: widget.onOpenStreet,
            enabled: widget.model.authenticated,
          ),
          const SizedBox(height: JySpace.lg),
          OutlinedButton.icon(
            key: const Key('world-open-perf'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => Scaffold(
                  appBar: AppBar(title: const Text('模块测试与性能探针')),
                  body: const ModuleTestPanel(),
                ),
              ),
            ),
            icon: const Icon(Icons.monitor_heart_outlined),
            label: const Text('打开模块测试与性能探针'),
          ),
        ],
      ),
    );
  }

  Widget _villaCard(BuildContext context, JyPalette palette, TextTheme text) {
    final villa = widget.villa;
    final scheme = Theme.of(context).colorScheme;
    final status = <Widget>[];
    if (villa == null) {
      status.add(
        Text(
          '还没有保存过自己的别墅布局；选择风格后可先存到本机。',
          key: const Key('world-villa-empty'),
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
      );
    } else {
      final label =
          OfflineWorldDataSource.villaStyleLabels[villa.style] ?? villa.style;
      status.add(
        Text(
          '当前布局：$label',
          key: const Key('world-villa-current'),
          style: text.bodySmall?.copyWith(color: palette.text2),
        ),
      );
      if (villa.pendingSync) {
        status.add(
          Text(
            '别墅改动待联网同步。',
            key: const Key('world-villa-pending'),
            style: text.bodySmall?.copyWith(color: palette.warning),
          ),
        );
      }
      final cachedAt = villa.cachedAt;
      if (cachedAt != null) {
        status.add(
          Text(
            '本机加密缓存：${_timeLabel(cachedAt)}',
            key: const Key('world-villa-cached'),
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
        );
      }
      final failedNotice = villa.failedNotice;
      if (failedNotice != null) {
        status.add(
          Text(
            failedNotice,
            key: const Key('world-villa-failed'),
            style: text.bodySmall?.copyWith(color: scheme.error),
          ),
        );
      }
    }
    final feedback = _feedback;
    if (feedback != null) {
      status.add(
        Text(
          feedback,
          key: const Key('world-villa-feedback'),
          style: text.bodySmall?.copyWith(color: palette.text2),
        ),
      );
    }
    return JySlab(
      key: const Key('world-villa-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('我的别墅', style: text.titleMedium?.copyWith(color: palette.text1)),
          const SizedBox(height: JySpace.sm),
          const Text('选择风格和主色，先保存到本机；联网后自动同步到宿主。'),
          const SizedBox(height: JySpace.xs),
          Text(
            '3D 街区 v1 只渲染外观风格与主色；室内家具数据按宿主校验保存，暂不绘制。',
            key: const Key('world-villa-render-note'),
            style: text.bodySmall?.copyWith(color: palette.text3),
          ),
          const SizedBox(height: JySpace.md),
          Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.sm,
            children: [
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
          const SizedBox(height: JySpace.md),
          Text('主色（可选）', style: text.bodySmall?.copyWith(color: palette.text3)),
          const SizedBox(height: JySpace.xs),
          Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.sm,
            children: [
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
          const SizedBox(height: JySpace.md),
          FilledButton.icon(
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
          if (status.isNotEmpty) ...[
            const SizedBox(height: JySpace.sm),
            for (final line in status) ...[
              line,
              const SizedBox(height: JySpace.xs),
            ],
          ],
        ],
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
        child: Container(
          width: 40,
          height: 40,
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
