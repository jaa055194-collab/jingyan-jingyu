import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../ui/ui.dart';

/// 记忆与陪伴页面共用的小组件与格式化函数。
///
/// 四个子页面共享同一视觉/状态约定：加载中、未连接、失败、离线缓存、内容。

/// 四种子页面共用的顶部说明行。
class CompanionHint extends StatelessWidget {
  const CompanionHint(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Padding(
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
              text,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: palette.text3,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 离线缓存提示条：数据来自本机上次成功读取，写操作需要连接宿主。
class CompanionOfflineBanner extends StatelessWidget {
  const CompanionOfflineBanner({super.key, required this.cachedAt});

  final DateTime? cachedAt;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final stamp = cachedAt == null
        ? ''
        : '（${_formatLocal(cachedAt!)} 缓存）';
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.sm),
      child: JySlab(
        key: const Key('companion-offline-banner'),
        tone: JyTone.raised,
        child: Row(
          children: [
            ExcludeSemantics(
              child: Icon(
                Icons.cloud_off_outlined,
                size: 16,
                color: palette.text3,
              ),
            ),
            const SizedBox(width: JySpace.sm),
            Expanded(
              child: Text(
                '离线缓存$stamp：只读；修改需要连上宿主后重试。',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: palette.text2,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 空态/错误态共用面板包装。
class CompanionStatusPanel extends StatelessWidget {
  const CompanionStatusPanel({
    super.key,
    required this.icon,
    required this.title,
    required this.detail,
    this.tone = StatusTone.empty,
    this.action,
    this.panelKey,
  });

  final IconData icon;
  final String title;
  final String detail;
  final StatusTone tone;
  final Widget? action;
  final Key? panelKey;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(JySpace.xl),
        child: StatusPanel(
          key: panelKey,
          tone: tone,
          icon: icon,
          title: title,
          detail: detail,
          action: action,
        ),
      ),
    );
  }
}

/// 本地时间显示（无时区换算：按设备本地时区展示宿主 UTC 时刻）。
String formatCompanionMoment(DateTime moment) => _formatLocal(moment.toLocal());

String _formatLocal(DateTime local) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

/// 相对时间描述（用于提醒，例如「3 天后」）。
String formatCompanionRelative(DateTime moment, {DateTime? now}) {
  final reference = now ?? DateTime.now();
  final delta = moment.toLocal().difference(reference.toLocal());
  if (delta.inSeconds < 0) return '已到期';
  if (delta.inMinutes < 60) return '${delta.inMinutes} 分钟后';
  if (delta.inHours < 24) return '${delta.inHours} 小时后';
  return '${delta.inDays} 天后';
}

/// 五类档案字段的中文标签。
const Map<String, String> aboutMeFieldLabels = <String, String>{
  'addressTerm': '称呼',
  'birthday': '生日',
  'likes': '喜好',
  'taboos': '禁忌/雷区',
  'routine': '作息',
  'importantDays': '重要日子',
  'timezoneOffsetMinutes': '时区',
};