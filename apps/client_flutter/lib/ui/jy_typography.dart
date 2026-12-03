import 'package:material_ui/material_ui.dart';

/// 镜语的文字层级（v3 详细设计规格 2.2）。
///
/// 字号/行高、字重、字距按 v3 规格，颜色统一给主文字色；组件要次要色时
/// 自己覆盖。设置里的字体大小经 MediaQuery 的 textScaler 作用于全部文字，
/// 这里不另缩放。
///
/// 角色对照（Material 样式名是为了让现有页面自动拿到新比例）：
/// - `displaySmall` = focal-title 34/42：每页至多一次的焦点标题。
/// - `headlineSmall` = page-title 28/36：页面名称。
/// - `titleLarge` = section-title 20/28：分组标题、聊天头部对象名。
/// - `bodyLarge` = body-large 17/26：消息、重要内容。
/// - `bodyMedium` = body 16/24：常规正文、设置。
/// - `labelLarge` = control 15/20：按钮、短标签、滑块值。
/// - `bodySmall` = caption 13/18：时间、必要辅助信息。
///
/// v3 允许标题换行、区域增高、按钮纵向排布；截断不是大字号方案。
abstract final class JyTypography {
  /// 正文的最小字号。
  static const double minBodySize = 12;

  /// 时间、计数、百分比用的等宽数字：
  /// `style.copyWith(fontFeatures: JyTypography.tabularFigures)`。
  static const List<FontFeature> tabularFigures = <FontFeature>[
    FontFeature.tabularFigures(),
  ];

  /// v3 规格 2.2 的 [TextTheme]，[color] 是主文字色；表里没有的样式沿用
  /// Material 默认。
  static TextTheme textTheme(Color color) {
    TextStyle style(
      double size,
      double lineHeight,
      FontWeight weight,
      double tracking,
    ) {
      return TextStyle(
        fontSize: size,
        height: lineHeight / size,
        fontWeight: weight,
        letterSpacing: tracking,
        color: color,
        leadingDistribution: TextLeadingDistribution.even,
      );
    }

    return TextTheme(
      // focal-title：每页至多一次，用于页面唯一焦点。
      displaySmall: style(34, 42, FontWeight.w600, -0.4),
      // page-title：页面名称、当前上下文。
      headlineSmall: style(28, 36, FontWeight.w600, -0.2),
      // section-title：分组标题、聊天头部对象名。
      titleLarge: style(20, 28, FontWeight.w600, 0),
      titleMedium: style(16, 24, FontWeight.w600, 0),
      titleSmall: style(14, 20, FontWeight.w600, 0.1),
      // body-large：消息、重要内容。
      bodyLarge: style(17, 26, FontWeight.w400, 0),
      // body：常规正文、设置。
      bodyMedium: style(16, 24, FontWeight.w400, 0),
      // caption：时间、必要辅助信息。
      bodySmall: style(13, 18, FontWeight.w400, 0.1),
      // control：按钮、短标签、滑块值。
      labelLarge: style(15, 20, FontWeight.w500, 0.1),
      labelMedium: style(13, 16, FontWeight.w600, 0.2),
      labelSmall: style(12, 16, FontWeight.w500, 0.4),
    );
  }
}
