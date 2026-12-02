import 'package:material_ui/material_ui.dart';

import '../../net/creative_api.dart';
import '../../ui/ui.dart';

/// The production share-image card for one host-provided relationship report.
///
/// This is the widget the report detail puts inside a [RepaintBoundary] and
/// renders to PNG for CR-03 / REQ-118 («分享图带水印标注»). It composes only
/// fields the host already sent in [CreativeReport] plus the AI id the list row
/// carried: no owner text, no raw messages, no locally inferred availability.
///
/// Layout is deterministic (no clocks beyond the host's own values, no
/// animations, no random ordering): the same report always renders the same
/// card, so the saved PNG is reproducible. Sections whose host value is null or
/// empty are omitted rather than filled with made-up content; the two numeric
/// aggregates always render, including honest zeroes.
class CreativeShareCard extends StatelessWidget {
  const CreativeShareCard({
    super.key,
    required this.aiId,
    required this.report,
  });

  /// The AI this report belongs to, as shown by the report list row.
  final String aiId;

  /// The report already read from the host.
  final CreativeReport report;

  /// The watermark required by the host [ShareCard] contract in
  /// `apps/host/lib/src/creative/reports/reports_models.dart`.
  static const String watermark = '由鲸言鲸语生成 · 仅统计已授权范围';

  /// Key of the card root, used by the save path and by tests.
  static const Key cardKey = Key('creative-share-card');

  /// Key of the watermark [Text].
  static const Key watermarkKey = Key('creative-share-watermark');

  static const Map<String, String> _scopeLabels = {
    'privateChat': '私聊',
    'groupChat': '群聊',
    'moments': '朋友圈',
  };

  String get _kindLabel => report.kind == 'annual' ? '年报' : '周报';

  List<CreativeTopicCount> get _topics => [
    for (final topic in report.commonTopics)
      if (topic.label.trim().isNotEmpty) topic,
  ];

  List<String> _nonEmpty(Iterable<String> values) => [
    for (final value in values)
      if (value.trim().isNotEmpty) value,
  ];

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final annual = report.kind == 'annual';
    final topics = _topics;
    final keywords = _nonEmpty(report.keywords);
    final milestones = _nonEmpty(report.milestones);
    final busiestDay = report.busiestDay?.trim() ?? '';
    final scopes = _nonEmpty(
      report.sourceScopes.map((scope) => _scopeLabels[scope] ?? scope),
    );
    // CR-03 annual Wrapped line: the most frequent common topic. The first
    // maximum wins, so equal counts keep the host's own order (same rule as the
    // report detail).
    final CreativeTopicCount? topTopic = annual && topics.isNotEmpty
        ? topics.reduce(
            (best, topic) => topic.count > best.count ? topic : best,
          )
        : null;

    Widget section(String label, Widget body) => Padding(
      padding: const EdgeInsets.only(top: JySpace.lg),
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
    );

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

    Widget statBlock(String label, String value) => Container(
      decoration: ShapeDecoration(
        color: palette.raised,
        shape: JyShapes.rounded(JyRadius.md),
      ),
      padding: const EdgeInsets.symmetric(
        horizontal: JySpace.md,
        vertical: JySpace.sm,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: text.labelSmall?.copyWith(color: palette.text3)),
          const SizedBox(height: 2),
          Text(
            value,
            style: text.titleLarge?.copyWith(
              color: palette.text1,
              fontFeatures: JyTypography.tabularFigures,
            ),
          ),
        ],
      ),
    );

    Widget line(String value, TextStyle? style) => Text(value, style: style);

    return Container(
      key: cardKey,
      color: palette.canvas,
      padding: const EdgeInsets.all(JySpace.lg),
      child: JySlab(
        tone: JyTone.slab,
        padding: const EdgeInsets.all(JySpace.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                ExcludeSemantics(
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: palette.ember,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                const SizedBox(width: JySpace.sm),
                Text(
                  '鲸言鲸语',
                  style: text.labelSmall?.copyWith(color: palette.text3),
                ),
              ],
            ),
            const SizedBox(height: JySpace.sm),
            Text(
              '$_kindLabel · ${report.periodKey}',
              style: text.headlineSmall?.copyWith(color: palette.text1),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              'AI：$aiId',
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: JySpace.lg),
              child: Divider(height: 1, thickness: 1, color: palette.hairline),
            ),
            Wrap(
              spacing: JySpace.sm,
              runSpacing: JySpace.sm,
              children: [
                statBlock('完成的约定', '${report.completedAgreements} 项'),
                statBlock('打卡天数', '${report.checkinDays} 天'),
              ],
            ),
            if (topics.isNotEmpty)
              section(
                '共同话题',
                Wrap(
                  spacing: JySpace.sm,
                  runSpacing: JySpace.sm,
                  children: [
                    for (final topic in topics)
                      pill('${topic.label} · ${topic.count} 次'),
                  ],
                ),
              ),
            if (annual && keywords.isNotEmpty)
              section(
                '年度关键词',
                line(
                  keywords.join('、'),
                  text.bodyMedium?.copyWith(color: palette.text1),
                ),
              ),
            if (topTopic != null)
              section(
                '最高频话题',
                line(
                  '${topTopic.label}（${topTopic.count} 次）',
                  text.bodyMedium?.copyWith(color: palette.text1),
                ),
              ),
            if (annual && milestones.isNotEmpty)
              section(
                '年度里程碑',
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var i = 0; i < milestones.length; i++) ...[
                      if (i > 0) const SizedBox(height: JySpace.xs),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: 7),
                            child: ExcludeSemantics(
                              child: Container(
                                width: 4,
                                height: 4,
                                decoration: BoxDecoration(
                                  color: palette.ember,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: JySpace.sm),
                          Expanded(
                            child: line(
                              milestones[i],
                              text.bodyMedium?.copyWith(color: palette.text1),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            if (annual && busiestDay.isNotEmpty)
              section(
                '最热闹的一天',
                line(
                  busiestDay,
                  text.bodyMedium?.copyWith(color: palette.text1),
                ),
              ),
            if (scopes.isNotEmpty)
              section(
                '来源范围',
                line(
                  scopes.join('、'),
                  text.bodySmall?.copyWith(color: palette.text3),
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(top: JySpace.xl),
              child: Divider(height: 1, thickness: 1, color: palette.hairline),
            ),
            const SizedBox(height: JySpace.md),
            Text(
              watermark,
              key: watermarkKey,
              style: text.labelSmall?.copyWith(color: palette.text3),
            ),
          ],
        ),
      ),
    );
  }
}
