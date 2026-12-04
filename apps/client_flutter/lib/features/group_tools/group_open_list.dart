/// Telegram 式开放列表行：默认无卡片底，按下才有一层信号反馈；行与行之间用
/// 发丝线分隔（列表本身负责分隔线）。这是群工具六个页面共用的行容器，只换
/// 视觉容器，不改内容结构、Key 或回调语义。
library;

import 'package:material_ui/material_ui.dart';

import '../../ui/ui.dart';

/// 开放行容器：纵向留白代替白卡底；[onOpen] 为空时不产生点击目标。
class GroupOpenRow extends StatelessWidget {
  const GroupOpenRow({super.key, required this.child, this.onOpen});

  final Widget child;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onOpen,
      borderRadius: BorderRadius.circular(JyRadius.md),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: JySpace.md),
        child: child,
      ),
    );
  }
}

/// 群工具开放列表的行分隔发丝线。
Divider groupOpenDivider(BuildContext context) =>
    Divider(height: 1, thickness: 1, color: JyPalette.of(context).hairline);
