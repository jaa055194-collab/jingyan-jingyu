import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../net/creative_api.dart';
import '../../platform/native_platform.dart';
import '../../ui/ui.dart';
import 'creative_share_card.dart';

/// Read-only presentation of the report carried by the selected list row.
///
/// When the shell wires [saveShareImage], the detail additionally offers the
/// CR-03 / REQ-118 share image: a modal sheet with the production
/// [CreativeShareCard] preview, saved as a real PNG through the platform file
/// bridge. It never opens a system/OS share sheet and never claims moments
/// (朋友圈) posting; the user shares the saved file themselves.
class CreativeReportDetail extends StatelessWidget {
  const CreativeReportDetail({
    super.key,
    required this.report,
    required this.aiId,
    this.saveShareImage,
    this.sessionChanges,
    this.sessionActive,
  });

  final CreativeReport report;

  /// The AI this report belongs to (the host id shown on the list row).
  final String aiId;

  /// Explicit local save boundary for the generated PNG. Null means this
  /// client has no save bridge: the share action is hidden rather than shown
  /// as a dead control.
  final Future<PlatformSavedFile?> Function(Uint8List bytes)? saveShareImage;

  /// Session hooks used to close the share sheet if the session that opened it
  /// is locked, logged out or switched while the sheet is still up.
  final Listenable? sessionChanges;
  final bool Function()? sessionActive;

  static const _scopeLabels = {
    'privateChat': '私聊',
    'groupChat': '群聊',
    'moments': '朋友圈',
  };

  String get _generatedAt {
    final iso = report.generatedAt.toUtc().toIso8601String();
    final time = iso.substring(0, iso.length - 1).replaceFirst('T', ' ');
    return '${time.endsWith('.000') ? time.substring(0, time.length - 4) : time} UTC';
  }

  Future<void> _openShareSheet(BuildContext context) async {
    final save = saveShareImage;
    if (save == null) return;
    final active = sessionActive;
    await showJySheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) {
        final sheet = _CreativeShareSheet(
          report: report,
          aiId: aiId,
          save: save,
        );
        // The sheet carries host report fields: drop it with the session that
        // opened it instead of leaving it above a lock/logout surface.
        if (active == null) return sheet;
        return JySessionDismiss(
          changes: sessionChanges,
          active: active,
          child: sheet,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final moods = report.moodCurve.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final scopes = report.sourceScopes
        .map((scope) => _scopeLabels[scope] ?? scope)
        .toList();
    final busiestDay = report.busiestDay;
    // CR-03 annual Wrapped line: the most frequent common topic. The first
    // maximum wins, so equal counts keep the host's own order.
    final CreativeTopicCount? topTopic =
        report.kind == 'annual' && report.commonTopics.isNotEmpty
        ? report.commonTopics.reduce(
            (best, topic) => topic.count > best.count ? topic : best,
          )
        : null;

    // Each section enters with the already-specified JyEntrance stagger
    // (JyDurations.stagger, 30ms); reduced motion is handled by the component.
    var entranceIndex = 0;
    Widget section(String label, Widget body) {
      final index = entranceIndex++;
      return JyEntrance(
        index: index,
        child: Padding(
          padding: const EdgeInsets.only(top: JySpace.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                header: true,
                child: Text(
                  label,
                  style: text.labelMedium?.copyWith(
                    color: palette.text2,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: JySpace.xs),
              body,
            ],
          ),
        ),
      );
    }

    Widget pill(String value) => Container(
      decoration: ShapeDecoration(
        color: palette.raised,
        shape: JyShapes.rounded(JyRadius.pill),
      ),
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.md,
        vertical: JySpace.xs,
      ),
      child: Text(value, style: text.bodySmall?.copyWith(color: palette.text2)),
    );

    Widget pills(Iterable<String> values, String emptyLabel) => values.isEmpty
        ? Text(
            emptyLabel,
            style: text.bodyMedium?.copyWith(color: palette.text2),
          )
        : Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.sm,
            children: [for (final value in values) pill(value)],
          );

    Widget miniSlab(String value) => Container(
      decoration: ShapeDecoration(
        color: palette.raised,
        shape: JyShapes.rounded(JyRadius.md),
      ),
      padding: const EdgeInsets.all(JySpace.md),
      child: Text(
        value,
        style: text.bodyMedium?.copyWith(color: palette.text1),
      ),
    );

    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 804),
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            JySpace.lg,
            0,
            JySpace.lg,
            JySpace.lg,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '统计区间：${report.windowStartDay} 至 ${report.windowEndDay}',
                style: text.bodySmall?.copyWith(
                  color: palette.text3,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
              Text(
                '生成时间：$_generatedAt',
                style: text.bodySmall?.copyWith(
                  color: palette.text3,
                  fontFeatures: JyTypography.tabularFigures,
                ),
              ),
              if (saveShareImage != null) ...[
                const SizedBox(height: JySpace.md),
                JyPressable(
                  borderRadius: BorderRadius.circular(JyRadius.md),
                  child: FilledButton.tonalIcon(
                    key: const Key('creative-share-image'),
                    style: FilledButton.styleFrom(
                      backgroundColor: palette.signalSoft,
                      foregroundColor: palette.onSignalSoft,
                    ),
                    onPressed: () => _openShareSheet(context),
                    icon: const Icon(Icons.image_outlined, size: 18),
                    label: const Text('生成分享图'),
                  ),
                ),
                const SizedBox(height: JySpace.xs),
                Text(
                  '生成带水印的 PNG 并保存到本机；保存后由你自行分享，本端不提供朋友圈或系统分享。',
                  key: const Key('creative-share-image-note'),
                  style: text.bodySmall?.copyWith(color: palette.text3),
                ),
              ],
              const SizedBox(height: JySpace.sm),
              Wrap(
                spacing: JySpace.sm,
                runSpacing: JySpace.sm,
                children: [
                  miniSlab('完成的约定：${report.completedAgreements} 项'),
                  miniSlab('打卡天数：${report.checkinDays} 天'),
                ],
              ),
              section(
                '共同话题',
                pills(
                  report.commonTopics.map(
                    (topic) => '${topic.label} · ${topic.count} 次',
                  ),
                  '暂无共同话题',
                ),
              ),
              section(
                '心情记录（按日）',
                pills(
                  moods.map((entry) => '${entry.key}：${entry.value}'),
                  '暂无心情记录',
                ),
              ),
              if (report.kind == 'annual') ...[
                section(
                  '年度关键词',
                  Text(
                    report.keywords.isEmpty
                        ? '暂无年度关键词'
                        : report.keywords.join('、'),
                    style: text.bodyMedium?.copyWith(color: palette.text1),
                  ),
                ),
                if (topTopic != null)
                  section(
                    '最高频话题',
                    Text(
                      '${topTopic.label}（${topTopic.count} 次）',
                      style: text.bodyMedium?.copyWith(color: palette.text1),
                    ),
                  ),
                section(
                  '年度里程碑',
                  report.milestones.isEmpty
                      ? Text(
                          '暂无年度里程碑',
                          style: text.bodyMedium?.copyWith(
                            color: palette.text2,
                          ),
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (final milestone in report.milestones)
                              Text(
                                milestone,
                                style: text.bodyMedium?.copyWith(
                                  color: palette.text1,
                                ),
                              ),
                          ],
                        ),
                ),
                const SizedBox(height: JySpace.sm),
                Text(
                  '最热闹的一天：${busiestDay == null || busiestDay.trim().isEmpty ? '未记录' : busiestDay}',
                  style: text.bodyMedium?.copyWith(color: palette.text1),
                ),
              ],
              section(
                '报告信',
                Container(
                  decoration: ShapeDecoration(
                    color: palette.raised,
                    shape: JyShapes.rounded(JyRadius.md),
                  ),
                  padding: const EdgeInsets.all(JySpace.md),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: ExcludeSemantics(
                          child: Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              color: palette.ember,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: JySpace.sm),
                      Expanded(
                        child: Text(
                          report.letter.trim().isEmpty ? '未附信件' : report.letter,
                          style: text.bodyMedium?.copyWith(
                            color: palette.text1,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              section(
                '来源范围',
                Text(
                  scopes.isEmpty ? '未记录来源范围' : scopes.join('、'),
                  style: text.bodySmall?.copyWith(color: palette.text3),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Modal preview of the production [CreativeShareCard] with an explicit
/// "save PNG" action.
///
/// The card is the only painted region captured: the sheet chrome (title,
/// close, buttons, drag handle) stays out of the PNG. The sheet never opens a
/// system share intent and never claims moments sharing; it saves one PNG
/// through the injected [save] bridge and then tells the user honestly whether
/// the file was saved or the platform dialog was cancelled.
class _CreativeShareSheet extends StatefulWidget {
  const _CreativeShareSheet({
    required this.report,
    required this.aiId,
    required this.save,
  });

  final CreativeReport report;
  final String aiId;
  final Future<PlatformSavedFile?> Function(Uint8List bytes) save;

  @override
  State<_CreativeShareSheet> createState() => _CreativeShareSheetState();
}

class _CreativeShareSheetState extends State<_CreativeShareSheet> {
  /// The card boundary is the only region rendered into the PNG.
  final GlobalKey _cardKey = GlobalKey();
  bool _saving = false;
  bool _failed = false;
  String? _status;

  Future<void> _savePng() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _failed = false;
      _status = null;
    });
    try {
      final render = _cardKey.currentContext?.findRenderObject();
      if (render is! RenderRepaintBoundary) {
        throw StateError('share card is not mounted');
      }
      // ~3x the logical card width (about 1080 px at sheet widths), which keeps
      // the CJK text readable when the file is viewed on its own.
      final image = await render.toImage(pixelRatio: 3);
      final ByteData? png;
      try {
        png = await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
      if (png == null) throw StateError('png encoding failed');
      final bytes = png.buffer.asUint8List(
        png.offsetInBytes,
        png.lengthInBytes,
      );
      final saved = await widget.save(bytes);
      if (!mounted) return;
      setState(() {
        _saving = false;
        _status = saved == null ? '已取消保存' : '已保存：${saved.name}';
      });
    } catch (_) {
      // Never surface the platform/encoding message; the user only needs to
      // know that nothing was saved and that retrying is safe.
      if (!mounted) return;
      setState(() {
        _saving = false;
        _failed = true;
        _status = '保存失败，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final status = _status;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.85,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            JySpace.lg,
            0,
            JySpace.lg,
            JySpace.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '分享图预览',
                      style: text.titleMedium?.copyWith(color: palette.text1),
                    ),
                  ),
                  IconButton(
                    key: const Key('creative-share-close'),
                    tooltip: '关闭',
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).maybePop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 360),
                      child: RepaintBoundary(
                        key: _cardKey,
                        child: CreativeShareCard(
                          aiId: widget.aiId,
                          report: widget.report,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: JySpace.md),
              Text(
                '仅保存为带水印的 PNG 文件；保存后由你自行分享，本端不提供朋友圈或系统分享。',
                key: const Key('creative-share-note'),
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
              if (status != null) ...[
                const SizedBox(height: JySpace.sm),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    status,
                    key: const Key('creative-share-status'),
                    style: text.bodyMedium?.copyWith(
                      color: _failed ? palette.danger : palette.success,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: JySpace.md),
              JyPressable(
                borderRadius: BorderRadius.circular(JyRadius.md),
                enabled: !_saving,
                child: FilledButton(
                  key: const Key('creative-share-save'),
                  onPressed: _saving ? null : _savePng,
                  child: Text(_saving ? '正在保存…' : '保存 PNG'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
