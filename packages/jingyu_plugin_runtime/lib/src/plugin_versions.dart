/// 插件版本比较工具（纯 Dart、无 IO）。
///
/// 市场 / UI 统一使用 `pub_semver` 的语义化版本规则；只在版本字符串无法解析时
/// 回退到逐段数字比较，避免非法输入导致展示或可更新判定崩溃。
library;

import 'package:pub_semver/pub_semver.dart';

/// 比较两个插件版本字符串。
///
/// 返回负数表示 [a] 低于 [b]，0 表示相等，正数表示 [a] 高于 [b]。
///
/// - 两边都能解析时直接使用 [Version.compareTo]，与 `PluginManager.update`
///   的判定保持完全一致：预发布版本低于对应正式版本
///   （`1.0.0-alpha < 1.0.0`），build 元数据参与排序
///   （`1.0.0 < 1.0.0+build1 < 1.0.0+build2`）。
/// - 任一边解析失败时回退到逐段数字比较（与 UI 展示用比较保持一致）：按 `.`
///   分段、缺位补 `0`、能转数字的段按数字比，否则按字符串比；完全相同时用
///   原始字符串比较兜底。
int comparePluginVersions(String a, String b) {
  final left = _tryParseVersion(a);
  final right = _tryParseVersion(b);
  if (left != null && right != null) {
    return left.compareTo(right);
  }
  return _compareVersionSegments(a, b);
}

Version? _tryParseVersion(String value) {
  try {
    return Version.parse(value);
  } on FormatException {
    return null;
  }
}

int _compareVersionSegments(String a, String b) {
  String core(String value) => value.split('+').first.split('-').first;
  final left = core(a).split('.');
  final right = core(b).split('.');
  final length = left.length > right.length ? left.length : right.length;
  for (var index = 0; index < length; index++) {
    final leftPart = index < left.length ? left[index] : '0';
    final rightPart = index < right.length ? right[index] : '0';
    final compared = _compareVersionPart(leftPart, rightPart);
    if (compared != 0) return compared;
  }
  return a.compareTo(b);
}

int _compareVersionPart(String a, String b) {
  final left = int.tryParse(a);
  final right = int.tryParse(b);
  if (left != null && right != null) return left.compareTo(right);
  return a.compareTo(b);
}
